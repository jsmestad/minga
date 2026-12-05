defmodule MingaAgent.ProjectView.DirectLiveEditTest do
  @moduledoc """
  The direct project view edits the project live through buffers, opening a windowless buffer for a file you do not have open (ADR-0012, decisions 3 and 8).

  These tests run without a session store, as a headless run does (`Minga.Session.buffer_swap_dir/0` is nil in tests), so Minga's authorship lasts only while its buffers are open.
  """
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.FileMutation.Receipt
  alias MingaAgent.ProjectView
  alias MingaAgent.Test.RetainedContextFixture
  alias MingaAgent.ToolRouter

  @moduletag :tmp_dir
  @moduletag capture_log: true
  @task {:minga, "task"}
  @source EditSource.minga("task", "step")

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    File.mkdir_p!(Path.join(root, "lib"))
    {:ok, view} = ProjectView.direct(root)
    on_exit(fn -> ProjectView.close(view) end)
    %{root: root, view: ProjectView.attribute(view, @source)}
  end

  test "an edit to a file you do not have open is on disk at once, through a buffer closed when the task ends",
       ctx do
    path = write(ctx.root, "lib/a.ex", "one\ntwo\n")
    task = holder()

    assert {:ok, %Receipt{before: "one\ntwo\n", after: "one\nTWO\n"}} =
             mutate(ctx.view, "lib/a.ex", {:edit, [{"two", "TWO"}]}, lease_holder: task)

    assert File.read!(path) == "one\nTWO\n"
    assert {:ok, buffer} = Buffer.pid_for_path(path)
    assert Buffer.minga_only?(buffer)
    refute Buffer.dirty?(buffer)
    assert Buffer.author_at(buffer, {1, 0}) == @task
    assert {:ok, "one\nTWO\n"} = ProjectView.read_file(ctx.view, "lib/a.ex")
    assert {:ok, %{owner: {:buffer, ^buffer}}} = ProjectView.resolve_source(ctx.view, "lib/a.ex")

    # A second edit by the same task uses the same buffer.
    assert {:ok, _receipt} =
             mutate(ctx.view, "lib/a.ex", {:edit, [{"one", "ONE"}]}, lease_holder: task)

    assert {:ok, ^buffer} = Buffer.pid_for_path(path)

    monitor = Process.monitor(buffer)
    end_holder(task)
    assert_receive {:DOWN, ^monitor, :process, ^buffer, {:shutdown, :lease_ended}}
    assert File.read!(path) == "ONE\nTWO\n"
    assert {:ok, %{owner: {:disk, _}}} = ProjectView.resolve_source(ctx.view, "lib/a.ex")
  end

  test "reads what the file holds after a command changed it under the task's own buffer", ctx do
    path = write(ctx.root, "lib/a.ex", "one\ntwo\n")
    task = holder()

    assert {:ok, _receipt} =
             mutate(ctx.view, "lib/a.ex", {:edit, [{"two", "TWO"}]}, lease_holder: task)

    assert {:ok, buffer} = Buffer.pid_for_path(path)

    # A formatter or `git checkout` rewrites the file while the buffer stays open for the task.
    File.write!(path, "formatted\n")

    assert {:ok, "formatted\n"} = ProjectView.read_file(ctx.view, "lib/a.ex")
    assert {:ok, ^buffer} = Buffer.pid_for_path(path)
  end

  test "creates and deletes files live", ctx do
    task = holder()
    created = Path.join(ctx.root, "lib/new.ex")

    assert {:ok, %Receipt{before: :absent, after: "new\n"}} =
             ProjectView.conditional_mutate(ctx.view, "lib/new.ex", :absent, {:create, "new\n"},
               lease_holder: task
             )

    assert File.read!(created) == "new\n"

    assert {:ok, %Receipt{after: :absent}} =
             mutate(ctx.view, "lib/new.ex", :delete, lease_holder: task)

    refute File.exists?(created)

    assert {:ok, [%{path: "lib/new.ex", kind: :deleted}]} = ProjectView.diff(ctx.view)
    assert :ok = ProjectView.promote(ctx.view, :project_root)
    assert {:ok, ctx.root} == ProjectView.prepare_working_dir(ctx.view)
  end

  test "unlinking an in-project alias preserves the open backing document and its review", ctx do
    path = write(ctx.root, "lib/original.ex", "before\n")
    link = Path.join(ctx.root, "lib/alias.ex")
    File.ln_s!("original.ex", link)
    {:ok, canonical} = Minga.Project.Root.canonical_path(path)
    canonical_link = Path.join(Path.dirname(canonical), "alias.ex")
    buffer = start_supervised!({Buffer.Process, file_path: path})
    opts = [lease_holder: holder()]

    assert {:ok, %Receipt{path: ^canonical}} =
             mutate(ctx.view, "lib/alias.ex", {:replace, "after\n"}, opts)

    assert [_change] = review = Buffer.minga_changes(buffer, "task")

    assert {:ok, %Receipt{path: ^canonical_link, after: :absent}} =
             mutate(ctx.view, "lib/alias.ex", :delete, opts)

    assert File.read_link(link) == {:error, :enoent}
    assert File.read!(path) == "after\n"
    assert Buffer.content(buffer) == "after\n"
    assert Buffer.minga_changes(buffer, "task") == review
    refute Buffer.dirty?(buffer)
  end

  test "an edit to a file that does not exist starts no buffer", ctx do
    assert {:error, :enoent} =
             ProjectView.conditional_mutate(ctx.view, "lib/missing.ex", "token", {:replace, "x"},
               lease_holder: holder()
             )

    assert Buffer.pid_for_path(Path.join(ctx.root, "lib/missing.ex")) == :not_found
  end

  test "a buffer you have open waits for your save and is not closed when the task ends", ctx do
    path = write(ctx.root, "lib/open.ex", "one\ntwo\n")
    {:ok, canonical} = Minga.Project.Root.canonical_path(path)
    buffer = start_supervised!({Buffer.Process, file_path: path})
    :ok = Buffer.replace_content(buffer, "one\ntwo\nmine\n", :user)
    assert {:ok, "one\ntwo\nmine\n"} = ProjectView.read_file(ctx.view, "lib/open.ex")

    task = holder()
    test_pid = self()

    edit =
      Task.async(fn ->
        mutate(ctx.view, "lib/open.ex", {:edit, [{"two", "TWO"}]},
          lease_holder: task,
          on_wait: &send(test_pid, {:waiting, &1})
        )
      end)

    assert_receive {:waiting, ^buffer}
    assert File.read!(path) == "one\ntwo\n"

    assert :ok = Buffer.save(buffer)
    assert {:ok, %Receipt{path: ^canonical, waited?: true}} = Task.await(edit)
    assert File.read!(path) == "one\nTWO\nmine\n"

    end_holder(task)
    await_lease_count(buffer, 0)
    assert {:ok, ^buffer} = Buffer.pid_for_path(path)
    refute Buffer.minga_only?(buffer)
  end

  test "a path that leads outside the project through a symlink is refused and written nowhere",
       %{tmp_dir: dir} = ctx do
    outside = Path.join(dir, "outside")
    File.mkdir_p!(outside)
    File.write!(Path.join(outside, "secret.txt"), "secret\n")
    File.ln_s!(outside, Path.join(ctx.root, "escape"))
    File.ln_s!(Path.join(outside, "secret.txt"), Path.join(ctx.root, "lib/secret.txt"))

    for {relative, operation} <- [
          {"escape/secret.txt", {:replace, "agent\n"}},
          {"escape/new.txt", {:create, "agent\n"}},
          {"lib/secret.txt", {:replace, "agent\n"}},
          {"escape/secret.txt", :delete}
        ] do
      expected = if match?({:create, _}, operation), do: :absent, else: "token"

      assert {:error, :outside_project_root} =
               ProjectView.conditional_mutate(ctx.view, relative, expected, operation,
                 lease_holder: holder()
               )
    end

    assert File.read!(Path.join(outside, "secret.txt")) == "secret\n"
    refute File.exists?(Path.join(outside, "new.txt"))
    assert Buffer.pid_for_file(Path.join(outside, "secret.txt")) == :not_found
  end

  test "the tool router with a direct view edits through buffers the same way", ctx do
    path = write(ctx.root, "lib/routed.ex", "one\n")
    task = holder()
    router = ToolRouter.context(ctx.view, nil, nil)

    assert {:ok, %Receipt{after: "ONE\n"}} =
             ToolRouter.conditional_mutate(
               router,
               path,
               revision(ctx.view, "lib/routed.ex", "one\n"),
               {:replace, "ONE\n"},
               lease_holder: task
             )

    assert File.read!(path) == "ONE\n"
    assert {:ok, buffer} = Buffer.pid_for_path(path)
    assert Buffer.minga_only?(buffer)
    monitor = Process.monitor(buffer)
    end_holder(task)
    assert_receive {:DOWN, ^monitor, :process, ^buffer, {:shutdown, :lease_ended}}
  end

  test "the read_file tool reads what the file holds after a command changed it under the task's buffer",
       ctx do
    path = write(ctx.root, "lib/read.ex", "one\ntwo\n")
    task = holder()
    router = ToolRouter.context(ctx.view, nil, nil)

    assert {:ok, _receipt} =
             mutate(ctx.view, "lib/read.ex", {:edit, [{"two", "TWO"}]}, lease_holder: task)

    assert {:ok, buffer} = Buffer.pid_for_path(path)
    retained = RetainedContextFixture.new(ctx.root, "minga-only-read")

    # A formatter rewrites the file while the buffer stays open for the task.
    File.write!(path, "formatted\nlines\n")

    assert {:ok, whole} =
             ToolRouter.capture_file(router, path, retained.artifact_store, retained.capture_key)

    assert whole.view =~ "formatted"
    refute whole.view =~ "TWO"

    File.write!(path, "again\nchanged\n")
    retained = RetainedContextFixture.new(ctx.root, "minga-only-read-lines")

    assert {:ok, lines} =
             ToolRouter.capture_file(router, path, retained.artifact_store, retained.capture_key,
               offset: 2,
               limit: 1
             )

    assert lines.view =~ "changed"
    assert Buffer.text_snapshot(buffer).content == "again\nchanged\n"
    assert {:ok, ^buffer} = Buffer.pid_for_path(path)
  end

  defp mutate(view, relative, operation, opts) do
    {:ok, content} = ProjectView.read_file(view, relative)

    ProjectView.conditional_mutate(
      view,
      relative,
      revision(view, relative, content),
      operation,
      opts
    )
  end

  defp revision(view, relative, content) do
    {:ok, source} = ProjectView.resolve_source(view, relative)
    FileMutation.revision(content, nil, {:project_view, source.source_id})
  end

  defp write(root, relative, content) do
    path = Path.join(root, relative)
    File.write!(path, content)
    path
  end

  # A task's turn: a process that lives until the test ends it.
  defp holder do
    pid = spawn(fn -> receive do: (:stop -> :ok) end)
    on_exit(fn -> send(pid, :stop) end)
    pid
  end

  defp end_holder(pid) do
    monitor = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
  end

  # The buffer hears a holder's end from the runtime, so no call to it is a barrier for that message.
  defp await_lease_count(buffer, count) do
    case map_size(:sys.get_state(buffer).leases.holders) do
      ^count -> :ok
      _other -> await_lease_count(buffer, count)
    end
  end
end
