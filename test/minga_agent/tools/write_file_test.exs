defmodule MingaAgent.Tools.WriteFileTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Test.TempDir
  alias MingaAgent.Changeset
  alias MingaAgent.ProjectView
  alias MingaAgent.Test.RetainedContextFixture
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Revision
  alias MingaAgent.Tool.Spec
  alias MingaAgent.Tools

  @relative_path "existing.txt"
  @original "original"

  setup_all do
    specs = Tools.all()

    %{
      write_spec: Enum.find(specs, &(&1.name == "write_file")),
      read_spec: Enum.find(specs, &(&1.name == "read_file"))
    }
  end

  for route <- [:changeset, :overlay, :direct] do
    @tag route: route
    test "explicit create through #{route} preserves Unicode, empty files, and nested paths",
         %{write_spec: spec, route: route} do
      ctx = start_route(spec, route)

      for {relative_path, content} <- [{"a/b/unicode.txt", "Ελληνικά 日本語"}, {"empty.txt", ""}] do
        assert {:ok, _} =
                 ctx.write_file.(%{
                   "path" => relative_path,
                   "mode" => "create",
                   "content" => content,
                   "expected_revision" => "absent"
                 })

        path = Path.join(ctx.context.project_root, relative_path)
        assert {:ok, ^content} = Context.read_file(ctx.context, path)

        if route == :direct do
          assert File.read!(path) == content
        else
          refute File.exists?(path)
        end
      end

      for mode <- ["create", "replace"] do
        assert {:error, _} =
                 ctx.write_file.(%{
                   "path" => @relative_path,
                   "mode" => mode,
                   "content" => "must not commit",
                   "expected_revision" => "absent"
                 })

        assert {:ok, @original} = Context.read_file(ctx.context, ctx.path)
        assert File.read!(ctx.path) == @original
      end
    end
  end

  for route <- [:changeset, :overlay, :direct, :buffer] do
    @tag route: route
    test "replace through #{route} requires the current full read revision",
         %{route: route} = specs do
      ctx = start_route(specs.write_spec, route)

      %{artifact_store: store} =
        RetainedContextFixture.new(ctx.context.project_root, "write-file")

      revision = full_revision(ctx.context, store, specs.read_spec, "before")
      content = if route == :buffer, do: "", else: "Ελληνικά 日本語"

      args = %{
        "path" => @relative_path,
        "mode" => "replace",
        "content" => content,
        "expected_revision" => revision
      }

      if route == :changeset do
        assert_replace_guards(ctx, args)
      end

      assert {:ok, _} = ctx.write_file.(args)
      assert {:ok, ^content} = Context.read_file(ctx.context, ctx.path)
      newer = full_revision(ctx.context, store, specs.read_spec, "after")
      refute newer == revision

      assert {:error, message} = ctx.write_file.(%{args | "content" => "stale"})
      assert message =~ "stale revision"
      assert {:ok, ^content} = Context.read_file(ctx.context, ctx.path)
      assert full_revision(ctx.context, store, specs.read_spec, "after-refusal") == newer

      disk_bytes = if route in [:buffer, :direct], do: content, else: @original
      assert File.read!(ctx.path) == disk_bytes

      if route == :buffer do
        {:ok, buffer} = Buffer.pid_for_path(ctx.path)
        refute Buffer.dirty?(buffer)
        assert {:ok, 1} = Buffer.undo_agent_session(buffer)
        assert Buffer.content(buffer) == @original
      end
    end
  end

  test "no editable route is not permission to write the filesystem", %{write_spec: spec} do
    root = TempDir.create!()
    write_file = Spec.build_callback(spec, Context.new(project_root: root))

    assert {:error, message} =
             write_file.(%{
               "path" => "unchecked.txt",
               "mode" => "create",
               "content" => "unchecked",
               "expected_revision" => "absent"
             })

    assert message =~ "editable_view_unavailable"
    refute File.exists?(Path.join(root, "unchecked.txt"))
  end

  defp assert_replace_guards(ctx, args) do
    assert {:error, _} = ctx.write_file.(Map.delete(args, "mode"))
    assert {:error, _} = ctx.write_file.(Map.delete(args, "expected_revision"))
    assert {:ok, @original} = Context.read_file(ctx.context, ctx.path)

    assert {:error, _} = ctx.write_file.(%{args | "path" => "missing.txt"})
    path = Path.join(ctx.context.project_root, "missing.txt")
    assert {:error, :enoent} = Context.read_file(ctx.context, path)
    refute File.exists?(path)
  end

  defp start_route(spec, route) do
    root = TempDir.create!()
    path = Path.join(root, @relative_path)
    File.write!(path, @original)

    opts =
      case route do
        :changeset ->
          [changeset: start_supervised!({Changeset.Server, project_root: root})]

        :buffer ->
          start_supervised!({Buffer.Process, file_path: path})
          []

        route when route in [:direct, :overlay] ->
          {:ok, view} = apply(ProjectView, route, [root])
          on_exit(fn -> ProjectView.close(view) end)
          [project_view: view]
      end

    context = Context.new([project_root: root] ++ opts)
    %{context: context, path: path, write_file: Spec.build_callback(spec, context)}
  end

  defp full_revision(context, store, spec, call_id) do
    scoped = Context.for_tool_call(context, store, "write-file", call_id)
    read_file = Spec.build_callback(spec, scoped)
    assert {:ok, %Output{revision: revision}} = read_file.(%{"path" => @relative_path})
    assert Revision.full_source?(revision)
    Revision.token(revision)
  end
end
