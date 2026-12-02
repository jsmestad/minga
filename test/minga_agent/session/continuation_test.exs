defmodule MingaAgent.Session.ContinuationTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.ContinuationCodec
  alias MingaAgent.Session.Outcome
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Range
  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.ToolCall

  test "Stop cancels only an exact pending call and never overwrites admission or saved truth" do
    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "stop-request", 1, "inspect")

    assistant =
      Context.assistant("",
        tool_calls: [ToolCall.new("first", "shell", "{}"), ToolCall.new("call", "shell", "{}")]
      )

    {:ok, checkpoint_id, pending} =
      Continuation.checkpoint_tool_group(
        continuation,
        request.request_id,
        request.messages ++ [assistant],
        [
          %{tool_call_id: "first", name: "shell", arguments: %{}},
          %{tool_call_id: "call", name: "shell", arguments: %{}}
        ]
      )

    {:ok, admitted} =
      Continuation.admit_tool_effect(
        pending,
        request.request_id,
        checkpoint_id,
        "call",
        "shell",
        %{}
      )

    saved =
      Context.tool_result_message("shell", "call", "expired", %{
        tool_outcome: :error,
        tool_outcome_reason: :approval_timeout,
        is_error: true
      })

    {:ok, completed} =
      Continuation.complete_tool_effect(pending, request.request_id, checkpoint_id, "call", saved)

    assert {:ok, cancelled} =
             Continuation.cancel_unadmitted_tool(
               pending,
               request.request_id,
               checkpoint_id,
               "call"
             )

    [%{tool_call_id: "first", status: :pending}, %{status: {:completed, cancellation}}] =
      cancelled.tool_checkpoint.calls

    assert cancellation.metadata.tool_outcome == :cancelled
    assert cancellation.metadata.is_error
    assert cancellation.metadata.minga_effect_status == :not_executed

    assert {:error, :effect_already_admitted} =
             Continuation.cancel_unadmitted_tool(
               admitted,
               request.request_id,
               checkpoint_id,
               "call"
             )

    assert {:already_completed, ^saved} =
             Continuation.cancel_unadmitted_tool(
               completed,
               request.request_id,
               checkpoint_id,
               "call"
             )

    assert {:error, :stale_checkpoint} =
             Continuation.cancel_unadmitted_tool(pending, "stale", checkpoint_id, "call")

    assert {:error, :unknown_tool_call} =
             Continuation.cancel_unadmitted_tool(
               pending,
               request.request_id,
               checkpoint_id,
               "unknown"
             )

    assert {:error, :stale_checkpoint} =
             Continuation.cancel_unadmitted_tool(
               Continuation.new(),
               request.request_id,
               checkpoint_id,
               "call"
             )

    assert {:error, :stale_checkpoint} =
             Continuation.cancel_unadmitted_tool(
               Continuation.cancel(pending),
               request.request_id,
               checkpoint_id,
               "call"
             )
  end

  test "a call stopped while it waited for the user's save ends not executed, and the model is told so" do
    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "save-wait-request", 1, "edit")

    assistant = Context.assistant("", tool_calls: [ToolCall.new("edit", "edit_file", "{}")])

    {:ok, checkpoint_id, pending} =
      Continuation.checkpoint_tool_group(
        continuation,
        request.request_id,
        Enum.concat(request.messages, [assistant]),
        [%{tool_call_id: "edit", name: "edit_file", arguments: %{}}]
      )

    {:ok, admitted} =
      Continuation.admit_tool_effect(
        pending,
        request.request_id,
        checkpoint_id,
        "edit",
        "edit_file",
        %{}
      )

    text = "Stopped while waiting for the user to save lib/a.ex; the edit was not made."
    assert {:ok, stopped} = Continuation.stop_waiting_tool(admitted, "edit", text)

    [%{status: {:completed, result}}] = stopped.tool_checkpoint.calls
    assert result.metadata.tool_outcome == :cancelled
    assert result.metadata.minga_effect_status == :not_executed

    {reconciled, [%{status: :completed}]} = Continuation.reconcile_interrupted(stopped, 1)
    assert Enum.any?(reconciled.messages, &(&1 == result))

    assert {:error, :unknown_tool_call} = Continuation.stop_waiting_tool(admitted, "other", text)

    assert {:error, :missing_tool_checkpoint} =
             Continuation.stop_waiting_tool(Continuation.new(), "edit", text)
  end

  test "effect transitions reject stale identities before considering terminal status" do
    request_id = "effect-request"

    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), request_id, 1, "inspect")

    assistant = Context.assistant("", tool_calls: [ToolCall.new("call", "shell", "{}")])

    {:ok, checkpoint_id, pending} =
      Continuation.checkpoint_tool_group(
        continuation,
        request_id,
        request.messages ++ [assistant],
        [%{tool_call_id: "call", name: "shell", arguments: %{}}]
      )

    metadata = %{tool_outcome: :complete, is_error: false}
    saved = Context.tool_result_message("shell", "call", "done", metadata)
    wrong_result = Context.tool_result_message("shell", "unrelated", "done", metadata)
    other_result = Context.tool_result_message("shell", "call", "different outcome", metadata)

    assert {:ok, completed} =
             Continuation.complete_tool_effect(pending, request_id, checkpoint_id, "call", saved)

    for {state, request, checkpoint, call, rejection} <- [
          {continuation, "stale", "stale", "unknown", :missing_tool_checkpoint},
          {completed, "stale", "stale", "unknown", :stale_request},
          {completed, request_id, "stale", "unknown", :stale_checkpoint},
          {completed, request_id, checkpoint_id, "unknown", :unknown_tool_call}
        ] do
      assert {:error, ^rejection} =
               Continuation.admit_tool_effect(state, request, checkpoint, call, "wrong-name", %{})

      assert {:error, ^rejection} =
               Continuation.complete_tool_effect(state, request, checkpoint, call, wrong_result)
    end

    assert {:error, :tool_call_identity_mismatch} =
             Continuation.admit_tool_effect(
               completed,
               request_id,
               checkpoint_id,
               "call",
               "shell",
               %{
                 "different" => true
               }
             )

    assert {:error, :tool_result_identity_mismatch} =
             Continuation.complete_tool_effect(
               completed,
               request_id,
               checkpoint_id,
               "call",
               wrong_result
             )

    assert {:error, :conflicting_tool_outcome} =
             Continuation.complete_tool_effect(
               completed,
               request_id,
               checkpoint_id,
               "call",
               other_result
             )

    assert {:ok, ^completed} =
             Continuation.complete_tool_effect(
               completed,
               request_id,
               checkpoint_id,
               "call",
               saved
             )
  end

  test "a retried round and a restored checkpoint retain one exact frozen steering suffix" do
    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "steered-request", 1, "inspect")

    assistant = Context.assistant("", tool_calls: [ToolCall.new("call", "shell", "{}")])
    source = request.messages ++ [assistant]
    steering = Context.user("Keep the existing output")
    later = Context.user("A later instruction")
    saved = Context.tool_result_message("shell", "call", "saved")

    assert {:ok, checkpoint_id, pending} =
             Continuation.checkpoint_tool_group(continuation, request.request_id, source, [
               %{tool_call_id: "call", name: "shell", arguments: %{}}
             ])

    assert {:error, :unresolved_tool_checkpoint} =
             Continuation.freeze_dispatch_source(pending, checkpoint_id, [steering])

    assert {:ok, completed} =
             Continuation.complete_tool_effect(
               pending,
               request.request_id,
               checkpoint_id,
               "call",
               saved
             )

    exact = source ++ [saved, steering]

    assert {:ok, ^exact, frozen} =
             Continuation.freeze_dispatch_source(completed, checkpoint_id, [steering])

    assert {:error, :invalid_steering} =
             Continuation.freeze_dispatch_source(frozen, checkpoint_id, [later])

    assert {:ok, ^exact, _same_source} =
             Continuation.freeze_dispatch_source(frozen, checkpoint_id, [])

    assert {:ok, restored} = frozen |> ContinuationCodec.encode() |> ContinuationCodec.decode()
    assert {reconciled, _} = Continuation.reconcile_interrupted(restored, 2)
    assert reconciled.messages == exact
  end

  describe "job notices" do
    test "a notice freezes once between tool results and steering and survives restore" do
      {request, checkpoint_id, completed, source, saved} = completed_checkpoint()
      steering = Context.user("Keep the existing output")
      notice = job_notice(["job-1", "job-2"])

      exact = source ++ [saved, notice, steering]

      assert {:ok, ^exact, frozen} =
               Continuation.freeze_dispatch_source(completed, checkpoint_id, [steering], notice)

      # A retried dispatch reuses the frozen source and cannot fold a second notice.
      assert {:ok, ^exact, _same} =
               Continuation.freeze_dispatch_source(frozen, checkpoint_id, [], nil)

      assert {:error, :invalid_job_notice} =
               Continuation.freeze_dispatch_source(frozen, checkpoint_id, [], notice)

      # The next tool group and the final outcome must extend the frozen source, notice included.
      next_call = Context.assistant("", tool_calls: [ToolCall.new("next", "shell", "{}")])
      next_calls = [%{tool_call_id: "next", name: "shell", arguments: %{}}]

      assert {:ok, _next_id, _next} =
               Continuation.checkpoint_tool_group(
                 frozen,
                 request.request_id,
                 Enum.concat(exact, [next_call]),
                 next_calls
               )

      assert {:error, _without_notice} =
               Continuation.checkpoint_tool_group(
                 frozen,
                 request.request_id,
                 source ++ [saved, steering, next_call],
                 next_calls
               )

      final = Enum.concat(exact, [Context.assistant("done")])
      assert {:ok, completed_turn} = Continuation.complete(frozen, Outcome.new(request, final), 2)
      assert completed_turn.messages == final

      assert {:ok, restored} = frozen |> ContinuationCodec.encode() |> ContinuationCodec.decode()
      assert restored.tool_checkpoint.notice == notice
      assert {reconciled, _} = Continuation.reconcile_interrupted(restored, 2)
      assert reconciled.messages == exact
    end

    test "a notice is refused at the initial source, as steering, and when malformed" do
      {_request, checkpoint_id, completed, _source, _saved} = completed_checkpoint()
      notice = job_notice(["job-1"])

      {:ok, initial_request, initial} =
        Continuation.begin_request(Continuation.new(), "r", 1, "x")

      assert {:error, :stale_dispatch} =
               Continuation.begin_dispatch(
                 initial,
                 initial_request.request_id,
                 :initial,
                 [],
                 notice,
                 self()
               )

      assert {:error, :invalid_steering} =
               Continuation.freeze_dispatch_source(completed, checkpoint_id, [notice], nil)

      for forged <- [
            Context.user("Background job job-1 finished"),
            %{notice | role: :assistant},
            %{notice | metadata: %{minga_origin: :job_notice, job_ids: []}},
            %{notice | metadata: %{minga_origin: :job_notice, job_ids: ["job-1", "job-1"]}}
          ] do
        assert {:error, :invalid_job_notice} =
                 Continuation.freeze_dispatch_source(completed, checkpoint_id, [], forged)

        assert {:error, :invalid_job_notice} =
                 Continuation.begin_host_request(Continuation.new(), "host", 1, forged)
      end
    end

    test "a host request appends only the notice and is refused while a request is active" do
      notice = job_notice(["job-3"])

      assert {:ok, request, active} =
               Continuation.begin_host_request(Continuation.new(), "host", 4, notice)

      assert request.messages == [notice]
      assert request.turn_id == 4

      assert {:error, :request_active} =
               Continuation.begin_host_request(active, "again", 5, notice)

      {_request, _id, with_checkpoint, _source, _saved} = completed_checkpoint()

      assert {:error, :effect_reconciliation_required} =
               Continuation.begin_host_request(
                 Continuation.cancel(with_checkpoint),
                 "host",
                 6,
                 notice
               )
    end
  end

  defp completed_checkpoint do
    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "notice-request", 1, "inspect")

    assistant = Context.assistant("", tool_calls: [ToolCall.new("call", "shell", "{}")])
    source = Enum.concat(request.messages, [assistant])
    saved = Context.tool_result_message("shell", "call", "saved")

    {:ok, checkpoint_id, pending} =
      Continuation.checkpoint_tool_group(continuation, request.request_id, source, [
        %{tool_call_id: "call", name: "shell", arguments: %{}}
      ])

    {:ok, completed} =
      Continuation.complete_tool_effect(pending, request.request_id, checkpoint_id, "call", saved)

    {request, checkpoint_id, completed, source, saved}
  end

  defp job_notice(ids) do
    now = DateTime.utc_now()

    ids
    |> Enum.map(fn id ->
      spec = %{command: "make #{id}", cwd: "/tmp", background?: true, timeout_secs: 30}

      id
      |> MingaAgent.Session.JobLedger.Record.admit(1, spec, now)
      |> MingaAgent.Session.JobLedger.Record.settle(:completed, 0, %{}, now)
    end)
    |> MingaAgent.Session.JobNotice.message()
  end

  test "codec preserves attachments, provider-native blocks, tool groups, and reasoning signatures" do
    reasoning = %ReasoningDetails{
      text: "private reasoning",
      signature: <<0, 1, 255>>,
      encrypted?: true,
      provider: :anthropic,
      format: "anthropic-v1",
      index: 2,
      provider_data: %{"redacted_thinking" => <<3, 4, 5>>}
    }

    tool_call = ToolCall.new("call-1", "read_file", ~s({"path":"README.md"}))

    messages = [
      Context.system("system"),
      Context.user([
        ContentPart.text("inspect"),
        ContentPart.image(<<0, 255, 10>>, "image/png"),
        ContentPart.owned_file_id("file-1", :anthropic,
          media_type: "application/pdf",
          provider_metadata: %{"signature" => <<7, 8>>}
        )
      ]),
      %Message{
        role: :assistant,
        content: [
          ContentPart.text("working"),
          ContentPart.provider_block(
            :anthropic,
            %{"type" => "server_tool_use", "signature" => <<9, 0, 9>>}
          )
        ],
        tool_calls: [tool_call],
        reasoning_details: [reasoning]
      },
      Context.tool_result_message("read_file", "call-1", "contents", %{
        is_error: false,
        tool_outcome: :complete
      })
    ]

    branch = %{messages: messages, boundaries: []}

    assert {:ok, continuation} =
             Continuation.restore(messages, 4, 4, [], %{"branch" => branch}, :lossless)

    assert {:ok, restored} =
             continuation |> ContinuationCodec.encode() |> ContinuationCodec.decode()

    assert restored.messages == messages
    assert restored.branch_messages["branch"].messages == branch.messages
    assert restored.branch_messages["branch"].boundaries == branch.boundaries
  end

  test "codec restores the exact active request after a process interruption" do
    assert {:ok, request, continuation} =
             Continuation.begin_request(Continuation.new(), "request-in-flight", 7, [
               ContentPart.text("continue this prompt"),
               ContentPart.image(<<0, 255>>, "image/png")
             ])

    assert {:ok, restored} =
             continuation |> ContinuationCodec.encode() |> ContinuationCodec.decode()

    assert restored.active_request == request
    assert restored.active_request.messages == request.messages
    assert Continuation.interrupt_request(restored).messages == request.messages
  end

  test "stale and duplicate outcomes cannot replace a newer boundary" do
    continuation = Continuation.new()

    assert {:ok, request, continuation} =
             Continuation.begin_request(continuation, "request-1", 1, "hello")

    outcome =
      Outcome.new(request, Enum.concat(request.messages, [Context.assistant("answer")]))

    assert {:ok, completed} = Continuation.complete(continuation, outcome, 2)
    assert {:error, :duplicate_outcome} = Continuation.complete(completed, outcome, 2)

    assert {:ok, request2, active} =
             Continuation.begin_request(completed, "request-2", 3, "newer")

    assert {:error, :stale_outcome} = Continuation.complete(active, outcome, 4)

    outcome2 =
      Outcome.new(
        request2,
        Enum.concat(request2.messages, [Context.assistant("new answer")])
      )

    assert {:ok, newest} = Continuation.complete(active, outcome2, 4)
    assert newest.messages == outcome2.messages
  end

  test "outcomes cannot rewrite their immutable request prefix" do
    assert {:ok, request, continuation} =
             Continuation.begin_request(Continuation.new(), "request-prefix", 5, "original")

    outcome =
      Outcome.new(request, [
        Context.user("rewritten"),
        Context.assistant("answer")
      ])

    assert {:error, :invalid_checkpoint_progression} =
             Continuation.complete(continuation, outcome, 6)
  end

  test "interrupted requests remain in the next continuation request" do
    assert {:ok, request, continuation} =
             Continuation.begin_request(Continuation.new(), "request-interrupted", 7, "original")

    interrupted = Continuation.interrupt_request(continuation)
    assert interrupted.active_request == nil
    assert interrupted.messages == request.messages
    assert [%{transcript_id: 7}] = interrupted.boundaries

    assert {:ok, resumed, _continuation} =
             Continuation.begin_request(interrupted, "request-resumed", 8, "continue")

    assert resumed.messages == Enum.concat(request.messages, [Context.user("continue")])
  end

  test "structured provider content is preserved in a completed continuation" do
    continuation = Continuation.new()

    assert {:ok, request, active} =
             Continuation.begin_request(continuation, "request-structured", 1, "hello")

    structured = %{type: :object, object: %{"answer" => "ok"}}
    response = %Message{role: :assistant, content: [structured]}
    outcome = Outcome.new(request, Enum.concat(request.messages, [response]))

    assert {:ok, completed} = Continuation.complete(active, outcome, 2)
    assert completed.messages == outcome.messages
    assert {:ok, restored} = completed |> ContinuationCodec.encode() |> ContinuationCodec.decode()
    assert restored.messages == completed.messages
  end

  test "branch switching restores the saved model boundaries before a later branch" do
    messages = [
      Context.system("system"),
      Context.user("first"),
      Context.assistant("first answer"),
      Context.user("second"),
      Context.assistant("second answer")
    ]

    boundaries = [
      %{transcript_id: 3, message_count: 3, revision: 1},
      %{transcript_id: 5, message_count: 5, revision: 2}
    ]

    assert {:ok, continuation} =
             Continuation.restore(messages, 2, 2, boundaries, %{}, :lossless)

    assert {:error, :branch_not_resumable} =
             Continuation.branch_at(continuation, "between-boundaries", 4)

    assert {:ok, early_branch} = Continuation.branch_at(continuation, "early", 3)
    assert early_branch.messages == Enum.take(messages, 3)

    assert {:ok, restored_branch} = Continuation.switch_branch(early_branch, "early")
    assert restored_branch.messages == messages
    assert restored_branch.boundaries == boundaries

    assert {:ok, later_branch} = Continuation.branch_at(restored_branch, "later", 5)
    assert later_branch.messages == messages
  end

  test "v2 codec rejects malformed ReqLLM message fields" do
    malformed_messages = [
      %Message{role: :ok, content: []},
      %Message{role: :user, content: [], name: 7}
    ]

    Enum.each(malformed_messages, fn message ->
      continuation = %{Continuation.new() | messages: [message]}
      encoded = ContinuationCodec.encode(continuation)

      assert {:error, :invalid_message} = ContinuationCodec.decode(encoded)
    end)
  end

  test "v2 codec rejects a tool checkpoint without its active request" do
    checkpoint = %{
      version: 1,
      checkpoint_id: "checkpoint-orphan",
      request_id: "request-orphan",
      messages: [Context.user("prompt"), Context.assistant("tool call")],
      calls: [
        %{
          tool_call_id: "call-1",
          name: "read_file",
          arguments: %{},
          status: :pending
        }
      ]
    }

    continuation = %{Continuation.new() | tool_checkpoint: checkpoint}

    assert {:error, :invalid_active_request} =
             continuation
             |> ContinuationCodec.encode()
             |> ContinuationCodec.decode()
  end

  test "missing inline attachment data is rejected rather than invented" do
    missing = %Message{
      role: :user,
      content: [%ContentPart{type: :image, data: nil, media_type: "image/png"}]
    }

    assert {:error, :invalid_attachment} =
             Continuation.restore([missing], 1, 1, [], %{}, :lossless)
  end

  test "legacy import is visibly lossy and copies only portable text" do
    display = [
      {:user, "hello", [%{filename: "missing.png"}]},
      {:assistant, "answer"},
      {:thinking, "hidden", true}
    ]

    continuation = Continuation.import_legacy(display)
    assert continuation.provenance == :legacy_reconstructed
    assert continuation.messages == [Context.user("hello"), Context.assistant("answer")]
  end

  test "a provider cannot add a system prefix after request admission" do
    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "request-system-prefix", 3, [
        Context.user("inspect")
      ])

    assistant = %Message{
      role: :assistant,
      tool_calls: [ToolCall.new("call-system-prefix", "read_file", ~s({"path":"a"}))]
    }

    messages =
      Enum.concat([Context.system("native system prompt") | request.messages], [assistant])

    assert {:error, :invalid_checkpoint_progression} =
             Continuation.checkpoint_tool_group(
               continuation,
               request.request_id,
               messages,
               [
                 %{
                   tool_call_id: "call-system-prefix",
                   name: "read_file",
                   arguments: %{"path" => "a"}
                 }
               ]
             )
  end

  test "checkpoint recovery preserves the exact assistant group and never re-admits an ambiguous call" do
    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "request-checkpoint", 7, [
        ContentPart.text("inspect"),
        ContentPart.image(<<0, 255, 10>>, "image/png")
      ])

    reasoning = %ReasoningDetails{
      text: "provider reasoning",
      signature: <<9, 0, 9>>,
      encrypted?: true,
      provider: :anthropic,
      format: "anthropic-v1",
      index: 1,
      provider_data: %{"opaque" => <<1, 2, 255>>}
    }

    assistant = %Message{
      role: :assistant,
      content: [
        ContentPart.provider_block(:anthropic, %{
          "type" => "server_tool_use",
          "signature" => <<4, 5, 0>>
        })
      ],
      metadata: %{response_id: "response-checkpoint", phase: :analysis},
      tool_calls: [
        ToolCall.new("call-1", "write_file", ~s({"path":"a","content":"b"})),
        ToolCall.new("call-2", "read_file", ~s({"path":"a"}))
      ],
      reasoning_details: [reasoning]
    }

    calls = [
      %{
        tool_call_id: "call-1",
        name: "write_file",
        arguments: %{"path" => "a", "content" => "b"}
      },
      %{tool_call_id: "call-2", name: "read_file", arguments: %{"path" => "a"}}
    ]

    assert {:ok, checkpoint_id, checkpointed} =
             Continuation.checkpoint_tool_group(
               continuation,
               request.request_id,
               Enum.concat(request.messages, [assistant]),
               calls
             )

    assert {:ok, admitted} =
             Continuation.admit_tool_effect(
               checkpointed,
               request.request_id,
               checkpoint_id,
               "call-1",
               "write_file",
               %{"path" => "a", "content" => "b"}
             )

    assert {:error, :duplicate_admission} =
             Continuation.admit_tool_effect(
               admitted,
               request.request_id,
               checkpoint_id,
               "call-1",
               "write_file",
               %{"path" => "a", "content" => "b"}
             )

    read_result =
      Context.tool_result_message("read_file", "call-2", "b", %{
        is_error: false,
        tool_outcome: :complete
      })

    wrong_result =
      Context.tool_result_message("write_file", "wrong-id", "b", %{
        is_error: false,
        tool_outcome: :complete
      })

    assert {:error, :tool_result_identity_mismatch} =
             Continuation.complete_tool_effect(
               admitted,
               request.request_id,
               checkpoint_id,
               "call-2",
               wrong_result
             )

    assert {:ok, partially_completed} =
             Continuation.complete_tool_effect(
               admitted,
               request.request_id,
               checkpoint_id,
               "call-2",
               read_result
             )

    assert {:ok, restored} =
             partially_completed |> ContinuationCodec.encode() |> ContinuationCodec.decode()

    assert restored.tool_checkpoint.messages ==
             Enum.concat(request.messages, [assistant])

    {:ok, output_range} = Range.new(:full, :bytes, 0, 8, 8)
    {:ok, retained_output} = Output.new("captured", :complete, output_range)

    {reconciled, statuses} =
      Continuation.reconcile_interrupted(restored, 11, %{"call-1" => retained_output})

    indeterminate_result =
      Context.tool_result_message(
        "write_file",
        "call-1",
        "Tool effect outcome is indeterminate after interruption. The call was not rerun.",
        %{
          is_error: true,
          tool_outcome: :error,
          minga_effect_status: :indeterminate,
          output: retained_output
        }
      )

    assert statuses == [
             %{
               tool_call_id: "call-1",
               name: "write_file",
               status: :indeterminate,
               result_message: indeterminate_result,
               output: retained_output
             },
             %{
               tool_call_id: "call-2",
               name: "read_file",
               status: :completed,
               result_message: read_result
             }
           ]

    assert Enum.at(reconciled.messages, -3) === assistant

    assert reconciled.messages ==
             Enum.concat(restored.tool_checkpoint.messages, [indeterminate_result, read_result])

    assert reconciled.tool_checkpoint == nil

    assert {:ok, recovered_branch} =
             Continuation.branch_at(reconciled, "recovered", 11)

    assert recovered_branch.messages == reconciled.messages

    assert {:ok, next_request, _continuation} =
             Continuation.begin_request(reconciled, "request-next", 8, "continue safely")

    assert Enum.at(next_request.messages, -4) === assistant
    assert Enum.at(next_request.messages, -3).metadata.minga_effect_status == :indeterminate
  end

  test "tool ids cannot be reused across request groups, including after codec restore, but reset for a new request" do
    assert {:ok, request, active} =
             Continuation.begin_request(Continuation.new(), "request-groups", 7, "write files")

    refute Continuation.tool_call_completed?(Continuation.new(), "call-a")

    calls = [
      %{
        tool_call_id: "call-a",
        name: "write_file",
        arguments: %{"path" => "a", "content" => "first"}
      },
      %{
        tool_call_id: "call-b",
        name: "write_file",
        arguments: %{"path" => "b", "content" => "second"}
      }
    ]

    {completed, messages} =
      Enum.reduce(calls, {active, request.messages}, fn call, {continuation, messages} ->
        assistant = %Message{
          role: :assistant,
          tool_calls: [ToolCall.new(call.tool_call_id, call.name, JSON.encode!(call.arguments))]
        }

        group_messages = Enum.concat(messages, [assistant])

        assert {:ok, checkpoint_id, checkpointed} =
                 Continuation.checkpoint_tool_group(
                   continuation,
                   request.request_id,
                   group_messages,
                   [call]
                 )

        refute Continuation.tool_call_completed?(checkpointed, call.tool_call_id)

        if call.tool_call_id == "call-b" do
          assert Continuation.tool_call_completed?(checkpointed, "call-a")
        end

        assert {:ok, admitted} =
                 Continuation.admit_tool_effect(
                   checkpointed,
                   request.request_id,
                   checkpoint_id,
                   call.tool_call_id,
                   call.name,
                   call.arguments
                 )

        refute Continuation.tool_call_completed?(admitted, call.tool_call_id)

        result =
          Context.tool_result_message(call.name, call.tool_call_id, "written", %{
            is_error: false,
            tool_outcome: :complete
          })

        assert {:ok, completed} =
                 Continuation.complete_tool_effect(
                   admitted,
                   request.request_id,
                   checkpoint_id,
                   call.tool_call_id,
                   result
                 )

        assert completed.active_request == request
        assert Continuation.tool_call_completed?(completed, call.tool_call_id)
        {completed, Enum.concat(group_messages, [result])}
      end)

    assert {:ok, restored} = completed |> ContinuationCodec.encode() |> ContinuationCodec.decode()
    assert restored.active_request == request
    assert restored.tool_checkpoint == completed.tool_checkpoint

    reused_call = %{
      tool_call_id: "call-a",
      name: "write_file",
      arguments: %{"path" => "different", "content" => "not previously approved"}
    }

    reused_assistant = %Message{
      role: :assistant,
      tool_calls: [
        ToolCall.new(
          reused_call.tool_call_id,
          reused_call.name,
          JSON.encode!(reused_call.arguments)
        )
      ]
    }

    for continuation <- [completed, restored] do
      assert Continuation.tool_call_completed?(continuation, "call-a")
      assert Continuation.tool_call_completed?(continuation, "call-b")

      assert {:error, :reused_tool_call_id} =
               Continuation.checkpoint_tool_group(
                 continuation,
                 request.request_id,
                 Enum.concat(messages, [reused_assistant]),
                 [reused_call]
               )
    end

    outcome = Outcome.new(request, Enum.concat(messages, [Context.assistant("done")]))
    assert {:ok, finished} = Continuation.complete(restored, outcome, 9)
    refute Continuation.tool_call_completed?(finished, "call-a")

    assert {:ok, next_request, next_active} =
             Continuation.begin_request(finished, "request-groups-next", 10, "write another file")

    refute next_request.request_id == request.request_id
    refute Continuation.tool_call_completed?(next_active, "call-a")

    assert {:ok, next_checkpoint_id, next_checkpointed} =
             Continuation.checkpoint_tool_group(
               next_active,
               next_request.request_id,
               Enum.concat(next_request.messages, [reused_assistant]),
               [reused_call]
             )

    refute Continuation.tool_call_completed?(next_checkpointed, "call-a")

    assert {:ok, next_admitted} =
             Continuation.admit_tool_effect(
               next_checkpointed,
               next_request.request_id,
               next_checkpoint_id,
               reused_call.tool_call_id,
               reused_call.name,
               reused_call.arguments
             )

    assert {:ok, next_completed} =
             Continuation.complete_tool_effect(
               next_admitted,
               next_request.request_id,
               next_checkpoint_id,
               reused_call.tool_call_id,
               Context.tool_result_message("write_file", "call-a", "written", %{
                 is_error: false,
                 tool_outcome: :complete
               })
             )

    assert next_completed.active_request == next_request
    assert Continuation.tool_call_completed?(next_completed, "call-a")
  end
end
