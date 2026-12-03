defmodule MingaAgent.Tools.WorkspaceEditApplierTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.FileMutation
  alias Minga.LSP.Client.OpenDocument
  alias Minga.LSP.WorkspaceEdit.Document
  alias MingaAgent.ProjectView
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tools.WorkspaceEditApplier

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    outside = Path.join(dir, "outside")
    File.mkdir_p!(Path.join(root, "lib"))
    File.mkdir_p!(outside)
    {:ok, view} = ProjectView.direct(root)
    view = ProjectView.attribute(view, EditSource.minga("rename-task", "rename-call"))
    owner = self()

    context =
      Context.new(
        project_root: root,
        project_view: view,
        metadata: %{
          save_wait_callback: fn path, buffer ->
            send(owner, {:waiting_for_save, path, buffer})
          end
        }
      )

    %{root: root, outside: outside, context: context}
  end

  test "any path escaping the project refuses the complete edit", %{
    root: root,
    outside: outside,
    context: context
  } do
    inside = write!(Path.join(root, "lib/inside.ex"))
    victim = write!(Path.join(outside, "victim.ex"))
    File.ln_s!(outside, Path.join(root, "vendor"))
    escaped = Path.join(root, "vendor/victim.ex")

    for path <- [victim, escaped] do
      assert {:error, message} = apply_edit(context, [inside, path])
      assert message =~ "no files were changed"
      assert message =~ "#{path}: outside the project root"
      assert File.read!(inside) == "old_name\n"
      assert File.read!(victim) == "old_name\n"
    end
  end

  test "an in-project symlink finds the open buffer and waits for a safe save", %{
    root: root,
    context: context
  } do
    real = write!(Path.join(root, "lib/real.ex"))
    linked = Path.join(root, "lib/linked.ex")
    File.ln_s!("real.ex", linked)
    buffer = start_supervised!({BufferProcess, file_path: linked})
    :ok = Buffer.replace_content(buffer, "old_name\nmy unsaved line\n", :user)
    task = Task.async(fn -> apply_edit(context, [real]) end)

    assert_receive {:waiting_for_save, "lib/real.ex", ^buffer}
    assert File.read!(real) == "old_name\n"
    assert Buffer.content(buffer) == "old_name\nmy unsaved line\n"
    assert :ok = Buffer.save(buffer)

    assert {:ok, %{written: ["lib/real.ex"], errors: [], waits: [note]}} = Task.await(task)
    assert note == "Waited for the user to save lib/real.ex, then made the edit."
    assert File.read!(real) == "new_name\nmy unsaved line\n"
    assert Buffer.content(buffer) == "new_name\nmy unsaved line\n"
    assert [[{:minga, "rename-task"} | _], [:you]] = Buffer.line_authors(buffer, 0, 2)
    assert {:ok, "real.ex"} = File.read_link(linked)
  end

  test "does not use an LSP baseline when another buffer visits the same file", %{
    root: root,
    context: context
  } do
    real = write!(Path.join(root, "lib/real.ex"))
    link = Path.join(root, "lib/linked.ex")
    File.ln_s!("real.ex", link)
    by_link = start_supervised!({BufferProcess, file_path: link})
    :ok = Buffer.replace_content(by_link, "old_name\nunsaved alias text\n", :user)
    start_supervised!({BufferProcess, file_path: real}, id: :competing_real)

    assert {:ok, %{written: [], unwritten: ["lib/real.ex"], errors: [message]}} =
             apply_edit(context, [real])

    assert message =~ "lib/real.ex"
    assert message =~ "Close the duplicate buffer and retry."
    refute_received {:waiting_for_save, _, _}
    assert File.read!(real) == "old_name\n"
    assert Buffer.content(by_link) == "old_name\nunsaved alias text\n"
  end

  for replacement <- [:retarget_symlink, :replace_inode] do
    test "a later destination stays pinned while the first file waits (#{replacement})", %{
      root: root,
      context: context
    } do
      first = write!(Path.join(root, "lib/first.ex"))
      second = write!(Path.join(root, "lib/second.ex"))
      other = write!(Path.join(root, "lib/other.ex"))
      link = Path.join(root, "lib/linked.ex")
      File.ln_s!("second.ex", link)

      buffer = start_supervised!({BufferProcess, file_path: first})

      start_supervised!(%{
        id: :second,
        start: {BufferProcess, :start_link, [[file_path: second]]}
      })

      :ok = Buffer.replace_content(buffer, "old_name\nhuman text\n", :user)
      task = Task.async(fn -> apply_edit(context, [first, link]) end)
      assert_receive {:waiting_for_save, "lib/first.ex", ^buffer}

      case unquote(replacement) do
        :retarget_symlink ->
          File.rm!(link)
          File.ln_s!("other.ex", link)

        :replace_inode ->
          File.rename!(other, second)
      end

      assert :ok = Buffer.save(buffer)

      assert {:ok, %{written: ["lib/first.ex"], unwritten: ["lib/second.ex"], errors: [error]}} =
               Task.await(task)

      assert error =~ "planned destination"
      assert File.read!(first) == "new_name\nhuman text\n"
      assert File.read!(second) == "old_name\n"
      assert File.read!(link) == "old_name\n"
    end
  end

  test "a changed positional baseline during the wait is never overwritten", %{
    root: root,
    context: context
  } do
    path = write!(Path.join(root, "lib/changed.ex"))
    buffer = start_supervised!({BufferProcess, file_path: path})
    :ok = Buffer.replace_content(buffer, "old_name\nmy unsaved line\n", :user)
    task = Task.async(fn -> apply_edit(context, [path]) end)
    assert_receive {:waiting_for_save, "lib/changed.ex", ^buffer}

    :ok = Buffer.replace_content(buffer, "my unsaved line\nold_name\n", :user)
    assert :ok = Buffer.save(buffer)

    assert {:ok, %{written: [], unwritten: ["lib/changed.ex"], errors: [error]}} =
             Task.await(task)

    assert error =~ "lib/changed.ex: changed while you waited for the user to save it"
    assert File.read!(path) == "my unsaved line\nold_name\n"
  end

  test "a refused file leaves successful files and their relative paths in the result", %{
    root: root,
    context: context
  } do
    first = write!(Path.join(root, "lib/z.ex"))
    locked = write!(Path.join(root, "lib/locked.ex"))
    last = write!(Path.join(root, "a.ex"))
    start_supervised!({BufferProcess, file_path: locked, read_only: true})
    start_supervised!(%{id: :first, start: {BufferProcess, :start_link, [[file_path: first]]}})
    start_supervised!(%{id: :last, start: {BufferProcess, :start_link, [[file_path: last]]}})

    assert {:ok,
            %{
              written: ["lib/z.ex", "a.ex"],
              unwritten: ["lib/locked.ex"],
              edits: 2,
              errors: [error]
            }} =
             apply_edit(context, [first, locked, last])

    assert error =~ "lib/locked.ex: buffer is read-only"
    assert File.read!(first) == "new_name\n"
    assert File.read!(locked) == "old_name\n"
    assert File.read!(last) == "new_name\n"
  end

  test "percent-encoded dot segments stay literal and do not address another file", %{
    root: root,
    outside: outside,
    context: context
  } do
    victim = write!(Path.join(outside, "victim.ex"))
    other = write!(Path.join(root, "target.ex"))
    File.mkdir_p!(Path.join(root, "lib/%2e%2e"))
    literal = write!(Path.join(root, "lib/%2e%2e/target.ex"))
    start_supervised!({BufferProcess, file_path: literal})
    escaping = Path.join(root, "lib/%2e%2e/%2e%2e/%2e%2e/outside/victim.ex")

    assert {:ok, %{written: ["lib/%2e%2e/target.ex"], errors: []}} =
             apply_edit(context, [literal])

    assert {:error, _message} = apply_edit(context, [escaping])
    assert File.read!(literal) == "new_name\n"
    assert File.read!(victim) == "old_name\n"
    assert File.read!(other) == "old_name\n"
  end

  test "a parked write refuses a symlink that now names another destination", %{
    root: root,
    outside: outside,
    context: context
  } do
    original = write!(Path.join(root, "lib/real.ex"))
    other = write!(Path.join(outside, "elsewhere.ex"))
    linked = Path.join(root, "lib/linked.ex")
    File.ln_s!("real.ex", linked)
    buffer = start_supervised!({BufferProcess, file_path: original})
    dirty = "old_name\nhuman text\n"
    :ok = Buffer.replace_content(buffer, dirty, :user)
    revision = FileMutation.revision(dirty, nil, {:project_view, linked})

    task =
      Task.async(fn ->
        Context.conditional_mutate(context, linked, revision, {:edit, [{"old_name", "new_name"}]})
      end)

    assert_receive {:waiting_for_save, "lib/linked.ex", ^buffer}

    File.rm!(linked)
    File.ln_s!(other, linked)
    assert :ok = Buffer.save(buffer)
    assert {:error, :write_target_changed} = Task.await(task)
    assert File.read!(original) == dirty
    assert File.read!(other) == "old_name\n"
  end

  test "deleting the first of two identical lines leaves the human-authored second line", %{
    root: root,
    context: context
  } do
    path = Path.join(root, "same.ex")
    File.write!(path, "same\n")
    buffer = start_supervised!({BufferProcess, file_path: path})

    assert {:ok, _} =
             Buffer.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               {1, 0},
               0,
               "same\n"
             )

    assert :ok = Buffer.save(buffer)
    assert [[:unattributed], [:you]] = Buffer.line_authors(buffer, 0, 2)
    uri = "file://#{path}"
    observed = %{uri => OpenDocument.open(uri, buffer, Buffer.text_snapshot(buffer))}

    delete = %{
      "range" => %{
        "start" => %{"line" => 0, "character" => 0},
        "end" => %{"line" => 1, "character" => 0}
      },
      "newText" => ""
    }

    document = %Document{path: path, uri: uri, version: nil, edits: [delete]}

    assert {:ok, %{written: ["same.ex"], errors: []}} =
             WorkspaceEditApplier.apply([document], observed, :utf16, context)

    assert File.read!(path) == "same\n"
    assert [[:you]] = Buffer.line_authors(buffer, 0, 1)
    assert :ok = Buffer.undo(buffer)
    assert Buffer.content(buffer) == ""
  end

  test "a sealed admission cannot write a clean buffer", %{root: root, context: context} do
    path = write!(Path.join(root, "fenced.ex"))
    buffer = start_supervised!({BufferProcess, file_path: path})
    admission = FileMutation.Admission.new(self(), "stopped", buffer, {:file, "fenced.ex"})
    assert :not_claimed = FileMutation.Admission.seal(admission)

    expected = FileMutation.revision("old_name\n", nil, {:project_view, path})

    assert {:error, :stopped} =
             ProjectView.conditional_mutate(
               context.router_context.project_view,
               "fenced.ex",
               expected,
               {:edit, [{"old_name", "new_name"}]},
               admission: fn ^buffer -> {:ok, admission} end
             )

    assert File.read!(path) == "old_name\n"
  end

  test "buffer admission rejects a same-byte replacement after the router has selected the owner",
       %{
         root: root,
         context: context
       } do
    path = write!(Path.join(root, "planned.ex"))
    replacement = write!(Path.join(root, "replacement.ex"))
    buffer = start_supervised!({BufferProcess, file_path: path})
    {:ok, resolved} = Minga.Project.Root.canonical_path(path)
    {:ok, stamp} = MingaAgent.Changeset.PublicationTarget.file_stamp(resolved)
    revision = FileMutation.revision("old_name\n", nil, {:project_view, path})

    assert {:error, :write_target_changed} =
             ProjectView.conditional_mutate(
               context.router_context.project_view,
               "planned.ex",
               revision,
               {:replace, "agent\n"},
               planned_target: {path, resolved, buffer, stamp},
               admission: fn ^buffer ->
                 File.rename!(replacement, path)

                 {:ok,
                  FileMutation.Admission.new(self(), "planned", buffer, {:file, "planned.ex"})}
               end
             )

    assert File.read!(path) == "old_name\n"
    assert Buffer.content(buffer) == "old_name\n"
  end

  @spec apply_edit(Context.t(), [String.t()]) ::
          {:ok, WorkspaceEditApplier.result()} | {:error, String.t()}
  defp apply_edit(context, paths) do
    documents =
      Enum.map(paths, fn path ->
        %Document{
          path: path,
          uri: "file://#{path}",
          version: nil,
          edits: [
            %{
              "range" => %{
                "start" => %{"line" => 0, "character" => 0},
                "end" => %{"line" => 0, "character" => 8}
              },
              "newText" => "new_name"
            }
          ]
        }
      end)

    observed =
      Map.new(
        for %Document{path: path, uri: uri} <- documents,
            {:ok, buffer} <- [Buffer.pid_for_file(path)] do
          {uri, OpenDocument.open(uri, buffer, Buffer.text_snapshot(buffer))}
        end
      )

    WorkspaceEditApplier.apply(documents, observed, :utf16, context)
  end

  @spec write!(String.t()) :: String.t()
  defp write!(path) do
    File.write!(path, "old_name\n")
    path
  end
end
