defmodule MingaAgent.Session.PrefixClarificationTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  alias MingaAgent.Session

  @timeout 5_000

  for {response, outcome} <- [
        {{:choice, 1}, %{"status" => "answered", "answer" => "Keep existing output"}},
        {{:text, "Keep café output"}, %{"status" => "answered", "answer" => "Keep café output"}},
        {:cancel, %{"status" => "cancelled"}}
      ] do
    test "a capable driver resolves one exact durable clarification with #{inspect(response)}",
         context do
      prompt = "Which behavior should I preserve?"
      choices = ["Keep output format", "Keep existing output"]

      session =
        start_session(context,
          questions?: true,
          tool_calls: [{"ask_user", %{"prompt" => prompt, "choices" => choices}, "clarify-1"}]
        )

      assert :ok = Session.send_prompt(session, "Clarify the behavior")
      assert_receive {:transport_request, 1, _, options}, @timeout
      assert Enum.any?(options[:tools], &(&1.name == "ask_user"))

      assert_receive {:agent_event, ^session, {:question_requested, target, question}}, @timeout
      assert %{prompt: ^prompt, choices: ^choices} = question
      assert {^target, ^question} = Session.pending_question(session)
      refute_receive {:transport_request, 2, _, _}, 0
      assert :ok = Session.unsubscribe(session)
      assert {^target, ^question} = Session.pending_question(session)
      assert :ok = Session.subscribe(session, self(), role: :viewer, questions?: true)

      assert {:error, :not_driver} =
               Session.respond_to_question_as(session, self(), target, :cancel)

      assert :ok = Session.claim_driver(session, self())

      assert {:error, :invalid_answer} =
               Session.respond_to_question_as(session, self(), target, {:choice, 12})

      assert :ok =
               Session.respond_to_question_as(
                 session,
                 self(),
                 target,
                 unquote(Macro.escape(response))
               )

      assert {:error, :question_not_found} =
               Session.respond_to_question_as(session, self(), target, :cancel)

      assert_receive {:transport_request, 2, messages, _}, @timeout
      assert [%{tool_call_id: "clarify-1"} = result] = Enum.filter(messages, &(&1.role == :tool))

      assert JSON.decode!(Enum.map_join(result.content, "", & &1.text)) ==
               unquote(Macro.escape(outcome))

      await_done(session, "ask_user")
      assert saved_tool_result(context, session, "clarify-1").content == result.content
      assert Session.list_tool_trust(session) == %{}
    end
  end

  test "a session without a capable driver does not advertise clarification", context do
    session = start_session(context, tool_call?: false)
    assert :ok = Session.send_prompt(session, "No clarification surface")
    assert_receive {:transport_request, 1, _, options}, @timeout
    refute Enum.any?(options[:tools], &(&1.name == "ask_user"))
    await_idle(session)
  end

  for initially_capable? <- [true, false] do
    test "retained native history does not change its tool schema when driver capability was #{initially_capable?}",
         context do
      initial = unquote(initially_capable?)
      session = start_session(context, questions?: initial, tool_call?: false)

      assert :ok = Session.send_prompt(session, "Before capability change")
      assert_receive {:transport_request, 1, _, before}, @timeout
      assert Enum.any?(before[:tools], &(&1.name == "ask_user")) == initial
      await_idle(session)

      assert :ok = Session.unsubscribe(session)
      assert :ok = Session.subscribe(session, self(), questions?: not initial)

      assert :ok = Session.send_prompt(session, "After capability change")
      assert_receive {:transport_request, 2, _, current}, @timeout
      assert Enum.any?(current[:tools], &(&1.name == "ask_user")) == initial
      await_idle(session)
    end
  end

  for answer_queued_first? <- [true, false] do
    test "a dead clarification worker cannot answer or open the next question, answer queued first: #{answer_queued_first?}",
         context do
      session =
        start_session(context,
          questions?: true,
          tool_calls: [
            {"ask_user", %{"prompt" => "Which output?"}, "first-question"},
            {"ask_user", %{"prompt" => "Which format?"}, "second-question"}
          ]
        )

      assert :ok = Session.send_prompt(session, "Clarify both settings")
      assert_receive {:agent_event, ^session, {:question_requested, target, _}}, @timeout
      assert target.tool_call_id == "first-question"

      %{turn_execution: execution} = :sys.get_state(session)
      %{reply_to: {worker, _}} = Session.TurnExecution.pending_question(execution)

      if unquote(answer_queued_first?) do
        assert :ok = :sys.suspend(session)
        reply = make_ref()

        try do
          send(
            session,
            {:"$gen_call", {self(), reply}, {:respond_to_question_as, self(), target, :cancel}}
          )

          stop_question_worker(worker)
        after
          :sys.resume(session)
        end

        assert_receive {^reply, {:error, :question_not_found}}, @timeout
      else
        stop_question_worker(worker)
      end

      assert_receive {:agent_event, ^session, {:question_interrupted, ^target}}, @timeout
      assert_receive {:agent_event, ^session, {:error, _message}}, @timeout
      assert Session.pending_question(session) == nil

      assert {:error, :question_not_found} =
               Session.respond_to_question_as(session, self(), target, :cancel)

      refute_receive {:agent_event, ^session, {:question_cancelled, ^target}}, 0
      refute_receive {:agent_event, ^session, {:question_requested, _, _}}, 0
      refute_receive {:transport_request, 2, _, _}, 0
    end
  end

  test "aborting a waiting clarification retires its exact target without answering", context do
    session =
      start_session(context,
        questions?: true,
        tool_calls: [{"ask_user", %{"prompt" => "Which output?"}, "interrupted-question"}]
      )

    assert :ok = Session.send_prompt(session, "Clarify first")
    assert_receive {:agent_event, ^session, {:question_requested, target, _}}, @timeout
    assert :ok = Session.abort(session)
    assert_receive {:agent_event, ^session, {:question_interrupted, ^target}}, @timeout
    assert Session.pending_question(session) == nil

    assert {:error, :question_not_found} =
             Session.respond_to_question_as(session, self(), target, {:text, "Too late"})

    refute_receive {:transport_request, 2, _, _}, 0
  end

  test "reopening a waiting clarification makes the interruption explicit without asking again",
       context do
    session =
      start_session(context,
        questions?: true,
        tool_calls: [{"ask_user", %{"prompt" => "Which output?"}, "restart-question"}]
      )

    record = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "Clarify before restart")
    assert_receive {:transport_request, 1, _, _}, @timeout
    assert_receive {:agent_event, ^session, {:question_requested, target, _}}, @timeout
    assert :ok = stop_supervised!({:session, context.suffix})

    restored = start_session(context, questions?: true, tool_call?: false)
    assert :ok = Session.load_session(restored, record)
    assert Session.pending_question(restored) == nil

    assert {:error, :question_not_found} =
             Session.respond_to_question_as(restored, self(), target, {:text, "Too late"})

    result = saved_tool_result(context, restored, "restart-question")
    assert Enum.map_join(result.content, "", & &1.text) =~ "Clarification interrupted"
    refute_receive {:transport_request, _, _, _}, 0
  end

  defp stop_question_worker(worker) do
    monitor = Process.monitor(worker)
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, @timeout
  end
end
