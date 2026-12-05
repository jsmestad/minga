defmodule Minga.Test.Storyboard.Scenarios.Minga do
  @moduledoc "Registry entries for the `minga` journey: tasks, review, conversation, approvals and the act menu."

  import ExUnit.Assertions
  import Minga.Test.Storyboard.Assertions

  alias Minga.Buffer.EditSource
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Scenarios.Edit
  alias Minga.Test.Storyboard.Session

  @peek_conversation [
    open?: true,
    peek?: true,
    turn: :working,
    prompt: "Review the marketing site for unfair claims and unnecessary jargon."
  ]

  @selected_child "Fact-Check Auditor"

  # The conversation the factory seeds: your message, Minga's answer, and three
  # finished tool steps, before the turn that is working. A stopped conversation
  # was stopped while a find ran: Stop leaves that step stopped, the way
  # `MingaAgent.Session.stop_turn/2` does mid-tool.
  # A notice longer than any transcript width: its last words say what to do, so
  # every frontend shows it whole, wrapped, never clipped.
  @long_notice "Saved the retry notes to lib/native/usage_limit/notes.md; open that file to review the plan, window and reset time."
  @queue_rows [
    "Then run the session tests and fix what fails.",
    "Update docs/CONFIGURATION.md with the new limit message."
  ]

  # Minga's three pending changes sit on consecutive lines of the map `parse_rg_json_line/1` builds.
  @review_file Session.default_file()
  @review_prompt "Reject all 3 changes in 1 file from task plan-limit? Your edits stay."
  @review_task [id: "plan-limit", title: "Clarify the plan limit message"]
  @keep_prompt "Keep all 3 changes in 2 files? Kept changes stay marked until your next commit."

  @spec conversation(:working | :stopped, (String.t() -> list()) | nil) :: keyword()
  defp conversation(turn, edits \\ nil) do
    [
      messages: conversation_messages(turn),
      notices: [{@long_notice, :info}],
      prompt: "Also show the reset time in the modeline.",
      turn: turn,
      queue: ["Then run the session tests and fix what fails."],
      review_edits: edits
    ]
  end

  @spec conversation_messages(:working | :stopped) :: [MingaAgent.Message.t()]
  defp conversation_messages(:working), do: finished_steps()

  defp conversation_messages(:stopped),
    do:
      finished_steps() ++
        [{:tool_call, tool_call("t4", "find", %{"pattern" => "lib/other.ex"}, :cancelled)}]

  @spec finished_steps() :: [MingaAgent.Message.t()]
  defp finished_steps do
    [
      {:user, "Show the plan limit and when it resets instead of \"rate limited\"."},
      {:assistant,
       "A 429 with usage_limit_reached is its own case. I'll carry the plan, window and reset time on the error."},
      {:tool_call, tool_call("t1", "read_file", %{"path" => "lib/native.ex"}, :complete)},
      {:tool_call, tool_call("t2", "edit_file", %{"path" => "lib/retry.ex"}, :complete)},
      {:tool_call,
       tool_call("t3", "shell", %{"command" => "mix test test/retry_test.exs"}, :error)}
    ]
  end

  @spec tool_call(String.t(), String.t(), map(), MingaAgent.ToolCall.status()) ::
          MingaAgent.ToolCall.t()
  defp tool_call(id, name, args, status) do
    %MingaAgent.ToolCall{
      id: id,
      name: name,
      args: args,
      status: status,
      is_error: status != :complete,
      result: tool_result(status)
    }
  end

  @spec tool_result(MingaAgent.ToolCall.status()) :: String.t()
  defp tool_result(:complete), do: "ok"
  defp tool_result(:error), do: "1 failure"
  defp tool_result(:cancelled), do: "stopped"

  @spec conversation?(Model.t(), :working | :stopped) :: boolean()
  # Routing into an idle or not-yet-connected composer also reaches this scene.
  # Direct captures of the seeded conversation wait for its turn in Registry.drive/2.
  defp conversation?(%Model{conversation: %{status: status}} = model, turn) do
    Model.open?(model, :agent_chat) and not match?(%{surface: :queue}, model.focus) and
      not Model.open?(model, :subagent_peek) and
      status == :stopped == (turn == :stopped)
  end

  defp conversation?(%Model{}, _turn), do: false

  @spec queue_scene([String.t()], [Check.t()]) :: keyword()
  defp queue_scene(rows, checks) do
    turn = if rows == [], do: :idle, else: :working

    conversation =
      Keyword.merge(conversation(:working),
        turn: turn,
        queue: rows,
        open?: true,
        draft: "Include a note about retries."
      )

    [
      start: [conversation: conversation],
      reach: "esc esc SPC a q q",
      click_reach: [{:gui_action, {:execute_command, "agent_queued_inputs"}}],
      recognize: &queue_ready?(&1, rows),
      checks: [
        Check.new("the queue owns focus and names itself in the modeline", &queue_focus/1)
        | checks
      ]
    ]
  end

  @spec queue_ready?(Model.t(), [String.t()]) :: boolean()
  defp queue_ready?(%Model{ui: %{agent_queue: %{focused?: true, empty: empty}}}, []),
    do: not is_nil(empty)

  defp queue_ready?(%Model{ui: %{agent_queue: %{focused?: true, pending: pending}}}, [_ | _]),
    do: pending != []

  defp queue_ready?(%Model{}, _rows), do: false

  @spec queue_focus(Model.t()) :: Model.t()
  defp queue_focus(%Model{} = model) do
    assert Model.open?(model, :agent_queue) and Model.open?(model, :agent_chat)

    assert [%{id: :mode}, %{id: :filename, text: "*minga-queue*", drop: 0} | _] =
             Model.modeline_segments(model)

    assert model.ui.status_bar.data.file.name == "*minga-queue*"
    refute model.ui.agent_chat.input_focused
    model |> assert_focus(:queue) |> assert_mode(:normal)
  end

  @spec queued_rows(Model.t()) :: Model.t()
  defp queued_rows(%Model{ui: %{agent_queue: queue}} = model) do
    assert queue.summary == "2 queued"
    assert Enum.map(queue.pending, & &1.preview) == @queue_rows
    assert [%{id: first}, %{id: second}] = queue.pending
    assert first != second and queue.selected_id == first
    assert {"dd", "remove", :remove} in queue.hints
    assert {"↩", "edit", :edit} in queue.hints
    model
  end

  @spec conversation_checks(:working | :stopped, [{String.t(), String.t()}]) :: [Check.t()]
  defp conversation_checks(turn, hints) do
    [
      Check.new("the composer has the keyboard, in Insert", fn model ->
        model |> assert_focus(:agent) |> assert_mode(:insert)
      end),
      Check.new("the focused conversation does not show a missing-file placeholder", fn model ->
        refute Enum.any?(Model.modeline_segments(model), &(&1.text == "[no file]"))
        model
      end),
      Check.new("messages carry their speaker: You, then Minga", fn model ->
        blocks = model.conversation.blocks
        assert Enum.take(Enum.filter(blocks, &(&1 in [:you, :minga])), 2) == [:you, :minga]
        model
      end),
      Check.new("each tool step is one sentence in a shared state", fn model ->
        steps = for {:step, state, text} <- model.conversation.blocks, do: {state, text}
        assert steps == expected_steps(turn)
        model
      end),
      Check.new("a long notice reaches the transcript whole", fn model ->
        assert {:notice, :info, @long_notice} in model.conversation.blocks
        model
      end),
      Check.new("the composer's hints name the keys that work here", fn model ->
        assert model.conversation.hints == hints
        model
      end),
      Check.new(
        "the modeline says Minga is #{turn}",
        &assert_state(&1, :modeline, if(turn == :stopped, do: :stopped, else: :working))
      )
    ] ++ stop_checks(turn)
  end

  @spec expected_steps(:working | :stopped) :: [{atom(), String.t()}]
  defp expected_steps(turn) do
    finished = [
      {:done, "Read lib/native.ex"},
      {:done, "Edited lib/retry.ex"},
      {:failed, "Could not run `mix test test/retry_test.exs`"}
    ]

    if turn == :stopped,
      do: finished ++ [{:stopped, "Stopped while finding lib/other.ex"}],
      else: finished
  end

  # A deliberate stop reads as a stop: the step it interrupted is stopped, the
  # only notice is "Stopped", and no reconciliation wording or failure appears.
  @spec stop_checks(:working | :stopped) :: [Check.t()]
  defp stop_checks(:working), do: []

  defp stop_checks(:stopped) do
    [
      Check.new("Stop leaves one plain notice and nothing red", fn model ->
        notices = for {:notice, level, text} <- model.conversation.blocks, do: {level, text}
        assert {:info, "Stopped"} in notices
        refute Enum.any?(notices, fn {level, _text} -> level == :error end)

        refute Enum.any?(notices, fn {_level, text} ->
                 text =~ ~r/reconcil|indeterminate|admitted|unadmitted/i
               end)

        model
      end)
    ]
  end

  # Oldest first: a done task, a failed test run, a rate-limited task and a stopped task.
  @settled_tasks [
    {"Update the agent docs for the Spine", :done},
    {"Run the session test suite", :failed},
    {"Refactor the picker sources", :waiting},
    {"Rename the queue buffer", :stopped}
  ]

  # The settled tasks, one fanned out into subagents, and one asking to create a file.
  @asking_tasks @settled_tasks ++
                  [
                    {"Show the plan limit instead of \"rate limited\"",
                     {:working,
                      subagents: ["Fact-check the reset times", "Read the usage-limit fixtures"]}},
                    {"Add tests for the usage-limit classifier", :needs_you}
                  ]

  @doc "Every `minga` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.built("minga.whichkey",
        reach: "SPC a (pause)",
        # Mode pill, then the Minga row.
        click_reach: [
          {:gui_action, {:execute_command, "which_key_open"}},
          {:gui_action, {:which_key_press, "SPC", ?a, 0}}
        ],
        # Minga waits on you in the session, so the modeline carries Minga's state and the Tasks row its live
        # needs-you count while which-key is open.
        start: Keyword.merge(review_start(), minga: :needs_you, save_review_edits?: true),
        recognize: &Edit.which_key?(&1, "SPC a"),
        explore: :which_key,
        checks: [
          Check.new("which-key is open on SPC a", &assert_which_key(&1, "SPC a")),
          Check.new(
            "the editor keeps the keyboard while which-key is open",
            &assert_focus(&1, :editor)
          ),
          Check.new("tasks is shown", &assert_keys_shown(&1, ["a"])),
          Check.pending(
            "conversation, review, inspect and watch fit on one panel",
            4028,
            &assert_keys_shown(&1, ["v", "r", "i", "w"])
          ),
          Check.new("Queue ›, Context › and Session › are groups", fn model ->
            model
            |> assert_group("q", "Queue")
            |> assert_group("x", "Context")
            |> assert_group("S", "Session")
          end),
          Check.new(
            "Tasks shows a live needs-you count",
            &assert_count(&1, "a", "1 needs you", :needs_you)
          ),
          Check.new(
            "entries read in the designed sections",
            &assert_sections(&1, ["Tasks", "Conversation", "Changes", "More"])
          ),
          Check.new(
            "the modeline says Minga needs you, in the needs-you role",
            &assert_state(&1, :modeline, :needs_you)
          )
        ]
      ),
      Entry.built("minga.tasks.child_selected",
        start: [conversation: @peek_conversation],
        reach: "esc esc SPC a a j j",
        click_reach: [
          {:gui_action, {:execute_command, "agent_tasks"}},
          {:tasks_row, @selected_child, "select"}
        ],
        recognize: &child_selected?/1,
        checks: [
          Check.new("the second foreground child offers its own Inspect action", fn model ->
            drawer = model.ui.tasks_drawer
            assert drawer.focused?

            assert %{depth: 1, title: @selected_child, actions: [{"i", "Inspect"}]} =
                     Minga.RenderModel.UI.TasksDrawer.selected(drawer)

            assert Enum.any?(drawer.rows, &(&1.title == "Editorial and Jargon Roaster"))
            model
          end)
        ]
      ),
      Entry.built("minga.tasks.needs_you",
        start: [tasks: @asking_tasks],
        reach: "1 SPC a a",
        recognize: &(tasks_selected?(&1, :needs_you) and not tasks_waiting_for_save?(&1)),
        checks: [
          Check.new(
            "the drawer has the keyboard and lists needs-you first",
            &assert_tasks_drawer/1
          ),
          Check.new(
            "the needs-you row shows its request and y a t n",
            &assert_tasks_selected(&1, :needs_you)
          ),
          Check.new("subagents sit beneath their task as a tree", &assert_tasks_tree/1),
          Check.new("the header counts each state", &assert_tasks_counts/1),
          Check.new("the modeline says Needs you", &assert_state(&1, :modeline, :needs_you))
        ]
      ),
      Entry.built("minga.tasks.waiting_for_save",
        start: [tasks: [{"Record refunds in the ledger", :waiting_for_save}]],
        reach: "1 SPC a a",
        recognize: &tasks_waiting_for_save?/1,
        checks: [
          Check.new("the drawer has the keyboard", &assert_tasks_drawer/1),
          Check.new("the task needs you and says which file to save", fn model ->
            selected = Minga.RenderModel.UI.TasksDrawer.selected(model.ui.tasks_drawer)

            assert %{state: :needs_you, words: words, actions: actions} = selected
            assert words =~ "Waiting for you to save lib/ledger.ex"
            assert actions == [{"↩", "Open conversation"}, {"x", "Stop"}]
            model
          end),
          Check.new("the modeline says Needs you", &assert_state(&1, :modeline, :needs_you))
        ]
      ),
      Entry.built("minga.tasks.list",
        start: [tasks: @settled_tasks],
        reach: "1 SPC a a",
        recognize: &tasks_list?/1,
        checks: [
          Check.new(
            "the drawer has the keyboard and every row its state",
            &assert_tasks_drawer/1
          ),
          Check.new("the header counts each state", &assert_tasks_counts/1)
        ]
      ),
      Entry.built("minga.tasks.working",
        start: [tasks: [{"Add tests for the usage-limit classifier", :needs_you}]],
        reach: "1 SPC a a y",
        recognize: &tasks_selected?(&1, :working),
        checks: [
          Check.new("the drawer keeps the keyboard", &assert_tasks_drawer/1),
          Check.new("the answered task is working again", &assert_tasks_selected(&1, :working))
        ]
      ),
      Entry.built("minga.tasks.empty",
        # An opened conversation that was never prompted is not a task, so the drawer is still empty.
        start: [tasks: [{"An opened conversation", :opened}]],
        reach: "1 SPC a a",
        recognize: &tasks_empty?/1,
        checks: [
          Check.new("the drawer has the keyboard", &assert_tasks_drawer/1),
          Check.new(
            "it says no one's at the table yet and offers New task first",
            &assert_empty_state(&1,
              title: "No one's at the table yet.",
              actions: [{"c", "New task"}, {"SPC a S h", "Resume an earlier session"}]
            )
          )
        ]
      ),
      Entry.built("minga.task.new",
        start: [tasks: @settled_tasks, agent_provider_module: Minga.Test.SessionSlowMockProvider],
        reach: "1 SPC a a c f i x",
        recognize: &new_task_prompt?/1,
        checks: [
          Check.new("the prompt says New task ›", &assert(&1.minibuffer_prompt =~ "New task ›")),
          Check.new("the task stays selected without the drawer's keyboard hints", fn model ->
            assert %{visible?: true, focused?: false, hints: []} = drawer = model.ui.tasks_drawer

            assert %{title: "Refactor the picker sources"} =
                     Minga.RenderModel.UI.TasksDrawer.selected(drawer)

            model
          end)
        ]
      ),
      Entry.built("minga.approval.diff",
        start: [tasks: [{"Add tests for the usage-limit classifier", :needs_you}]],
        reach: "1 SPC a a =",
        recognize: &tasks_view?(&1, :diff),
        checks: [
          Check.new("the diff names the request and shows its lines", fn model ->
            drawer = model.ui.tasks_drawer
            assert drawer.view_title =~ "Create test/minga_agent/usage_limit_test.exs"
            assert drawer.view_lines != []
            model
          end),
          Check.new("the answers stay on the keys", &assert_keys_hinted(&1, ["y", "a", "t", "n"]))
        ]
      ),
      Entry.built("minga.task.output",
        start: [tasks: @settled_tasks],
        reach: "1 SPC a a j j o",
        recognize: &tasks_view?(&1, :output),
        checks: [
          Check.new("the output shows the run and its failure", fn model ->
            assert "Test run crashed" in model.ui.tasks_drawer.view_lines
            model
          end),
          Check.new("retry is on r", &assert_keys_hinted(&1, ["r"]))
        ]
      ),
      Entry.pending(
        "minga.notification",
        4045,
        "the background notification when Minga needs you"
      ),
      Entry.built("minga.review.buffer",
        start:
          [
            review_created:
              {"lib/ledger/workspace/usage_limit.ex", "# Plan limit\n",
               EditSource.minga(@review_task[:id], "create")},
            review_keep: [
              {@review_file, @review_task[:id], 259},
              {"lib/ledger/workspace/root.ex", @review_task[:id], 0}
            ]
          ] ++
            review_start(),
        reach: "SPC a r",
        recognize: fn model ->
          model.minibuffer_prompt == nil and is_binary(model.review_text) and
            match?(%{selected_line: line} when is_integer(line), model.ui.task_review) and
            not inline_review_diff?(model)
        end,
        checks: [
          Check.new(
            "the review presents its task title, position, and pending changes",
            &check_task_review/1
          )
        ]
      ),
      Entry.built("minga.review.keep_all.confirm",
        start: review_start(true),
        reach: "Y",
        recognize: &keep_all_prompt?/1,
        checks: [
          Check.new("Keep all can be confirmed or canceled", fn model ->
            assert model.minibuffer_prompt == @keep_prompt
            assert Enum.map(model.ui.minibuffer.candidates, & &1.id) == ["Yes", "No"]
            model
          end)
        ]
      ),
      Entry.built("minga.review.all_decided",
        start: [
          conversation: [
            prompt: @review_task[:title],
            turn: :completed,
            review_edits: &review_edits/1
          ]
        ],
        reach: "SPC a r n Y y",
        recognize: &review_text_has?(&1, "Nothing left to decide."),
        checks: [
          Check.new("the completed task shows both decisions and says Passt. once", fn model ->
            assert review_text_has?(model, @review_task[:title])

            assert length(:binary.matches(model.review_text, "Passt.")) == 1

            assert review_text_has?(model, "Kept 2 · Rejected 1")
            assert review_text_has?(model, "1 file · +3 −3")
            assert review_text_has?(model, Path.basename(@review_file))
            assert review_text_has?(model, "2 kept/1 rejected")

            model
          end)
        ]
      ),
      Entry.built("minga.review.empty",
        start: [review_task: @review_task],
        reach: "SPC a r",
        recognize: fn model ->
          match?(%{surface: :editor}, model.focus) and
            review_text_has?(model, "Nothing to review.")
        end
      ),
      Entry.built("minga.review.diff_inline",
        start: review_start(true),
        reach: "] h y =",
        recognize: &inline_review_diff?/1,
        checks: [
          Check.new("the inline diff includes original and changed text", fn model ->
            assert review_text_has?(model, "\n   - ")
            assert review_text_has?(model, "\n   + ")
            assert review_text_has?(model, "Unreviewed · 2 changes / 2 files")
            assert review_text_has?(model, "Kept · 1 change")
            model
          end)
        ]
      ),
      Entry.built("minga.review.in_file",
        start: [
          minga: {:thinking, :in_file},
          review_edits: review_edits(),
          save_review_edits?: true
        ],
        reach: "g g ] h",
        recognize: &in_file_review?/1,
        checks: [
          Check.new("the editor owns the keyboard inside Minga's first change", fn model ->
            assert Enum.any?(Model.modeline_segments(model), fn segment ->
                     segment.id == :change and segment.text == "change 1/1"
                   end)

            model |> assert_focus(:editor) |> assert_mode(:normal)
          end)
        ]
      ),
      Entry.built("minga.reject_all.confirm",
        start: [review_edits: review_edits(), save_review_edits?: true],
        reach: "SPC a u",
        click_reach: [
          {:gui_action, {:execute_command, "which_key_open"}},
          {:gui_action, {:which_key_press, "SPC", ?a, 0}},
          {:gui_action, {:which_key_press, "SPC a", ?u, 0}}
        ],
        recognize: &reject_task_prompt?/1,
        checks: [
          Check.new("the named task and count leave your edits untouched", fn model ->
            assert model.minibuffer_prompt == @review_prompt
            model
          end),
          Check.new("both confirmation choices are present", fn model ->
            choices = Enum.map(model.ui.minibuffer.candidates, &{&1.id, &1.annotation})
            assert choices == [{"Yes", "y"}, {"No", "n / Esc"}]
            model
          end)
        ]
      ),
      Entry.built("minga.conversation.folder_recovery",
        start: [
          conversation: [
            messages: [
              {:user, "List the files here"},
              {:tool_call,
               MingaAgent.ToolCall.new("folder-blocked", "list_directory", %{"path" => "."})
               |> MingaAgent.ToolCall.refuse_without_folder(
                 "This conversation has no working folder."
               )}
            ]
          ]
        ],
        reach: "SPC a v esc",
        recognize: fn
          %Model{focus: %{surface: :agent}, conversation: %{blocks: blocks}} ->
            {:folder_recovery, "File listing stopped. This conversation has no working folder.",
             "New conversation in folder…", "SPC a S f"} in blocks

          %Model{} ->
            false
        end,
        checks: [
          Check.new("a collapsed tool lists the cause and next action together", fn model ->
            assert {:folder_recovery,
                    "File listing stopped. This conversation has no working folder.",
                    "New conversation in folder…", "SPC a S f"} in model.conversation.blocks

            assert_mode(model, :normal)
          end)
        ]
      ),
      Entry.built("minga.conversation.source_link",
        start: [
          conversation: [
            verified_source?: true,
            prompt: "Do not retry when the plan limit is reached.",
            turn: :completed
          ]
        ],
        reach: "SPC a v esc esc",
        recognize: fn
          %Model{
            focus: %{surface: :agent},
            mode: :normal,
            conversation: %{blocks: blocks},
            ui: %{agent_chat: %{input_focused: false}}
          } = model ->
            conversation?(model, :working) and {:source_link, "Edited", "retry.ex"} in blocks

          %Model{} ->
            false
        end,
        checks: [
          Check.new(
            "the verified edit offers its filename once, and the read does not",
            fn model ->
              assert [{:source_link, "Edited", "retry.ex"}] =
                       Enum.filter(model.conversation.blocks, &match?({:source_link, _, _}, &1))

              assert {:notice, :info, "Modified lib/retry.ex"} in model.conversation.blocks

              assert_mode(model, :normal)
            end
          )
        ]
      ),
      Entry.built("minga.conversation",
        start: [conversation: conversation(:working, &review_edits/1)],
        reach: "SPC a v",
        recognize: &conversation?(&1, :working),
        checks:
          conversation_checks(:working, [
            {"⌃C", "stop"},
            {"esc ↩", "send"},
            {"⌥↩", "queue"},
            {"esc", "normal"}
          ])
      ),
      Entry.built("minga.conversation.stopped",
        start: [conversation: conversation(:stopped, &review_edits/1)],
        reach: "SPC a v",
        recognize: &conversation?(&1, :stopped),
        checks:
          conversation_checks(:stopped, [
            {"esc ↩", "continue"},
            {"⌥↩", "queue"},
            {"esc", "normal"}
          ])
      ),
      Entry.built(
        "minga.queue",
        queue_scene(@queue_rows, [
          Check.new("two messages wait in order and the first is selected", &queued_rows/1)
        ])
      ),
      Entry.built(
        "minga.queue.empty",
        queue_scene([], [
          Check.new(
            "the empty queue explains where messages wait and offers the composer",
            &assert_empty_state(&1,
              title: "Nothing queued.",
              actions: [{"↩", "Back to the composer"}]
            )
          )
        ])
      ),
      Entry.built("minga.subagent.peek",
        start: [conversation: @peek_conversation],
        reach: "esc esc SPC a i",
        click_reach: [{:subagent_started, "Started Editorial and Jargon Roaster"}],
        recognize: &Model.open?(&1, :subagent_peek),
        checks: [
          Check.new("the report stays beside its parent with the brief folded", fn model ->
            peek = model.ui.subagent_peek
            assert peek.pane.focused?
            assert model.focus.window_id == peek.pane.window_id
            assert peek.pane.index == 1
            assert length(peek.pane.siblings) == 4
            assert peek.pane.title == "Editorial and Jargon Roaster"
            assert peek.pane.state == :done
            assert peek.pane.result =~ "unsupported comparisons"
            refute peek.pane.brief_open?
            assert Model.open?(model, :agent_chat)
            assert Enum.any?(peek.steps, &match?({_, _, _, "1 of 4 reports in"}, &1))
            model
          end)
        ]
      ),
      Entry.built("minga.hover.attribution",
        start: review_start(),
        reach: "g g ] h K",
        recognize: &attribution_hover?/1,
        checks: [
          Check.new(
            "hover names the writer, exact task, review state and recorded age",
            fn model ->
              assert %{actions?: true, open_label: "Open conversation", open_key: "↩"} =
                       model.ui.hover_popup

              assert ["Minga · Clarify the plan limit message", status] = hover_text(model)
              assert status =~ "Unreviewed · just now"
              model
            end
          )
        ]
      ),
      Entry.built("minga.act_menu",
        start: act_menu_start(1),
        reach: "g g ] h g .",
        recognize: &match?(%Model{mode: :normal, ui: %{act_menu: %{query: ""}}}, &1),
        checks: [
          Check.new("Keep is safe by default, and preview has its own group", fn model ->
            assert %{
                     lead: [%{id: keep, label: "Keep change"}, %{label: "Reject change"}],
                     selected: keep
                   } =
                     model.ui.act_menu

            assert Enum.any?(
                     model.ui.act_menu.rows,
                     &(&1.label == "Show diff" and &1.section == "This change")
                   )

            model |> assert_focus(:act_menu) |> assert_mode(:normal)
          end)
        ]
      ),
      Entry.built("minga.act_menu.filtered",
        start: act_menu_start(1),
        reach: "g g ] h g . /conversation",
        recognize: &match?(%Model{ui: %{act_menu: %{query: <<_, _::binary>>}}}, &1),
        checks: [
          Check.new("Filtering projects only the matching action and selects it", fn model ->
            assert %{
                     lead: [],
                     rows: [%{id: action, label: "Open conversation"}],
                     selected: action
                   } =
                     model.ui.act_menu

            assert_focus(model, :act_menu)
          end)
        ]
      ),
      Entry.built("minga.act_menu.selection",
        start: act_menu_start(2),
        reach: "g g ] h V j j g .",
        recognize: &match?(%Model{mode: :visual, ui: %{act_menu: %{query: ""}}}, &1),
        checks: [
          Check.new("Two separate edits are offered together without leaving Visual", fn model ->
            assert %{lead: [%{label: "Keep 2 changes"}, %{label: "Reject 2 changes"}]} =
                     model.ui.act_menu

            assert Enum.any?(model.ui.act_menu.rows, &(&1.label == "Rewrite selection"))
            model |> assert_focus(:act_menu) |> assert_mode(:visual)
          end)
        ]
      )
    ]
  end

  @spec child_selected?(Model.t()) :: boolean()
  defp child_selected?(%Model{ui: %{tasks_drawer: %{visible?: true, view: :list} = drawer}}) do
    match?(%{depth: 1, title: @selected_child}, Minga.RenderModel.UI.TasksDrawer.selected(drawer))
  end

  defp child_selected?(%Model{}), do: false

  @spec act_menu_start(1 | 2) :: keyword()
  defp act_menu_start(1),
    do: [review_edits: Enum.take(review_edits(), 1), review_task: @review_task]

  defp act_menu_start(2) do
    [first, _unchanged_line, last] = review_edits()
    [review_edits: [first, last], review_task: @review_task]
  end

  @spec review_start(boolean()) :: keyword()
  defp review_start(open? \\ false) do
    neighbor = "lib/ledger/workspace/root.ex"

    [
      review_edits: Enum.take(review_edits(), 2),
      review_neighbor:
        {neighbor,
         [
           Session.fixture_edit(
             neighbor,
             0,
             "Root",
             "RootKind",
             EditSource.minga(@review_task[:id], "root")
           )
         ]},
      review_task: [open?: open?, completed?: true] ++ @review_task
    ]
  end

  @spec attribution_hover?(Model.t()) :: boolean()
  defp attribution_hover?(model) do
    match?(["Minga · " <> _, "Unreviewed · " <> _], hover_text(model))
  end

  @spec hover_text(Model.t()) :: [String.t()]
  defp hover_text(%Model{ui: %{hover_popup: %{visible?: true, content_lines: lines}}}) do
    Enum.map(lines, fn line -> Enum.map_join(line.segments, & &1.text) end)
  end

  defp hover_text(%Model{}), do: []

  @spec inline_review_diff?(Model.t()) :: boolean()
  defp inline_review_diff?(%Model{
         ui: %{hover_popup: %{visible?: true, focused?: true, content_lines: lines}}
       }) do
    Enum.any?(lines, &match?(%{line_type: {:code_header, "diff"}}, &1))
  end

  defp inline_review_diff?(%Model{review_text: text, ui: %{task_review: %{nodes: nodes}}})
       when is_binary(text),
       do: Enum.any?(nodes, &(&1.kind == :diff))

  defp inline_review_diff?(%Model{}), do: false

  @spec review_text_has?(Model.t(), String.t()) :: boolean()
  defp review_text_has?(%Model{review_text: text}, expected) when is_binary(text),
    do: String.contains?(text, expected)

  defp review_text_has?(%Model{}, _expected), do: false

  @spec check_task_review(Model.t()) :: Model.t()
  defp check_task_review(model) do
    assert review_text_has?(model, "Clarify the plan limit message")
    assert review_text_has?(model, "Unreviewed · 2 changes / 2 files")
    assert review_text_has?(model, "Kept · 2 changes")
    assert review_text_has?(model, Path.basename(@review_file))
    assert review_text_has?(model, "root.ex")
    assert review_text_has?(model, "L261:")
    assert review_text_has?(model, "replaced 1 line with 1")
    assert %{selected_line: line, nodes: nodes} = model.ui.task_review
    assert is_integer(line)
    assert Enum.any?(nodes, &(&1.kind == :change and &1.line == line))
    assert review_text_has?(model, "usage_limit.ex  new · 1")
    assert review_text_has?(model, "Done just now · 3 files · +4 −3")
    assert review_text_has?(model, "2 of 4 changes kept")
    assert review_text_has?(model, "In a file: ]h next change")
    assert review_text_has?(model, ":copen reopens quickfix")
    model |> assert_focus(:editor) |> assert_mode(:normal)
  end

  @spec review_edits(String.t()) :: [
          {Minga.Buffer.Document.position(), non_neg_integer(), binary(), EditSource.t()}
        ]
  defp review_edits(task \\ @review_task[:id]) do
    [
      Session.fixture_edit(
        @review_file,
        259,
        "line: line_num,",
        "line: max(line_num, 1),",
        EditSource.minga(task, "line")
      ),
      Session.fixture_edit(
        @review_file,
        260,
        "col: col,",
        "col: min(col, byte_size(text)),",
        EditSource.minga(task, "col")
      ),
      Session.fixture_edit(
        @review_file,
        261,
        ~S'text: String.trim_trailing(text, "\n")',
        ~S'text: String.trim_trailing(text, "\n") |> String.trim_trailing("\r")',
        EditSource.minga(task, "text")
      )
    ]
  end

  @spec in_file_review?(Model.t()) :: boolean()
  defp in_file_review?(%Model{} = model) do
    Edit.home?(model) and
      Enum.any?(Model.modeline_segments(model), &(&1.id == :change))
  end

  @spec keep_all_prompt?(Model.t()) :: boolean()
  defp keep_all_prompt?(
         %Model{ui: %{minibuffer: %{mode: :review_confirm}}, minibuffer_prompt: prompt} = model
       )
       when is_binary(prompt) do
    Regex.match?(
      ~r/\AKeep all \d+ changes? in \d+ files?\? Kept changes stay marked until your next commit\.\z/,
      prompt
    ) and
      review_text_has?(model, "Unreviewed")
  end

  defp keep_all_prompt?(%Model{}), do: false

  @spec reject_task_prompt?(Model.t()) :: boolean()
  defp reject_task_prompt?(%Model{
         ui: %{minibuffer: %{mode: :review_confirm}},
         minibuffer_prompt: prompt
       })
       when is_binary(prompt) do
    prompt == @review_prompt or
      Regex.match?(~r/\ASave \d+ files?, then reject \d+ changes? in \d+ files?\?\z/, prompt)
  end

  defp reject_task_prompt?(%Model{}), do: false

  @doc "True when the tasks drawer's list is open with a selected row in `state`."
  @spec tasks_selected?(Model.t(), atom()) :: boolean()
  def tasks_selected?(
        %Model{ui: %{tasks_drawer: %{visible?: true, view: :list} = drawer}} = model,
        state
      ) do
    not new_task_prompt?(model) and selected_state?(drawer, state)
  end

  def tasks_selected?(%Model{}, _state), do: false

  @spec selected_state?(Minga.RenderModel.UI.TasksDrawer.t(), atom()) :: boolean()
  defp selected_state?(drawer, state) do
    case Minga.RenderModel.UI.TasksDrawer.selected(drawer) do
      %{state: ^state} -> true
      _other -> false
    end
  end

  @doc "True when the tasks drawer's selected task needs you because an edit waits for you to save a file."
  @spec tasks_waiting_for_save?(Model.t()) :: boolean()
  def tasks_waiting_for_save?(%Model{} = model) do
    tasks_selected?(model, :needs_you) and
      Minga.RenderModel.UI.TasksDrawer.selected(model.ui.tasks_drawer).words =~
        "Waiting for you to save"
  end

  @doc "True when the drawer lists at least one task, none needs you, and the selected one is not working."
  @spec tasks_list?(Model.t()) :: boolean()
  def tasks_list?(
        %Model{
          ui: %{tasks_drawer: %{visible?: true, view: :list, rows: [_ | _] = rows} = drawer}
        } =
          model
      ) do
    not new_task_prompt?(model) and not Enum.any?(rows, &(&1.state == :needs_you)) and
      not selected_state?(drawer, :working)
  end

  def tasks_list?(%Model{}), do: false

  @doc "True when the tasks drawer is open with no tasks, showing its empty state."
  @spec tasks_empty?(Model.t()) :: boolean()
  def tasks_empty?(
        %Model{ui: %{tasks_drawer: %{visible?: true, view: :list, rows: [], empty: %{}}}} = model
      ),
      do: not new_task_prompt?(model)

  def tasks_empty?(%Model{}), do: false

  @doc "True when the tasks drawer shows one task's `:diff` or `:output`."
  @spec tasks_view?(Model.t(), :diff | :output) :: boolean()
  def tasks_view?(%Model{ui: %{tasks_drawer: %{visible?: true, view: view}}} = model, view),
    do: not new_task_prompt?(model)

  def tasks_view?(%Model{}, _view), do: false

  @doc "True when the New task › prompt is open."
  @spec new_task_prompt?(Model.t()) :: boolean()
  def new_task_prompt?(%Model{minibuffer_prompt: prompt}) when is_binary(prompt),
    do: String.contains?(prompt, "New task")

  def new_task_prompt?(%Model{}), do: false
end
