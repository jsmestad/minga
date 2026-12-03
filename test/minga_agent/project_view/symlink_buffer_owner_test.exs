defmodule MingaAgent.ProjectView.SymlinkBufferOwnerTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.Fork
  alias MingaAgent.BufferForkStore
  alias MingaAgent.ProjectView
  alias MingaAgent.Test.RetainedContextFixture
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Revision
  alias MingaAgent.Tool.Spec
  alias MingaAgent.Tools

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    File.mkdir_p!(Path.join(root, "lib"))
    real_path = Path.join(root, "lib/real.ex")
    File.write!(real_path, "saved\n")
    File.ln_s!("real.ex", Path.join(root, "lib/link.ex"))
    File.ln_s!("lib", Path.join(root, "linked"))

    {:ok, view} = ProjectView.direct(root)
    on_exit(fn -> ProjectView.close(view) end)
    retained = RetainedContextFixture.new(root, "symlink-owner")
    owner = self()

    context =
      Context.new(
        project_root: root,
        project_view: view,
        artifact_store: retained.artifact_store,
        metadata: %{
          save_wait_callback: fn path, buffer -> send(owner, {:waiting, path, buffer}) end
        }
      )

    %{root: root, real_path: real_path, context: context}
  end

  for {kind, opened} <- [final: "lib/link.ex", directory: "linked/real.ex"] do
    @opened opened

    test "write_file through a #{kind} symlink waits for the open backing buffer to be saved",
         ctx do
      buffer = open_with_unsaved_edit(ctx.root, @opened)
      revision = full_revision(ctx.context, @opened)

      write =
        Task.async(fn ->
          call(ctx.context, "write_file", %{
            "path" => @opened,
            "mode" => "replace",
            "content" => "agent\n",
            "expected_revision" => revision
          })
        end)

      assert_receive {:waiting, @opened, ^buffer}
      assert Buffer.content(buffer) == "saved\nunsaved\n"
      assert File.read!(ctx.real_path) == "saved\n"

      assert :ok = Buffer.save(buffer)
      assert {:ok, _} = Task.await(write)
      assert Buffer.content(buffer) == "agent\n"
      assert File.read!(ctx.real_path) == "agent\n"
    end

    test "edit_file preserves the unsaved bytes it read through a #{kind} symlink", ctx do
      buffer = open_with_unsaved_edit(ctx.root, @opened)
      edit = Task.async(fn -> edit_unsaved(ctx.context, "edited") end)

      assert_receive {:waiting, "lib/real.ex", ^buffer}
      assert File.read!(ctx.real_path) == "saved\n"

      assert :ok = Buffer.save(buffer)
      assert {:ok, _} = Task.await(edit)
      assert Buffer.content(buffer) == "saved\nedited\n"
      assert File.read!(ctx.real_path) == "saved\nedited\n"
    end
  end

  test "competing real and alias buffers refuse a baseline until one owner remains", ctx do
    by_link = open_with_unsaved_edit(ctx.root, "lib/link.ex")
    path = "lib/real.ex"
    assert {:ok, "saved\nunsaved\n"} = Context.read_file(ctx.context, path)
    before_duplicate = full_revision(ctx.context, path)
    by_real = start_supervised!({Buffer.Process, file_path: ctx.real_path}, id: :competing_real)
    assert Buffer.content(by_real) == "saved\n"

    for spelling <- [path, "lib/link.ex", "linked/real.ex"] do
      assert {:error, message} = call(ctx.context, "read_file", %{"path" => spelling})
      assert message =~ spelling
      assert message =~ "Close the duplicate buffer and retry."
    end

    assert {:error, message} = edit_unsaved(ctx.context, "edited", before_duplicate)
    assert message =~ "Close the duplicate buffer and retry."
    refute_received {:waiting, _, _}
    assert Buffer.content(by_link) == "saved\nunsaved\n"
    assert File.read!(ctx.real_path) == "saved\n"

    :ok = stop_supervised(:competing_real)
    assert :ok = Buffer.replace_content(by_link, "saved\nunsaved\nextra user text\n", :user)
    assert {:error, message} = edit_unsaved(ctx.context, "edited", before_duplicate)
    assert message =~ "stale revision"
    refute_received {:waiting, _, _}
    assert {:ok, "saved\nunsaved\nextra user text\n"} = Context.read_file(ctx.context, path)

    task = Task.async(fn -> edit_unsaved(ctx.context, "edited") end)
    assert_receive {:waiting, ^path, ^by_link}
    assert File.read!(ctx.real_path) == "saved\n"
    assert :ok = Buffer.save(by_link)
    assert {:ok, _} = Task.await(task)
    assert File.read!(ctx.real_path) == "saved\nedited\nextra user text\n"
    assert {:ok, "real.ex"} = File.read_link(Path.join(ctx.root, "lib/link.ex"))
  end

  test "opening a second owner during a save wait refuses the parked edit", ctx do
    by_link = open_with_unsaved_edit(ctx.root, "lib/link.ex")
    task = Task.async(fn -> edit_unsaved(ctx.context, "edited") end)
    assert_receive {:waiting, "lib/real.ex", ^by_link}

    start_supervised!({Buffer.Process, file_path: ctx.real_path}, id: :competing_real)
    assert :ok = Buffer.save(by_link)
    assert {:error, message} = Task.await(task)
    assert message =~ "Close the duplicate buffer and retry."
    assert File.read!(ctx.real_path) == "saved\nunsaved\n"
    assert Buffer.content(by_link) == "saved\nunsaved\n"
  end

  test "without a project view, edit_file reaches a buffer opened through a symlink", ctx do
    buffer = open_with_unsaved_edit(ctx.root, "lib/link.ex")
    store = start_supervised!(BufferForkStore)
    artifact_store = RetainedContextFixture.new(ctx.root, "symlink-owner-direct").artifact_store

    fork_context =
      Context.new(project_root: ctx.root, artifact_store: artifact_store, fork_store: store)

    assert {:ok, _} = edit_unsaved(fork_context, "via fork")
    assert Fork.content(BufferForkStore.get(store, ctx.real_path)) == "saved\nvia fork\n"
    assert Buffer.content(buffer) == "saved\nunsaved\n"

    test_pid = self()

    buffer_context =
      Context.new(
        project_root: ctx.root,
        artifact_store: artifact_store,
        metadata: %{
          save_wait_callback: fn path, owner -> send(test_pid, {:waiting, path, owner}) end
        }
      )

    edit = Task.async(fn -> edit_unsaved(buffer_context, "via buffer") end)
    assert_receive {:waiting, "lib/real.ex", ^buffer}
    assert Buffer.content(buffer) == "saved\nunsaved\n"
    assert File.read!(ctx.real_path) == "saved\n"

    # Once saved, the edit goes through the buffer to the real file, and the link stays a link.
    assert :ok = Buffer.save(buffer)
    assert {:ok, _} = Task.await(edit)
    assert Buffer.content(buffer) == "saved\nvia buffer\n"
    assert File.read!(ctx.real_path) == "saved\nvia buffer\n"
    assert {:ok, _target} = File.read_link(Path.join(ctx.root, "lib/link.ex"))
  end

  @spec edit_unsaved(Context.t(), String.t()) :: term()
  defp edit_unsaved(context, replacement),
    do: edit_unsaved(context, replacement, full_revision(context, "lib/real.ex"))

  @spec edit_unsaved(Context.t(), String.t(), String.t()) :: term()
  defp edit_unsaved(context, replacement, revision) do
    call(context, "edit_file", %{
      "path" => "lib/real.ex",
      "expected_revision" => revision,
      "edits" => [%{"old_text" => "unsaved", "new_text" => replacement}]
    })
  end

  @spec open_with_unsaved_edit(String.t(), String.t()) :: pid()
  defp open_with_unsaved_edit(root, opened) do
    buffer = start_supervised!({Buffer.Process, file_path: Path.join(root, opened)})
    assert :ok = Buffer.replace_content(buffer, "saved\nunsaved\n", :user)
    buffer
  end

  @spec full_revision(Context.t(), String.t()) :: String.t()
  defp full_revision(context, path) do
    assert {:ok, %Output{} = output} = call(context, "read_file", %{"path" => path})
    assert Revision.full_source?(output.revision)
    Revision.token(output.revision)
  end

  @spec call(Context.t(), String.t(), map()) :: term()
  defp call(context, name, args) do
    spec = Enum.find(Tools.all(), &(&1.name == name))
    call_id = "call-#{System.unique_integer([:positive])}"
    scoped = Context.for_tool_call(context, context.artifact_store, "symlink-owner", call_id)
    Spec.build_callback(spec, scoped).(args)
  end
end
