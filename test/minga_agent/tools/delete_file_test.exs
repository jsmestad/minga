defmodule MingaAgent.Tools.DeleteFileTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias MingaAgent.Changeset
  alias MingaAgent.ProjectView
  alias MingaAgent.Test.RetainedContextFixture
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Revision
  alias MingaAgent.Tool.Spec
  alias MingaAgent.Tools

  @moduletag :tmp_dir

  setup %{tmp_dir: root} = tags do
    path = Path.join(root, "delete.txt")
    File.write!(path, "gone soon")
    retained = RetainedContextFixture.new(root, "delete-file")

    opts =
      case Map.get(tags, :route, :changeset) do
        :changeset ->
          [changeset: start_supervised!({Changeset.Server, project_root: root})]

        :overlay ->
          {:ok, view} = ProjectView.overlay(root)
          on_exit(fn -> ProjectView.close(view) end)
          [project_view: view]
      end

    context = Context.new([project_root: root, artifact_store: retained.artifact_store] ++ opts)
    %{context: context, path: path}
  end

  for route <- [:changeset, :overlay] do
    @tag route: route
    test "deletes only the matching revision in the owned #{route} view", ctx do
      revision = full_revision(ctx.context)

      assert {:ok, _} =
               call(ctx.context, "delete_file", %{
                 "path" => "delete.txt",
                 "expected_revision" => revision
               })

      assert {:error, _} = Context.read_file(ctx.context, ctx.path)
      assert File.read!(ctx.path) == "gone soon"

      assert {:error, _} =
               call(ctx.context, "delete_file", %{
                 "path" => "delete.txt",
                 "expected_revision" => revision
               })
    end

    @tag route: route
    test "stale #{route} deletion cannot remove newer content", ctx do
      revision = full_revision(ctx.context)

      assert {:ok, _} =
               call(ctx.context, "write_file", %{
                 "path" => "delete.txt",
                 "mode" => "replace",
                 "content" => "newer content",
                 "expected_revision" => revision
               })

      newer = full_revision(ctx.context)

      assert {:error, message} =
               call(ctx.context, "delete_file", %{
                 "path" => "delete.txt",
                 "expected_revision" => revision
               })

      assert message =~ "stale revision"
      assert full_revision(ctx.context) == newer
      assert {:ok, "newer content"} = Context.read_file(ctx.context, ctx.path)
      assert File.read!(ctx.path) == "gone soon"
    end
  end

  test "deletion requires a revision and rejects absent", ctx do
    for args <- [
          %{"path" => "delete.txt"},
          %{"path" => "delete.txt", "expected_revision" => "absent"}
        ] do
      assert {:error, _} = call(ctx.context, "delete_file", args)
    end

    assert {:ok, "gone soon"} = Context.read_file(ctx.context, ctx.path)
    assert File.read!(ctx.path) == "gone soon"
  end

  test "deletion has no unchecked filesystem fallback", ctx do
    context =
      Context.new(
        project_root: ctx.context.project_root,
        artifact_store: ctx.context.artifact_store
      )

    assert {:error, _} =
             call(context, "delete_file", %{
               "path" => "delete.txt",
               "expected_revision" => full_revision(ctx.context)
             })

    assert File.read!(ctx.path) == "gone soon"
  end

  test "an open direct buffer deletes the file through the buffer, as a Minga step", ctx do
    buffer = start_supervised!({Buffer.Process, file_path: ctx.path})

    context =
      Context.new(
        project_root: ctx.context.project_root,
        artifact_store: ctx.context.artifact_store
      )

    assert {:ok, _} =
             call(context, "delete_file", %{
               "path" => "delete.txt",
               "expected_revision" => full_revision(context)
             })

    refute File.exists?(ctx.path)
    assert Buffer.content(buffer) == ""
    refute Buffer.dirty?(buffer)
    assert {:ok, 1} = Buffer.undo_agent_session(buffer)
    assert Buffer.content(buffer) == "gone soon"
  end

  test "the read/delete pair unlinks the named alias without deleting its open backing file",
       ctx do
    root = ctx.context.project_root
    alias_path = Path.join(root, "alias.txt")
    File.ln_s!("delete.txt", alias_path)
    buffer = start_supervised!({Buffer.Process, file_path: ctx.path})
    {:ok, view} = ProjectView.direct(root)
    on_exit(fn -> ProjectView.close(view) end)

    context =
      Context.new(
        project_root: root,
        project_view: view,
        artifact_store: ctx.context.artifact_store
      )

    assert {:ok, _result} =
             call(context, "delete_file", %{
               "path" => "alias.txt",
               "expected_revision" => full_revision(context, "alias.txt")
             })

    assert File.read_link(alias_path) == {:error, :enoent}
    assert File.read!(ctx.path) == "gone soon"
    assert Buffer.content(buffer) == "gone soon"
  end

  test "a direct buffer holding recovered text refuses and tells Minga to ask for SPC q u", ctx do
    buffer = start_supervised!({Buffer.Process, file_path: ctx.path})

    # The buffer holds recovered text when it cannot move an unadoptable swap aside; its swap owner's transition
    # stands in for that, because a test cannot make a directory unwritable for a root user.
    :sys.replace_state(buffer, fn state ->
      %{state | swap: Minga.Buffer.State.Swap.hold_for_recovery(state.swap)}
    end)

    context =
      Context.new(
        project_root: ctx.context.project_root,
        artifact_store: ctx.context.artifact_store
      )

    assert {:error, refusal} =
             call(context, "delete_file", %{
               "path" => "delete.txt",
               "expected_revision" => full_revision(context)
             })

    assert refusal ==
             "#{ctx.path} has recovered unsaved text the user has not restored or discarded. " <>
               "Your edit was not made. Ask the user to restore or discard it with SPC q u."

    assert File.read!(ctx.path) == "gone soon"
    assert Buffer.content(buffer) == "gone soon"
  end

  defp full_revision(context, path \\ "delete.txt") do
    assert {:ok, %Output{} = output} = call(context, "read_file", %{"path" => path})
    assert Revision.full_source?(output.revision)
    Revision.token(output.revision)
  end

  defp call(context, name, args) do
    spec = Enum.find(Tools.all(), &(&1.name == name))

    scoped =
      Context.for_tool_call(
        context,
        context.artifact_store,
        "delete-file",
        "call-#{System.unique_integer([:positive])}"
      )

    Spec.build_callback(spec, scoped).(args)
  end
end
