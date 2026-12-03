defmodule MingaAgent.Tools.EditFileTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Test.TempDir
  alias MingaAgent.BufferForkStore
  alias MingaAgent.Changeset
  alias MingaAgent.ProjectView
  alias MingaAgent.Test.RetainedContextFixture
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Revision
  alias MingaAgent.Tool.Spec
  alias MingaAgent.Tools

  @relative_path "code.txt"
  @original "α one\n  two\nthree"

  setup_all do
    specs = Tools.all()

    %{
      edit_spec: Enum.find(specs, &(&1.name == "edit_file")),
      read_spec: Enum.find(specs, &(&1.name == "read_file"))
    }
  end

  for route <- [:buffer, :fork, :changeset, :direct, :overlay] do
    test "applies one atomic, revision-checked batch through #{route}", specs do
      route = unquote(route)
      ctx = start_route(specs.edit_spec, route)
      read_file = retained_reader(ctx.context, specs.read_spec)
      revision = full_revision(read_file, "before")

      assert {:error, message} =
               edit(ctx, revision, [
                 %{"old_text" => "one", "new_text" => "ONE"},
                 %{"old_text" => "missing", "new_text" => "replacement"},
                 %{"old_text" => "three", "new_text" => "THREE"}
               ])

      assert message =~ "edit 2"
      assert {:ok, @original} = Context.read_file(ctx.context, ctx.path)
      assert File.read!(ctx.path) == @original

      # The rejection kept the original revision usable.
      assert {:ok, message} =
               edit(ctx, revision, [
                 %{"old_text" => "α one\n", "new_text" => "日本語 first\n"},
                 %{"old_text" => "  two", "new_text" => "    second"},
                 %{"old_text" => "", "new_text" => "tail\n"}
               ])

      assert is_binary(message)
      expected = "日本語 first\n    second\nthree\ntail\n"
      assert {:ok, ^expected} = Context.read_file(ctx.context, ctx.path)
      newer = full_revision(read_file, "after")
      refute newer == revision

      for late_edit <- [
            %{"old_text" => "three", "new_text" => "THREE"},
            %{"old_text" => "", "new_text" => "late"}
          ] do
        assert {:error, message} = edit(ctx, revision, [late_edit])
        assert message =~ "stale revision"
        assert {:ok, ^expected} = Context.read_file(ctx.context, ctx.path)
      end

      assert full_revision(read_file, "after-refusal") == newer
      assert_owner_effects(route, ctx, expected)

      if route in [:changeset, :direct, :overlay] do
        assert_missing_append(ctx)
      end
    end
  end

  test "the canonical schema accepts the append form and names a failing field",
       %{edit_spec: spec} do
    assert spec.description =~ "empty old_text appends"

    append = %{
      "path" => @relative_path,
      "expected_revision" => "revision",
      "edits" => [%{"old_text" => "", "new_text" => "Checked: on device"}]
    }

    assert {:ok, ^append} = Spec.validate_arguments(spec, append)

    invalid = put_in(append, ["edits", Access.at(0), "old_text"], 1)
    assert {:error, %JSV.ValidationError{} = error} = Spec.validate_arguments(spec, invalid)
    assert Exception.message(error) =~ ~s(at: "#/edits/0/old_text")
  end

  test "requires an existing target, a nonempty batch, and a full-source revision", specs do
    ctx = start_route(specs.edit_spec, :changeset)
    read_file = retained_reader(ctx.context, specs.read_spec)
    revision = full_revision(read_file, "before")
    edits = [%{"old_text" => "one", "new_text" => "ONE"}]

    assert {:error, _} = edit(ctx, revision, [])
    assert {:error, _} = edit(ctx, nil, edits)

    assert {:error, message} =
             edit(ctx, revision, [%{"old_text" => "", "new_text" => ""}])

    assert message =~ "edit 1"
    assert message =~ "both empty"

    assert {:error, message} =
             edit(ctx, revision, edits ++ [%{"old_text" => "ONE", "new_text" => "x"}])

    assert message =~ "edit 2"
    assert message =~ "overlapping_edit"

    assert {:ok, %Output{revision: partial}} = read_file.("partial", %{"limit" => 1})
    refute Revision.full_source?(partial)
    assert {:error, message} = edit(ctx, Revision.token(partial), edits)
    assert message =~ "stale revision"

    assert {:error, message} = edit(ctx, revision, edits, "missing.txt")
    assert message =~ "does not exist"
    assert_missing(ctx, "missing.txt")

    assert full_revision(read_file, "after-refusal") == revision
    assert {:ok, @original} = Context.read_file(ctx.context, ctx.path)
    assert File.read!(ctx.path) == @original
  end

  test "old single-edit arguments are not an alternate unchecked API", specs do
    ctx = start_route(specs.edit_spec, :changeset)
    read_file = retained_reader(ctx.context, specs.read_spec)
    revision = full_revision(read_file, "before")

    for legacy <- [
          %{"old_text" => "one", "new_text" => "ONE"},
          %{"find" => "one", "replace" => "ONE"}
        ] do
      args = Map.merge(legacy, %{"path" => @relative_path, "expected_revision" => revision})
      assert {:error, _} = ctx.edit_file.(args)
    end

    assert full_revision(read_file, "after-refusal") == revision
    assert {:ok, @original} = Context.read_file(ctx.context, ctx.path)
    assert File.read!(ctx.path) == @original
  end

  test "a dead fork owner cannot fall back to direct edits", specs do
    ctx = start_route(specs.edit_spec, :fork)
    read_file = retained_reader(ctx.context, specs.read_spec)
    revision = full_revision(read_file, "before")
    store = ctx.context.router_context.fork_store
    ref = Process.monitor(store)
    Process.exit(store, :kill)
    assert_receive {:DOWN, ^ref, :process, ^store, _}

    assert {:error, message} =
             edit(ctx, revision, [%{"old_text" => "one", "new_text" => "ONE"}])

    assert message =~ "fork_unavailable"
    assert_owner_effects(:fork, ctx, @original)
  end

  defp start_route(spec, route) do
    root = TempDir.create!()
    path = Path.join(root, @relative_path)
    File.write!(path, @original)
    context = Context.new([project_root: root] ++ route_options(route, root, path))
    %{context: context, path: path, edit_file: Spec.build_callback(spec, context)}
  end

  defp assert_owner_effects(:buffer, ctx, expected) do
    assert File.read!(ctx.path) == expected
    {:ok, buffer} = Buffer.pid_for_path(ctx.path)
    refute Buffer.dirty?(buffer)
    assert {:ok, 1} = Buffer.undo_agent_session(buffer)
    assert Buffer.content(buffer) == @original
  end

  defp assert_owner_effects(:changeset, ctx, _expected) do
    assert File.read!(ctx.path) == @original
    assert :ok = Changeset.undo(ctx.context.router_context.changeset, @relative_path)
    assert {:ok, @original} = Context.read_file(ctx.context, ctx.path)
  end

  defp assert_owner_effects(:fork, ctx, _expected) do
    assert File.read!(ctx.path) == @original
    {:ok, parent} = Buffer.pid_for_path(ctx.path)
    assert Buffer.content(parent) == @original
  end

  defp assert_owner_effects(:direct, ctx, expected), do: assert(File.read!(ctx.path) == expected)

  defp assert_owner_effects(:overlay, ctx, _expected),
    do: assert(File.read!(ctx.path) == @original)

  defp assert_missing_append(ctx) do
    assert {:error, message} =
             edit(
               ctx,
               "absent",
               [%{"old_text" => "", "new_text" => "Checked: on device"}],
               "missing-append.txt"
             )

    assert message =~ "does not exist"
    assert message =~ "write_file"
    assert_missing(ctx, "missing-append.txt")
  end

  defp assert_missing(ctx, relative_path) do
    path = Path.join(ctx.context.project_root, relative_path)
    assert {:error, :enoent} = Context.read_file(ctx.context, path)
    refute File.exists?(path)
  end

  defp route_options(:buffer, _root, path) do
    start_supervised!({Buffer.Process, file_path: path})
    []
  end

  defp route_options(:fork, _root, path) do
    start_supervised!({Buffer.Process, file_path: path})
    [fork_store: start_supervised!(BufferForkStore)]
  end

  defp route_options(:changeset, root, _path),
    do: [changeset: start_supervised!({Changeset.Server, project_root: root})]

  defp route_options(route, root, _path) when route in [:direct, :overlay] do
    {:ok, view} = apply(ProjectView, route, [root])
    on_exit(fn -> ProjectView.close(view) end)
    [project_view: view]
  end

  defp edit(ctx, revision, edits, path \\ @relative_path) do
    ctx.edit_file.(%{"path" => path, "expected_revision" => revision, "edits" => edits})
  end

  defp full_revision(read_file, call_id) do
    assert {:ok, %Output{revision: revision}} = read_file.(call_id, %{})
    assert Revision.full_source?(revision)
    Revision.token(revision)
  end

  defp retained_reader(context, spec) do
    %{artifact_store: store} = RetainedContextFixture.new(context.project_root, "edit-file")

    fn call_id, args ->
      scoped = Context.for_tool_call(context, store, "edit-file", call_id)
      Spec.build_callback(spec, scoped).(Map.put(args, "path", @relative_path))
    end
  end
end
