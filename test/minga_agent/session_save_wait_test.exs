defmodule MingaAgent.SessionSaveWaitTest do
  @moduledoc """
  A file edit that waits for the user's save is the tool call's partial result and makes the task wait for you, and a stop drops it at once (ADR-0012, decisions 4, 12 and 13).
  """
  use Minga.Test.SessionCase, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation

  @moduletag :tmp_dir

  test "the wait is the call's partial result, and a stop drops it with the edit not made", %{
    tmp_dir: dir
  } do
    session = start_subscribed_session()
    assert :ok = Session.continue(session)

    send_provider_event(session, %Event.ToolStart{
      tool_call_id: "tc1",
      name: "edit_file",
      args: %{}
    })

    {buffer, path} = dirty_buffer(dir)
    task_id = :sys.get_state(session).session_id
    call = park_edit(buffer, path, EditSource.minga(task_id, "tc1"))

    send_provider_event(session, %Event.ToolWaitingForSave{
      tool_call_id: "tc1",
      name: "edit_file",
      path: "code.txt",
      buffer: buffer
    })

    assert_receive {:agent_event, ^session, {:tool_waiting_for_save, "tc1", "code.txt"}}
    assert_receive {:agent_event, ^session, {:tool_update, "tc1", "edit_file", partial}}
    assert partial == "Waiting for you to save code.txt"
    assert %{status: :running, result: ^partial} = tool_call(session)

    assert %{stop_target: {_, _} = target} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, target)

    # The buffer dropped the edit before the stop returned, so the save cannot let it land.
    assert {:error, :stopped_while_waiting} = Task.await(call, :infinity)
    assert :ok = Buffer.save(buffer)
    assert File.read!(path) == "ONE\ntwo\n"

    assert %{status: :cancelled, result: result} = tool_call(session)
    assert result == "Stopped while waiting for the user to save code.txt; the edit was not made."
  end

  test "a call that ends is no longer waiting", %{
    tmp_dir: dir
  } do
    session = start_subscribed_session()
    assert :ok = Session.continue(session)

    send_provider_event(session, %Event.ToolStart{
      tool_call_id: "tc1",
      name: "edit_file",
      args: %{}
    })

    {buffer, _path} = dirty_buffer(dir)

    send_provider_event(session, %Event.ToolWaitingForSave{
      tool_call_id: "tc1",
      name: "edit_file",
      path: "code.txt",
      buffer: buffer
    })

    send_provider_event(session, %Event.ToolEnd{
      tool_call_id: "tc1",
      name: "edit_file",
      outcome: :complete,
      result: "Waited for the user to save code.txt, then made the edit."
    })

    assert :sys.get_state(session).save_waits == %{}
  end

  defp tool_call(session) do
    {:tool_call, tool_call} =
      session |> Session.messages() |> Enum.find(&match?({:tool_call, _}, &1))

    tool_call
  end

  defp dirty_buffer(dir) do
    path = Path.join(dir, "code.txt")
    File.write!(path, "one\ntwo\n")
    buffer = start_supervised!({Buffer.Process, file_path: path})

    assert {:ok, _version} =
             Buffer.Process.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               {0, 0},
               3,
               "ONE",
               EditSource.user()
             )

    {buffer, path}
  end

  defp park_edit(buffer, path, source) do
    test = self()
    {content, version} = Buffer.content_with_version(buffer)
    expected = FileMutation.revision(content, version, {:buffer, path})

    call =
      Task.async(fn ->
        Buffer.conditional_mutate(
          buffer,
          expected,
          {:edit, [{"two", "TWO"}]},
          {:buffer, path},
          source,
          on_wait: fn _buffer -> send(test, :parked) end
        )
      end)

    assert_receive :parked
    call
  end
end
