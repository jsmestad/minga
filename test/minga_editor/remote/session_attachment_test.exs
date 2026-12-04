defmodule MingaEditor.Remote.SessionAttachmentTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias MingaEditor.Remote.SessionClient.Attachment

  test "the subscriber exposes no OTP debug status and crash diagnostics omit private inputs" do
    token = "synthetic-attach-token"
    receipt = String.duplicate("fixture-receipt!", 2)
    callback = "synthetic-oauth-callback"

    assert {:ok, %Attachment{pid: endpoint, capability: authority} = driver} =
             Attachment.start(self(), "status-test", self())

    session = self()
    assert :ok = Attachment.bind(driver, session, token)
    send(endpoint, {:agent_question_attachment, session, receipt})
    assert :ok = Attachment.commit(driver)
    assert_receive {:remote_agent_authority_ready, ^endpoint, ^session}

    refute inspect(driver) =~ inspect(authority)
    assert {:timeout, _} = catch_exit(:sys.log(endpoint, true, 25))
    assert {:timeout, _} = catch_exit(:sys.get_status(endpoint, 25))

    monitor = Process.monitor(endpoint)

    log =
      capture_log(fn ->
        assert {:error, :not_driver} =
                 Attachment.run(driver, {:complete_oauth, :invalid, callback})

        assert_receive {:remote_agent_down, ^endpoint, ^session, :attachment_failed}
        assert_receive {:DOWN, ^monitor, :process, ^endpoint, :normal}
        Logger.flush()
      end)

    assert log =~ "Remote attachment stopped after an internal failure"

    for sentinel <- [token, receipt, callback, inspect(authority)] do
      refute log =~ sentinel
    end
  end

  test "losing the editor retires its subscriber and rejects further commands" do
    owner =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    assert {:ok, %Attachment{pid: endpoint} = driver} =
             Attachment.start(owner, "owner-test", self())

    monitor = Process.monitor(endpoint)
    assert :ok = Attachment.bind(driver, self(), nil)
    send(owner, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^endpoint, :normal}
    assert {:error, :not_driver} = Attachment.run(driver, {:composer, :read})
  end

  test "events arriving after capture but before editor commit are still delivered" do
    session = self()

    assert {:ok, %Attachment{pid: endpoint} = driver} =
             Attachment.start(self(), "catch-up-test", session)

    assert :ok = Attachment.bind(driver, session, nil)
    send(endpoint, {:agent_event, session, :messages_changed})
    assert {:error, :not_driver} = Attachment.run(driver, {:composer, :read})
    refute_received {:remote_agent_event, ^endpoint, ^session, :messages_changed}

    assert :ok = Attachment.commit(driver)
    assert_receive {:remote_agent_event, ^endpoint, ^session, :messages_changed}
  end
end
