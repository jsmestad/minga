defmodule MingaAgent.Tools.SaveWaitTest do
  @moduledoc """
  A file tool that edits a buffer with your unsaved edits waits for your save, shows the wait as its partial result, and tells Minga how the wait ended (ADR-0012, decisions 4 and 13).
  """
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias MingaAgent.Test.RetainedContextFixture
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Revision
  alias MingaAgent.Tool.Spec
  alias MingaAgent.ToolRouter.Context, as: RouterContext
  alias MingaAgent.Tools

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    path = Path.join(root, "code.txt")
    File.write!(path, "one\ntwo\nthree\n")
    buffer = start_supervised!({Buffer.Process, file_path: path})
    retained = RetainedContextFixture.new(root, "save-wait")
    test = self()

    context = Context.new(project_root: root, artifact_store: retained.artifact_store)

    context = %{
      context
      | router_context:
          RouterContext.attribute(context.router_context, EditSource.minga("task", "call-1")),
        metadata: %{
          save_wait_callback: fn shown, waiting_on ->
            send(test, {:waiting, shown, waiting_on})
          end
        }
    }

    %{context: context, path: path, buffer: buffer}
  end

  test "an edit waits for your save, says so while it waits, and says it waited when it is made",
       ctx do
    type(ctx.buffer, "ONE")
    call = start_tool(ctx.context, "edit_file", edit_args(ctx.context, "two", "TWO"))

    buffer = ctx.buffer
    assert_receive {:waiting, "code.txt", ^buffer}
    assert File.read!(ctx.path) == "one\ntwo\nthree\n"

    assert :ok = Buffer.save(buffer)
    assert {:ok, text} = Task.await(call, :infinity)
    assert text =~ "Waited for the user to save code.txt, then made the edit."
    assert File.read!(ctx.path) == "ONE\nTWO\nthree\n"
  end

  test "a delete that waited says it deleted the file", ctx do
    type(ctx.buffer, "ONE")
    args = %{"path" => "code.txt", "expected_revision" => revision(ctx.context)}
    call = start_tool(ctx.context, "delete_file", args)
    assert_receive {:waiting, "code.txt", _buffer}

    assert :ok = Buffer.save(ctx.buffer)
    assert {:ok, text} = Task.await(call, :infinity)
    assert text =~ "Waited for the user to save code.txt, then deleted it."
    refute File.exists?(ctx.path)
  end

  test "an edit whose text changed while it waited tells Minga to read the file again", ctx do
    type(ctx.buffer, "ONE")
    call = start_tool(ctx.context, "edit_file", edit_args(ctx.context, "two", "TWO"))
    assert_receive {:waiting, "code.txt", _buffer}

    assert {:ok, _version} =
             Buffer.Process.replace_byte_range_if_version(
               ctx.buffer,
               Buffer.version(ctx.buffer),
               {1, 0},
               3,
               "deux",
               EditSource.user()
             )

    assert :ok = Buffer.save(ctx.buffer)

    assert {:error,
            "code.txt changed while you waited for the user to save it, so your edit was not made. Read the file again before editing it."} =
             Task.await(call, :infinity)
  end

  test "a stop drops the wait at once and tells Minga the edit was not made", ctx do
    type(ctx.buffer, "ONE")
    call = start_tool(ctx.context, "edit_file", edit_args(ctx.context, "two", "TWO"))
    assert_receive {:waiting, "code.txt", _buffer}

    assert ["call-1"] = Buffer.drop_minga_waits(ctx.buffer, "task")

    assert {:error, "Stopped while waiting for the user to save code.txt; the edit was not made."} =
             Task.await(call, :infinity)

    assert :ok = Buffer.save(ctx.buffer)
    assert File.read!(ctx.path) == "ONE\ntwo\nthree\n"
  end

  defp start_tool(context, name, args) do
    spec = Enum.find(Tools.all(), &(&1.name == name))
    scoped = Context.for_tool_call(context, context.artifact_store, "save-wait", "call-1")
    Task.async(fn -> Spec.build_callback(spec, scoped).(args) end)
  end

  defp edit_args(context, old, new) do
    %{
      "path" => "code.txt",
      "expected_revision" => revision(context),
      "edits" => [%{"old_text" => old, "new_text" => new}]
    }
  end

  # The revision Minga reads includes your unsaved edit.
  defp revision(context) do
    spec = Enum.find(Tools.all(), &(&1.name == "read_file"))
    scoped = Context.for_tool_call(context, context.artifact_store, "save-wait", "read")
    assert {:ok, %Output{} = output} = Spec.build_callback(spec, scoped).(%{"path" => "code.txt"})
    Revision.token(output.revision)
  end

  defp type(buffer, text) do
    assert {:ok, _version} =
             Buffer.Process.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               {0, 0},
               3,
               text,
               EditSource.user()
             )
  end
end
