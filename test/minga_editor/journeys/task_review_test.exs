defmodule MingaEditor.Journeys.TaskReviewTest do
  use Minga.Test.EditorCase, async: true

  import MingaEditor.RenderPipeline.TestHelpers, only: [run_scroll_stage: 2]

  alias Minga.Buffer
  alias Minga.Buffer.FileMutation
  alias Minga.Config.Options
  alias Minga.Core.{Decorations, Unicode}
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias Minga.RenderModel.Window.Row
  alias MingaAgent.Session
  alias MingaAgent.{SessionManager, SessionStore}
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaEditor.Agent.{EditTimeline, FileChange}
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.TaskReview
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.BufferDecorations
  alias MingaEditor.DisplayMap
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.LayoutPreset
  alias MingaEditor.FoldMap
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Mouse
  alias MingaEditor.Mouse.HitTest
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.PromptUI
  alias MingaEditor.Quickfix
  alias MingaEditor.RenderModel.Window.{SourceOffsetMap, VisualRow}
  alias MingaEditor.RenderPipeline
  alias MingaEditor.RenderPipeline.Content
  alias MingaEditor.Renderer.TextPresentation
  alias MingaEditor.Session.Capture
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.{NoticeWorkflow, TaskReviewWorkflow, Workflow}
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{BufferLifecycle, Conversation, Conversations, Windows}
  alias MingaEditor.StatusBar.Data, as: StatusBarData
  alias MingaEditor.{Layout, Window, WindowFocus, WindowTree}

  @task "task-review-journey"
  @original "first\nsecond\nthird"

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  test "Review opened from the named chat anchors and inventories that exact conversation",
       %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    path = Path.join(dir, "retained-alpha.ex")
    File.write!(path, "before")
    retained = start_supervised!({Buffer, file_path: path, events_registry: ctx.events_registry})
    change(retained, "ALPHA RETAINED", "alpha-only")

    timeline =
      EditTimeline.record_edit(EditTimeline.new(), %FileChange{
        path: path,
        before_content: "before",
        after_content: "ALPHA RETAINED",
        tool_call_id: "alpha-only",
        tool_name: "edit"
      })

    send_keys_sync(ctx, ":vsplit<CR>")
    launch = editor_state(ctx).workspace.windows.active
    focus_named_review_chat(ctx, timeline)

    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    opened = editor_state(ctx)
    assert {review_model, {^review, _, ^launch}} = TaskReviewWorkflow.focused(opened)
    assert {{^retained, _}, ^path, _, _, _} = TaskReview.selected(review_model)
    assert Buffer.content(review) =~ "retained-alpha.ex"

    send_key_sync(ctx, 9, 0)
    assert Conversations.focused_id(editor_state(ctx)) == @task

    send_key_sync(ctx, 9, 0)
    assert {_, {^review, _, ^launch}} = TaskReviewWorkflow.focused(editor_state(ctx))

    send_keys_sync(ctx, "<CR>")
    assert active_window_buffer(ctx) == retained
    assert Buffer.cursor(retained) == {0, 0}
  end

  test "Review from chat refuses a missing launcher rather than borrowing its sibling",
       %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    send_keys_sync(ctx, ":vsplit<CR>")
    launch = editor_state(ctx).workspace.windows.active
    focus_named_review_chat(ctx, EditTimeline.new())

    :sys.replace_state(ctx.editor, fn state ->
      {:ok, windows} = Windows.remove_window(state.workspace.windows, launch)
      %{state | workspace: SessionState.set_windows(state.workspace, windows)}
    end)

    send_keys_sync(ctx, "<SPC>ar")
    refused = editor_state(ctx)
    refute TaskReviewWorkflow.focused(refused)
    assert Conversations.focused_id(refused) == @task

    assert NoticeWorkflow.message(refused) ==
             "Open a file in this task's workspace to review its changes"
  end

  defp focus_named_review_chat(ctx, timeline) do
    :sys.replace_state(ctx.editor, fn state ->
      ui = UIState.replace_edit_timeline(state.workspace.agent_ui, timeline)
      alpha = Conversation.new(@task, ui) |> Conversation.attach(ui.connection.target.session)
      beta = Conversation.new("a newer task", UIState.new())

      state =
        state
        |> Conversations.open(alpha)
        |> Conversations.open(beta)
        |> Conversations.remember(@task)
        |> LayoutPreset.apply(:agent_right, @task)

      {id, _} = Windows.find_conversation(state.workspace.windows, @task)
      WindowFocus.focus(state, id)
    end)
  end

  test "the review opens once beside a split, previews, and confirms Keep all", %{tmp_dir: dir} do
    ctx = start_review_editor(dir, input_only: false)
    send_keys_sync(ctx, ":vsplit<CR>")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    assert Buffer.buffer_name(review) == "*minga-review*"
    assert Buffer.get_option(review, :line_numbers) == :none
    assert Buffer.get_option(ctx.buffer, :line_numbers) != :none
    assert Buffer.read_only?(review)
    assert Buffer.content(review) =~ "Nothing to review."

    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "b")

    wait_until(ctx, fn state ->
      match?({_, {^review, _, _}}, TaskReviewWorkflow.focused(state)) and
        Buffer.content(review) =~ "L3:1 replaced"
    end)

    assert Buffer.content(review) =~ "L1:1 replaced"
    assert Buffer.content(review) =~ "Unreviewed · 2 changes / 1 file"

    send_keys_sync(ctx, "]h=")
    assert ^review = await_review(ctx, :diff)
    assert Buffer.content(review) =~ "- third"
    assert Buffer.content(review) =~ "+ THIRD"
    refute Buffer.content(review) =~ "+ FIRST"
    send_keys_sync(ctx, "=")
    refute Buffer.content(review) =~ "+ THIRD"

    send_keys_sync(ctx, "/n<Esc>")
    assert {[_first, _last], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, @task)

    send_review_decision(ctx, "Y")

    wait_until_screen(ctx, fn ->
      screen_contains?(ctx, "Keep all 2 changes in 1 file?") and
        screen_contains?(ctx, "Kept changes stay marked")
    end)

    answer_review_confirmation(ctx, "No")
    assert Buffer.content(review) =~ "L3:1 replaced"
    refute Buffer.content(review) =~ "Passt."

    send_review_decision(ctx, "Y")
    answer_review_confirmation(ctx, "Yes")
    assert ^review = await_review(ctx, :decide)
    text = Buffer.content(review)
    assert text =~ "Kept"
    assert [_] = :binary.matches(text, "Passt.")

    wait_until_screen(ctx, fn ->
      screen_contains?(ctx, "Passt.") and screen_contains?(ctx, "THIRD")
    end)

    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nTHIRD"

    send_keys_sync(ctx, "q")
    assert active_window_buffer(ctx) == ctx.buffer
  end

  defp answer_review_confirmation(ctx, item) do
    %{shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: prompt}}}}} = editor_state(ctx)

    target = %MingaEditor.Target{
      surface: :command_completion,
      intent: :accept,
      generation: prompt.generation,
      item_id: item
    }

    send(ctx.editor, {:minga_input, {:gui_action, target}})
    editor_state(ctx)
  end

  test "compact Review keeps a full logical change on a single navigable row", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir, input_only: false)
    change(ctx.buffer, "first\nsecond\nTHIRD", "compact")
    ctx = send_resize(ctx, 47, 30)
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    state = editor_state(ctx)
    {_, {^review, window, _}} = TaskReviewWorkflow.focused(state)
    model = Enum.find(review_models(state), &(&1.window_id == window))

    {^window, ^review, _, view, _, _} = TaskReviewWorkflow.document(state.workspace)
    assert Buffer.get_option(review, :wrap) == false

    assert Enum.at(String.split(Buffer.content(review), "\n"), view.cursor_row) =~
             "replaced 1 line with 1"

    assert [_] = Enum.filter(model.rows, &(&1.buf_line == view.cursor_row))
  end

  test "Reply survives Review buffer retirement and Escape returns to the source cursor", %{
    tmp_dir: dir
  } do
    ctx = start_conversation_editor(dir)
    source = active_window_id(ctx)
    assert :ok = Buffer.move_to(ctx.buffer, {1, 2})
    task = open_task(ctx, "Retained reply draft")
    task_change(ctx, task, "first\nsecond\nTHIRD", "reply")

    send_keys_sync(ctx, "<Esc><Esc>q")
    assert active_window_id(ctx) == source
    review = open_conversation_review(ctx)

    assert BufferLifecycle.monitored?(editor_state(ctx).buffer_lifecycle, review)

    send_review_decision(ctx, "y")
    assert ^review = await_review(ctx, :decide)
    assert Buffer.content(review) =~ "Nothing left to decide."

    send_keys_sync(ctx, "<CR>")

    replied =
      wait_until(ctx, fn state ->
        not BufferLifecycle.monitored?(state.buffer_lifecycle, review)
      end)

    assert Conversations.focused_id(replied) == task.task
    assert replied.workspace.agent_ui.panel.prompt_buffer == task.prompt
    assert Buffer.content(task.prompt) == "Retained reply draft"
    assert replied.workspace.buffers.active == nil

    returned = send_keys_sync(ctx, "<Esc><Esc><Esc>")
    assert returned.workspace.windows.active == source
    assert active_window_buffer(ctx) == ctx.buffer
    assert Buffer.cursor(ctx.buffer) == {1, 2}
  end

  test "a settled Keep waits for its deferred refresh before the next signed diff", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "one")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "two")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    send_keys_sync(ctx, "]h")

    gap = pause_deferred_review(ctx)
    send(ctx.editor, {:minga_input, {:gui_action, review_decision_action(ctx, "y")}})
    assert_receive {^gap, {:ok, between}}, 2_000
    assert_receive {:review_before_refresh, ^gap, false}, 2_000
    assert TaskReviewWorkflow.pending?(between)

    send(ctx.editor, {:continue_review_refresh, gap})
    assert ^review = await_review(ctx, :refresh)
    send_keys_sync(ctx, "=")
    assert ^review = await_review(ctx, :diff)
    assert Buffer.content(review) =~ "Kept"
    assert Buffer.content(review) =~ "- first"
    assert Buffer.content(review) =~ "+ FIRST"
  end

  test "a deferred refresh no longer blocks after closing or replacing its target", %{
    tmp_dir: dir
  } do
    for action <- [:close, :change_target] do
      project = Path.join(dir, Atom.to_string(action))
      File.mkdir_p!(project)
      ctx = start_review_editor(project)
      change(ctx.buffer, "FIRST\nsecond\nthird", "one")
      change(ctx.buffer, "FIRST\nsecond\nTHIRD", "two")
      send_keys_sync(ctx, "<SPC>ar")
      review = await_review(ctx, :open)
      send_keys_sync(ctx, "]h")

      gap = pause_deferred_review(ctx, action)
      send(ctx.editor, {:minga_input, {:gui_action, review_decision_action(ctx, "y")}})
      assert_receive {^gap, {:ok, canceled}}, 2_000
      assert_receive {:review_before_refresh, ^gap, false}, 2_000
      refute TaskReviewWorkflow.pending?(canceled)

      send(ctx.editor, {:continue_review_refresh, gap})
      settled = editor_state(ctx)
      refute TaskReviewWorkflow.pending?(settled)

      case action do
        :close ->
          assert settled.workspace.buffers.active == ctx.buffer

        :change_target ->
          assert settled.workspace.buffers.active == review
          assert UIState.task_id(settled.workspace.agent_ui) == "another-task"
      end
    end
  end

  test "a changed-file comparison opens the selected signed change in grouped Review",
       %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    second = add_background_review_buffer(ctx, dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "first")
    change(second, "SECOND", "second")
    path = Buffer.file_path(second)

    :sys.replace_state(ctx.editor, &MingaEditor.Commands.EditTimeline.review_file(&1, path))

    state = wait_until(ctx, &(TaskReviewWorkflow.focused(&1) != nil))
    assert {review, {pane, _, _}} = TaskReviewWorkflow.focused(state)
    assert {{^second, _}, ^path, _, _, _} = TaskReview.selected(review)
    assert Buffer.content(pane) =~ "- background"
    assert Buffer.content(pane) =~ "+ SECOND"

    send_review_decision(ctx, "n")
    await_review(ctx, :decide)
    assert Buffer.content(second) == "background"
    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nthird"
  end

  test "unwitnessed raw decision keys cannot act before the first presented Review", %{
    tmp_dir: dir
  } do
    # Input-only mode has mounted the pane but has not presented a frontend frame.
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "b")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)

    for key <- ["y", "n", "Y"] do
      send_keys_sync(ctx, key)
      refute PromptUI.open?(editor_state(ctx))
      refute EffectScheduler.active_activity?(editor_state(ctx).effect_scheduler, :task_review)
      assert {[_first, _third], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, @task)
    end

    send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "task_review_reject"}}})
    editor_state(ctx)
    refute EffectScheduler.active_activity?(editor_state(ctx).effect_scheduler, :task_review)
    assert {[_first, _third], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, @task)

    # Navigation changes selection, but another unwitnessed key still cannot act.
    send_keys_sync(ctx, "]hn")
    assert {[_first, _third], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, @task)
    send_review_decision(ctx, "n")
    assert ^review = await_review(ctx, :decide)
    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nthird"
  end

  test "pointer actions select and decide only the change from the painted review", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "b")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)

    old_reject = semantic_review_target(ctx, :task_review_reject)
    third = review_pointer_target(ctx, review, "L3:1")
    assert Minga.Editing.in_leader?(send_keys_sync(ctx, "<SPC>"))
    click_review(ctx, third)
    selected = editor_state(ctx)
    refute Minga.Editing.in_leader?(selected)
    assert {model, _pane} = TaskReviewWorkflow.focused(selected)
    assert {_, _, {2, 0}, _, _} = TaskReview.selected(model)

    click_semantic_review(ctx, old_reject)
    {old_id, old_generation, _, _, old_offer} = old_reject

    :sys.replace_state(
      ctx.editor,
      &TaskReviewWorkflow.decide_presented(
        &1,
        old_id,
        old_generation,
        old_offer,
        :task_review_keep
      )
    )

    assert {[_first, _third], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, @task)

    {id, generation, line, field, offer} = semantic_review_target(ctx, :task_review_keep_all)
    blank = {id, generation, line, field - 1, offer}
    label = {id, generation, line, field + 1, offer}

    click_semantic_review(ctx, blank)
    refute PromptUI.open?(editor_state(ctx))
    click_semantic_review(ctx, label)
    assert PromptUI.open?(editor_state(ctx))
    answer_review_confirmation(ctx, "No")
    refute PromptUI.open?(editor_state(ctx))
    assert {[_first, _third], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, @task)

    click_semantic_review(ctx, semantic_review_target(ctx, :task_review_reject))
    assert ^review = await_review(ctx, :decide)
    assert ^review = await_review(ctx, :refresh)
    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nthird"
    assert {[_first], _, {0, 1, _}} = Buffer.task_review_entries(ctx.buffer, @task)

    click_semantic_review(ctx, semantic_review_target(ctx, :task_review_jump))
    assert active_window_buffer(ctx) == ctx.buffer
    assert Buffer.cursor(ctx.buffer) == {0, 0}
  end

  test "file folds use Vim disclosure and search reveals a hidden child without changing logical text",
       %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    other = add_background_review_buffer(ctx, dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "first")
    change(other, "replacement\nsecond", "other")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)

    {id, ^review, version, view, folds, selected} =
      TaskReviewWorkflow.document(editor_state(ctx).workspace)

    assert {buffer, _} = selected
    assert buffer == ctx.buffer
    other_group = {:file, :unreviewed, Buffer.file_path(other)}
    group = Map.fetch!(view.groups, other_group)
    assert FoldMap.fold_start?(folds, group.start_line)
    assert FoldMap.folded?(folds, group.end_line)
    assert {text, ^version} = Buffer.content_with_version(review)
    assert text =~ "replaced 1 line with 2"

    send_keys_sync(ctx, "/with 2<CR>")

    {^id, ^review, ^version, searched, folds, {^other, _}} =
      TaskReviewWorkflow.document(editor_state(ctx).workspace)

    assert searched.generation == view.generation
    refute searched.offer == view.offer
    refute FoldMap.fold_start?(folds, group.start_line)
    assert elem(Buffer.cursor(review), 0) == group.end_line
    assert Buffer.content(review) == text

    send_keys_sync(ctx, "za")

    {^id, ^review, ^version, folded, folds, nil} =
      TaskReviewWorkflow.document(editor_state(ctx).workspace)

    assert folded.generation == view.generation
    assert FoldMap.fold_start?(folds, group.start_line)
    assert elem(Buffer.cursor(review), 0) == group.start_line
    send_review_decision(ctx, "y")
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(other, @task)
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, @task)

    # The disclosure control operates on the same BEAM fold as za.
    node = Enum.find(folded.nodes, &(&1.id == other_group))

    {_, field} =
      Enum.find(Enum.with_index(node.fields), fn {field, _} ->
        field.action == {:disclose, other_group}
      end)

    click_semantic_review(ctx, {id, folded.generation, node.line, field, folded.offer})

    {^id, ^review, ^version, _, folds, nil} =
      TaskReviewWorkflow.document(editor_state(ctx).workspace)

    refute FoldMap.fold_start?(folds, group.start_line)
    assert Buffer.content_with_version(review) == {text, version}

    # A file inserted earlier in tree order changes logical row numbers, not
    # the identity of an existing disclosure or the file-header caret.
    added = add_background_review_buffer(ctx, dir, "a-before.ex")
    change(added, "new", "inserted-file")
    assert ^review = await_review(ctx, :refresh)

    {^id, ^review, _, refreshed, folds, nil} =
      TaskReviewWorkflow.document(editor_state(ctx).workspace)

    refreshed_group = Map.fetch!(refreshed.groups, other_group)
    added_group = Map.fetch!(refreshed.groups, {:file, :unreviewed, Buffer.file_path(added)})
    assert refreshed_group.start_line > group.start_line
    refute FoldMap.fold_start?(folds, refreshed_group.start_line)
    assert FoldMap.fold_start?(folds, added_group.start_line)
    assert elem(Buffer.cursor(review), 0) == refreshed_group.start_line
    click_semantic_review(ctx, {id, folded.generation, node.line, field, folded.offer})

    {^id, ^review, _, ^refreshed, ^folds, nil} =
      TaskReviewWorkflow.document(editor_state(ctx).workspace)

    send_keys_sync(ctx, ":Minga review<CR>")
    assert ^review = await_review(ctx, :open_with_quickfix)
    assert [_, _, _] = Quickfix.entries(editor_state(ctx).interaction.quickfix)
  end

  test "Review fit applies only to the measured pane and current document", %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "fit")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    state = editor_state(ctx)
    {id, ^review, _, view, _, selected} = TaskReviewWorkflow.document(state.workspace)
    {_, {_, _, parent}} = TaskReviewWorkflow.focused(state)
    source_viewport = state.workspace.windows.map[parent].viewport

    assert TaskReviewWorkflow.fit(state, id, view.generation + 1, 35, 8) == state
    assert TaskReviewWorkflow.fit(state, parent, view.generation, 35, 8) == state
    fitted = TaskReviewWorkflow.fit(state, id, view.generation, 35, 8)
    assert %{rows: 8, cols: 35, reserved: 0} = fitted.workspace.windows.map[id].viewport
    assert fitted.workspace.windows.map[parent].viewport == source_viewport
    assert {^id, ^review, _, ^view, _, ^selected} = TaskReviewWorkflow.document(fitted.workspace)
  end

  test "a painted review row and Close work from source Insert without editing", %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    edited = "FIRST\nsecond\nTHIRD"
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, edited, "b")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    third = review_pointer_target(ctx, review, "L3:1")

    send_keys_sync(ctx, "<SPC>wl2G0i")
    assert active_window_buffer(ctx) == ctx.buffer
    assert editor_mode(ctx) == :insert
    click_review(ctx, third)
    assert editor_mode(ctx) == :normal
    assert {model, _pane} = TaskReviewWorkflow.focused(editor_state(ctx))
    assert {_, _, {2, 0}, _, _} = TaskReview.selected(model)
    close = semantic_review_target(ctx, :task_review_close)
    monitor = Process.monitor(review)

    send_keys_sync(ctx, "<SPC>wli")
    assert active_window_buffer(ctx) == ctx.buffer
    assert editor_mode(ctx) == :insert
    click_semantic_review(ctx, close)
    assert editor_mode(ctx) == :normal
    assert active_window_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {1, 0}
    assert buffer_content(ctx) == edited
    assert_receive {:DOWN, ^monitor, :process, ^review, :shutdown}
  end

  test "a stale presented Reject cannot exit Insert or decide a replacement", %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "old")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    old_hit = semantic_review_target(ctx, :task_review_reject)
    old_text = Buffer.content(review)

    send_review_decision(ctx, "n")
    assert ^review = await_review(ctx, :decide)
    assert ^review = await_review(ctx, :refresh)
    assert Buffer.content(ctx.buffer) == @original

    change(ctx.buffer, "FIRST\nsecond\nthird", "replacement")
    send_keys_sync(ctx, "<SPC>ar")
    assert ^review = await_review(ctx, :open)
    refute Buffer.content(review) =~ "Passt."
    assert Buffer.content(review) =~ "L1:1 replaced"
    assert old_text =~ "L1:1 replaced"

    keep = semantic_review_target(ctx, :task_review_keep)
    send_keys_sync(ctx, "<SPC>wli")
    assert active_window_buffer(ctx) == ctx.buffer
    assert editor_mode(ctx) == :insert
    click_semantic_review(ctx, old_hit)
    assert editor_mode(ctx) == :insert
    assert active_window_buffer(ctx) == ctx.buffer
    # A fresh Keep must win; a stale Reject accepted first would occupy the decision slot
    # or already have removed the replacement from disk and retired its attribution.
    click_semantic_review(ctx, keep)
    assert editor_mode(ctx) == :normal
    assert ^review = await_review(ctx, :decide)
    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nthird"
    assert {[], nil, {1, 1, _}} = Buffer.task_review_entries(ctx.buffer, @task)
  end

  for {decision, key, expected} <- [{:keep, "y", "GAMMA"}, {:reject, "n", "gamma"}] do
    test "#{decision} reviews only Minga's bytes on a co-edited line", %{tmp_dir: dir} do
      original = "alpha\nbeta\ngamma; original\n"
      edited = "alpha\nbeta\nGAMMA; original\n"
      path = Path.join(dir, "review.txt")
      File.write!(path, original)
      ctx = start_editor(original, file_path: path)
      connect_review(ctx)
      observe_review_completions(ctx)

      change(ctx.buffer, edited, "gamma")
      assert File.read!(path) == edited
      send_keys_sync(ctx, "3G0focwuser<Esc>")
      assert buffer_content(ctx) == "alpha\nbeta\nGAMMA; user\n"
      assert Buffer.author_at(ctx.buffer, {2, 0}) == {:minga, @task}
      assert Buffer.author_at(ctx.buffer, {2, 7}) == :you
      send_keys_sync(ctx, "u")
      assert buffer_content(ctx) == edited
      send_keys_sync(ctx, "<C-r>:w<CR><SPC>ar")
      review = await_review(ctx, :open)
      assert File.read!(path) == "alpha\nbeta\nGAMMA; user\n"
      assert Buffer.content(review) =~ "review.txt"

      send_keys_sync(ctx, "=")
      assert ^review = await_review(ctx, :diff)
      assert Buffer.content(review) =~ "- gamma; user"
      assert Buffer.content(review) =~ "+ GAMMA; user"
      send_keys_sync(ctx, "<CR>")
      assert active_window_buffer(ctx) == ctx.buffer
      assert buffer_cursor(ctx) == {2, 0}

      send_keys_sync(ctx, "<SPC>ar")
      assert ^review = await_review(ctx, :open)
      send_review_decision(ctx, unquote(key))
      assert ^review = await_review(ctx, :decide)
      assert File.read!(path) == "alpha\nbeta\n#{unquote(expected)}; user\n"
      assert {[], nil, _} = Buffer.task_review_entries(ctx.buffer, @task)
      send_keys_sync(ctx, "q")
      assert active_window_buffer(ctx) == ctx.buffer
      assert buffer_cursor(ctx) == {2, 0}
    end
  end

  for frontend <- [:native_gui, :tui] do
    test "#{frontend} Review projects the correct title and modeline without changing focus", %{
      tmp_dir: dir
    } do
      ctx =
        start_review_editor(dir,
          project_root: dir,
          width: 180,
          height: 40,
          capabilities: %Capabilities{frontend_type: unquote(frontend), semantic_ui: true}
        )

      change(ctx.buffer, "FIRST\nsecond\nthird", "a")
      change(ctx.buffer, "FIRST\nsecond\nTHIRD", "b")
      send_keys_sync(ctx, "<SPC>ar")
      review_buffer = await_review(ctx, :open)
      state = editor_state(ctx)
      {_, {^review_buffer, review_window, _}} = TaskReviewWorkflow.focused(state)
      assert active_window_buffer(ctx) == review_buffer

      assert %{file_identity: nil, rect: {_, _, width, _}} =
               Enum.find(review_models(state), &(&1.window_id == review_window))

      status = StatusBarData.from_state(state).common

      if unquote(frontend) == :native_gui do
        assert width == 60
        title = MingaEditor.Title.format_gui(state)
        assert title == "review.ex review"

        assert state
               |> MingaEditor.RenderPipeline.Input.from_editor_state()
               |> MingaEditor.Title.format_gui() == title

        assert status.status.file.name == "review.ex"
        assert status.status.file.filetype == :elixir
        assert status.change_position == {1, 2}
        assert status.change_target == nil
      else
        # The terminal's 52-column pane reserves two columns for its rounded frame.
        assert width == 50
        assert status.status.file.name == "*minga-review*"
        assert status.change_position == nil
      end

      connect_review(ctx)
      disconnected = editor_state(ctx)
      status = StatusBarData.from_state(disconnected).common

      if unquote(frontend) == :native_gui do
        assert MingaEditor.Title.format_gui(disconnected) == "Minga"
        assert status.status.file.name == ""
        assert status.change_position == nil
      else
        assert status.status.file.name == "*minga-review*"
      end
    end
  end

  test "Close still dismisses the mounted review after its connection changes", %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    reject = semantic_review_target(ctx, :task_review_reject)
    {window, generation, _, _, _} = reject
    {_, {^review, ^window, source}} = TaskReviewWorkflow.focused(editor_state(ctx))
    await_source_projection(ctx)

    assert %{^window => _, ^source => _} =
             TaskReviewWorkflow.frame_labels(editor_state(ctx).workspace)

    connect_review(ctx)
    disconnected = editor_state(ctx)
    labels = TaskReviewWorkflow.frame_labels(disconnected.workspace)
    assert %{^window => {"*minga-review*  Review", _, _}} = labels
    refute Map.has_key?(labels, source)

    assert {^window, ^review, _, %{generation: ^generation, offer: 0}, _, _} =
             TaskReviewWorkflow.document(disconnected.workspace)

    assert TaskReviewWorkflow.source_selection(disconnected.workspace) == nil
    assert TaskReviewWorkflow.source_projection(disconnected.workspace) == nil

    assert %{window_id: ^window, generation: ^generation, offer: 0} =
             MingaEditor.RenderModel.UI.TaskReviewBuilder.build(disconnected.workspace)

    models = review_models(disconnected)

    assert %{review_frame: %{title: "*minga-review*  Review", focused: true}} =
             Enum.find(models, &(&1.window_id == window))

    assert %{review_frame: nil, review_source: nil} =
             Enum.find(models, &(&1.window_id == source))

    click_semantic_review(ctx, reject)
    assert active_window_buffer(ctx) == review
    assert {[_first], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, @task)

    monitor = Process.monitor(review)
    click_semantic_review(ctx, semantic_review_target(ctx, :task_review_close))
    assert active_window_buffer(ctx) == ctx.buffer
    assert_receive {:DOWN, ^monitor, :process, ^review, :shutdown}
    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nthird"
  end

  test "task completion and rename refresh the mounted Review without a file edit", %{
    tmp_dir: dir
  } do
    owner = self()

    clock = fn
      {:status_changed, :thinking} -> 1_000
      {:status_changed, :idle} -> 61_000
      {:title_changed, _} -> 61_000
      _ -> 122_000
    end

    ctx = start_review_editor(dir, agent_task_clock: clock)

    :sys.replace_state(ctx.editor, fn state ->
      state
      |> TaskWorkflow.follow(owner, session_id: @task, title: "First goal")
      |> TaskWorkflow.observe(owner, {:status_changed, :thinking})
    end)

    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "b")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    send_keys_sync(ctx, "]h=")
    assert ^review = await_review(ctx, :diff)

    before = editor_state(ctx)
    connection = before.workspace.agent_ui.connection.target
    {initial, _} = TaskReviewWorkflow.focused(before)
    {window, ^review, _, view, _, selected} = TaskReviewWorkflow.document(before.workspace)
    assert initial.status == {:working, 121_000}
    assert Buffer.content(review) =~ "Working"

    send(ctx.editor, {:agent_event, owner, {:status_changed, :idle}})
    send(ctx.editor, {:agent_event, owner, {:title_changed, "Renamed goal"}})

    completed =
      wait_until(ctx, fn _state -> Buffer.content(review) =~ "Renamed goal" end)

    assert completed.workspace.agent_ui.connection.target == connection
    assert {settled, _} = TaskReviewWorkflow.focused(completed)
    assert settled.status == {:done, 61_000}
    assert TaskReview.selected(settled) == TaskReview.selected(initial)
    assert settled.inline_diff == initial.inline_diff

    assert {^window, ^review, _, updated, _, ^selected} =
             TaskReviewWorkflow.document(completed.workspace)

    assert updated.offer == view.offer
    assert Buffer.content(review) =~ "Done 1 min ago"
    assert StatusBarData.from_state(completed).common.review == {:done, 2, :review}
    refute EffectScheduler.active_activity?(completed.effect_scheduler, :task_review)

    send_review_decision(ctx, "n")
    assert ^review = await_review(ctx, :decide)
    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nthird"
  end

  test "switching light and dark restyles an open diff without replacing its text", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    send_keys_sync(ctx, "=")
    assert ^review = await_review(ctx, :diff)
    {text, version} = Buffer.content_with_version(review)
    cursor = Buffer.cursor(review)

    assert text =~ "+ FIRST"
    added = elem(cursor, 0) + 3

    :sys.replace_state(
      ctx.editor,
      &MingaEditor.apply_runtime_config_option(&1, :theme, :astrodark)
    )

    dark = Buffer.decorations(review)

    :sys.replace_state(ctx.editor, fn state ->
      MingaEditor.apply_runtime_config_option(state, :theme, :catppuccin_latte)
    end)

    light = Buffer.decorations(review)

    assert Decorations.generated_row_background(dark, elem(cursor, 0)) !=
             Decorations.generated_row_background(light, elem(cursor, 0))

    [dark_sign | _] = Enum.sort_by(Decorations.highlights_for_line(dark, added), & &1.start)
    [light_sign | _] = Enum.sort_by(Decorations.highlights_for_line(light, added), & &1.start)
    refute dark_sign.style.fg == light_sign.style.fg

    assert Buffer.content_with_version(review) == {text, version}
    assert Buffer.cursor(review) == cursor
    assert active_window_buffer(ctx) == review
  end

  test "a delayed reopen preserves the newer pointer selection in the same review", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir)
    other = add_background_review_buffer(ctx, dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "b")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    assert {initial, _} = TaskReviewWorkflow.focused(editor_state(ctx))
    assert {first, _, {0, 0}, _, _} = TaskReview.selected(initial)

    click = review_pointer_target(ctx, review, "L3:1")
    :ok = :sys.suspend(other)

    last =
      try do
        send_keys_sync(ctx, "<SPC>ar")
        click_review(ctx, click)
        assert {selected, _} = TaskReviewWorkflow.focused(editor_state(ctx))
        assert {last, _, {2, 0}, _, _} = TaskReview.selected(selected)
        last
      after
        :ok = :sys.resume(other)
      end

    assert ^review = await_review(ctx, :open)
    assert {refreshed, _} = TaskReviewWorkflow.focused(editor_state(ctx))
    assert {^last, _, {2, 0}, _, _} = TaskReview.selected(refreshed)

    connect_review(ctx)
    send_keys_sync(ctx, "<SPC>ar")
    assert ^review = await_review(ctx, :open)
    assert {reconnected, _} = TaskReviewWorkflow.focused(editor_state(ctx))
    assert {^first, _, {0, 0}, _, _} = TaskReview.selected(reconnected)
  end

  test "Enter from a conversation review focuses the original dirty split and returns to draft B",
       %{tmp_dir: dir} do
    ctx = start_conversation_editor(dir, "sibling.ex")
    {ctx, source_window, sibling_window, sibling} = open_review_split(ctx, dir)
    a = open_task(ctx, "Draft A")
    send_keys_sync(ctx, "<Esc><Esc>q")
    b = open_task(ctx, "Draft B, unsent")
    refute a.task == b.task
    task_change(ctx, b, "first\nsecond\nTHIRD", "c")

    review = open_conversation_review(ctx)
    assert Buffer.content(review) =~ "L3:1"

    send_keys_sync(ctx, "<SPC>ar")
    assert ^review = await_review(ctx, :open)
    assert :ok = Buffer.move_to(ctx.buffer, {0, 0})
    assert :ok = Buffer.insert_text(ctx.buffer, "new first line\n")
    assert Buffer.content(review) =~ "L3:1"

    folded = fold_ordinary_panes(ctx, [{source_window, 0, 3}, {sibling_window, 0, 2}])
    assert FoldMap.folded?(folded.map[source_window].fold_map, 3)
    sibling_fold = folded.map[sibling_window].fold_map
    assert FoldMap.folded?(sibling_fold, 1)

    jumped = send_keys_sync(ctx, "<CR>")
    assert jumped.workspace.keymap_scope == :editor
    assert active_window_buffer(ctx) == ctx.buffer
    assert active_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {3, 0}
    assert %{active: ^source_window, map: windows} = jumped.workspace.windows
    assert %Window{cursor: {3, 0}, fold_map: source_fold} = windows[source_window]
    refute FoldMap.folded?(source_fold, 3)

    assert %Window{content: {:buffer, ^sibling}, cursor: {0, 2}, fold_map: ^sibling_fold} =
             windows[sibling_window]

    assert Buffer.content(sibling) == @original
    assert Buffer.content(ctx.buffer) == "new first line\nfirst\nsecond\nTHIRD"
    assert Buffer.dirty?(ctx.buffer)
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, b.task)

    returned = send_keys_sync(ctx, "<SPC>av")
    assert Conversations.focused_id(returned) == b.task
    assert returned.workspace.agent_ui.panel.prompt_buffer == b.prompt
    assert Buffer.content(b.prompt) == "Draft B, unsent"
    assert Buffer.content(a.prompt) == "Draft A"
    refute {:user, "Draft B, unsent"} in Session.messages(b.session)
  end

  test "a cold local conversation restores its unsent draft and reviews only its own saved change",
       %{tmp_dir: dir} do
    path = Path.join(dir, "review.ex")
    File.write!(path, @original)
    swap_dir = Path.join(dir, "swap")
    source = start_supervised!({Buffer, file_path: path, swap_dir: swap_dir}, id: :cold_source)
    first_id = make_ref()
    opts = cold_restore_options(dir)
    before = start_editor("", [child_id: first_id] ++ opts)
    assert :ok = MingaEditor.open_file(before.editor, path)
    assert active_window_buffer(before) == source

    split = send_keys_sync(before, "2l:vsplit<CR>")
    [left, right] = WindowTree.leaves(split.workspace.windows.tree)

    send_gui_action(
      before,
      {:focus_window, right, split.workspace.windows.map[right].accessibility_generation}
    )

    send_keys_sync(before, "j0l")

    draft = "Never sent to the provider"
    %{task: id, session: previous} = open_task(before, draft)
    on_exit(fn -> SessionManager.stop_session(id) end)

    wait_until(before, fn _ ->
      match?({:ok, _, %{text: ^draft}}, SessionStore.read_presentation(id))
    end)

    # Both tasks have undecided edits in the same file, and both source panes show it.
    change(source, "FIRST\nsecond\nthird", "foreign edit", "other-task")
    change(source, "FIRST\nSECOND\nthird", "own rejected edit", id)
    assert {:ok, rejected, {:minga, ^id}, 1} = Buffer.prepare_review(source, :latest)
    assert {:ok, [_]} = Buffer.decide_review(source, rejected, :reject_preserving_cursor)
    change(source, "FIRST\nsecond\nTHIRD", "own edit", id)
    assert :ok = Buffer.save(source)

    snapshot = Capture.snapshot(editor_state(before))
    assert snapshot.active_pane == 2
    assert :ok = Minga.Session.save(snapshot, session_dir: opts[:session_dir], project_root: dir)
    assert :ok = stop_supervised(first_id)
    assert :ok = stop_supervised(:cold_source)
    down = Process.monitor(previous)
    assert :ok = SessionManager.stop_session(id)
    assert_receive {:DOWN, ^down, :process, ^previous, _}
    assert {:error, :not_found} = SessionManager.get_session(id)
    assert {:ok, _record} = SessionStore.load_recoverable(id)

    reopened_source =
      start_supervised!({Buffer, file_path: path, swap_dir: swap_dir}, id: :reopened_source)

    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(reopened_source, "other-task")

    restored = start_editor("", opts)
    observe_review_completions(restored)

    ready = wait_until(restored, &match?([_], &1.workspace.buffers.list))
    assert Conversations.focused_id(ready) == id

    ready =
      wait_until(restored, fn state ->
        match?(%{request: {:ready, _, _}}, state.workspace.agent_ui.draft_save)
      end)

    assert PromptBuffer.prompt_text(ready.workspace.agent_ui) == draft

    session = Conversations.session(ready)
    refute session == previous
    assert Session.session_id(session) == id
    refute {:user, draft} in Session.messages(session)
    [restored_left, restored_right, _chat] = WindowTree.leaves(ready.workspace.windows.tree)
    left_cursor = split.workspace.windows.map[left].cursor
    assert ready.workspace.windows.map[restored_left].cursor == left_cursor
    assert ready.workspace.windows.map[restored_right].cursor == {1, 1}

    review = open_conversation_review(restored)

    assert {review_state, {^review, _, ^restored_right}} =
             TaskReviewWorkflow.focused(editor_state(restored))

    assert review_state.task == id
    assert Buffer.content(review) =~ "L3:1 replaced"
    assert Buffer.content(review) =~ "Rejected · 1 change"
    assert Buffer.content(review) =~ "1 file · +2 −2"
    refute Buffer.content(review) =~ "FIRST"

    jumped = send_keys_sync(restored, "<CR>")
    assert jumped.workspace.windows.active == restored_right
    assert Buffer.cursor(active_window_buffer(restored)) == {2, 0}
    assert jumped.workspace.windows.map[restored_left].cursor == left_cursor
    assert File.read!(path) == "FIRST\nsecond\nTHIRD"
  end

  defp cold_restore_options(dir) do
    [
      empty: true,
      project_root: dir,
      session_dir: Path.join(dir, "sessions"),
      capabilities: %Capabilities{frontend_type: :native_gui, semantic_ui: true},
      agent_provider_module: Minga.Test.SessionMockProvider,
      agent_arrival_budget_ms: 4_000
    ]
  end

  test "the first new file moves an already open empty Review beside its launcher",
       %{tmp_dir: dir} do
    ctx = start_conversation_editor(dir, "sibling.ex")
    {ctx, launch, sibling, _} = open_review_split(ctx, dir)
    task = open_task(ctx, "Review a new edit")
    before = editor_state(ctx).workspace.windows

    review = open_conversation_review(ctx)
    empty = editor_state(ctx)
    id = empty.workspace.windows.active
    %{editor_area: {_, col, width, _}, window_layouts: layouts} = Layout.compute(empty)
    assert {drawer_row, ^col, ^width, _} = layouts[id].total
    assert drawer_row > elem(layouts[launch].total, 0)
    assert drawer_row > elem(layouts[sibling].total, 0)
    assert {:ok, tree} = WindowTree.close(empty.workspace.windows.tree, id)
    assert tree == before.tree

    path = Path.join(dir, "new.ex")

    created =
      start_supervised!(
        {Buffer, file_path: path, allow_missing: true, events_registry: ctx.events_registry}
      )

    assert {:ok, _receipt} =
             Buffer.conditional_mutate(
               created,
               :absent,
               {:create, "created\n"},
               {:buffer, path},
               {:minga, task.task, "create"}
             )

    notify_task_file(ctx, task, path, :absent, "created\n", "create", "write")

    active =
      wait_until(ctx, fn state ->
        match?(
          {%TaskReview{pending: [_]}, {^review, ^id, ^launch}},
          TaskReviewWorkflow.focused(state)
        )
      end)

    assert Buffer.content(review) =~ "new.ex  new · 1"
    assert Buffer.content(review) =~ "+1 −0"
    assert active.workspace.windows.active == id
    %{window_layouts: layouts} = Layout.compute(active)
    assert elem(layouts[id].total, 0) == elem(layouts[launch].total, 0)
    assert elem(layouts[id].total, 1) < elem(layouts[launch].total, 1)
    assert elem(layouts[id].total, 2) < width
    assert send_keys_sync(ctx, "q").workspace.windows.active == launch
  end

  test "Go to uses the visible sibling rather than replacing the dirty launcher", %{tmp_dir: dir} do
    ctx = start_conversation_editor(dir, "sibling.ex")
    {ctx, launch, sibling_window, sibling} = open_review_split(ctx, dir)
    task = open_task(ctx, "Keep this draft")
    launcher_path = Buffer.file_path(ctx.buffer)
    sibling_path = Buffer.file_path(sibling)
    change(ctx.buffer, "first\nsecond\nTHIRD", "launcher change", task.task)
    saved_launcher = File.read!(launcher_path)
    assert {:ok, 0} = Buffer.set_option(ctx.buffer, :auto_save_delay_ms, 0)
    assert :ok = Buffer.move_to(ctx.buffer, {0, 0})
    assert :ok = Buffer.insert_text(ctx.buffer, "my edits\n")
    suffix = "\n" <> Enum.map_join(1..75, "\n", &"line #{&1}") <> "\nlast"
    assert :ok = Buffer.move_to(sibling, {2, 5})
    assert :ok = Buffer.insert_text(sibling, suffix)
    assert :ok = Buffer.save(sibling)
    change(sibling, "FIRST\nsecond\nthird" <> suffix, "sibling first change", task.task)

    change(
      sibling,
      "FIRST\nsecond\nthird" <> String.replace_suffix(suffix, "last", "LAST"),
      "sibling second change",
      task.task
    )

    review = open_conversation_review(ctx)
    opened = editor_state(ctx)

    assert %{^launch => %{path: ^launcher_path, ordinal: 1, total: 3}, ^sibling_window => nil} =
             review_headers(opened, [launch, sibling_window])

    review_window = opened.workspace.windows.active
    first_sibling = send_keys_sync(ctx, "]h")
    assert first_sibling.workspace.windows.active == review_window
    assert first_sibling.workspace.windows.map[sibling_window].viewport.top == 0

    assert %{^launch => nil, ^sibling_window => %{path: ^sibling_path, ordinal: 2, total: 3}} =
             review_headers(first_sibling, [launch, sibling_window])

    moved = send_keys_sync(ctx, "]h")
    assert moved.workspace.windows.active == review_window
    assert moved.workspace.windows.map[sibling_window].viewport.top > 0

    assert %{^launch => nil, ^sibling_window => %{path: ^sibling_path, ordinal: 3, total: 3}} =
             review_headers(moved, [launch, sibling_window])

    assert Buffer.content(review) =~ "L79:1 replaced"
    before = editor_state(ctx).workspace.windows

    jumped = send_keys_sync(ctx, "<CR>")
    assert jumped.workspace.windows.active == sibling_window
    assert active_window_buffer(ctx) == sibling
    assert Buffer.cursor(sibling) == {78, 0}

    assert %{^launch => nil, ^sibling_window => %{path: ^sibling_path, ordinal: 3, total: 3}} =
             review_headers(jumped, [launch, sibling_window])

    assert jumped.workspace.windows.map[launch] == before.map[launch]
    assert Buffer.content(ctx.buffer) == "my edits\nfirst\nsecond\nTHIRD"
    assert Buffer.dirty?(ctx.buffer)
    assert File.read!(launcher_path) == saved_launcher

    assert Conversations.focused_id(send_keys_sync(ctx, "<SPC>av")) == task.task
    assert Buffer.content(task.prompt) == "Keep this draft"
    assert ^review = open_conversation_review(ctx)

    back_selected = send_keys_sync(ctx, "[h[h")

    assert back_selected.workspace.windows.active == review_window

    assert %{^launch => %{path: ^launcher_path, ordinal: 1, total: 3}, ^sibling_window => nil} =
             review_headers(back_selected, [launch, sibling_window])

    back = send_keys_sync(ctx, "<CR>")
    assert back.workspace.windows.active == launch
    assert buffer_cursor(ctx) == {3, 0}

    assert %{^launch => %{path: ^launcher_path, ordinal: 1, total: 3}, ^sibling_window => nil} =
             review_headers(back, [launch, sibling_window])

    assert Buffer.dirty?(ctx.buffer)
    assert File.read!(launcher_path) == saved_launcher
  end

  test "the selected source shows signed rows without changing its sibling, text or cursor", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir)
    buffer = ctx.buffer
    assert {:ok, false} = Buffer.set_option(buffer, :wrap, false)
    change(buffer, "FIRST\nsecond\nthird", "a")
    change(buffer, "FIRST\nsecond\nTHIRD", "b")
    split = send_keys_sync(ctx, "gg0:vsplit<CR>")
    %Windows{active: source, map: map} = split.workspace.windows
    [sibling] = Map.keys(Map.delete(map, source))
    cursor = Buffer.cursor(buffer)
    base_decorations = Buffer.decorations(buffer)

    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    opened = await_source_projection(ctx)
    selected = Enum.find(review_models(opened), &(&1.window_id == source))
    ordinary = Enum.find(review_models(opened), &(&1.window_id == sibling))
    [ghost] = Enum.filter(selected.rows, &(&1.row_type == :virtual_line))
    live = Enum.find(selected.rows, &(&1.row_type == :normal and &1.buf_line == 0))

    assert ghost.text == "first"
    assert Row.source_lines(ghost) == 0
    assert live.text == "FIRST"
    assert selected.gutter.review_marks == %{ghost.row_id => :removed, live.row_id => :added}

    for row <- [ghost, live] do
      assert Enum.any?(row.spans, &(&1.bg != 0 and &1.end_col > Unicode.display_width(row.text)))
    end

    assert Enum.all?(ordinary.rows, &(&1.row_type == :normal))
    assert ordinary.gutter.review_marks == %{}
    assert Buffer.content(buffer) == "FIRST\nsecond\nTHIRD"
    assert Buffer.decorations(buffer).virtual_texts == base_decorations.virtual_texts

    assert Buffer.decorations(buffer).generated_row_backgrounds ==
             base_decorations.generated_row_backgrounds

    assert Buffer.cursor(buffer) == cursor
    assert opened.workspace.windows.map[sibling].cursor == map[sibling].cursor

    window = opened.workspace.windows.map[source]
    {_, _, width, height} = Layout.compute(opened).window_layouts[source].content
    dims = {height, width, 3}
    assert HitTest.position(opened, buffer, window, 0, 0, 0, dims) == :miss
    assert HitTest.position(opened, buffer, window, 1, 0, 0, dims) == {:position, {0, 0}}

    send_keys_sync(ctx, "=")
    assert ^review = await_review(ctx, :diff)
    expanded = editor_state(ctx)
    assert Buffer.content(review) =~ "- first"
    same_source = Enum.find(review_models(expanded), &(&1.window_id == source))
    assert same_source.gutter.review_marks == selected.gutter.review_marks

    send_keys_sync(ctx, "]h")
    next = await_source_projection(ctx)
    next_source = Enum.find(review_models(next), &(&1.window_id == source))

    assert [%{text: "third", buf_line: 2}] =
             Enum.filter(next_source.rows, &(&1.row_type == :virtual_line))

    refute Buffer.content(review) =~ "- first"
    refute Map.has_key?(next_source.gutter.review_marks, ghost.row_id)

    # An edit between the captured projection and paint must not resurrect it.
    assert :ok = Buffer.move_to(buffer, {0, 0})
    assert :ok = Buffer.insert_text(buffer, "my line\n")
    snapshot = Buffer.render_snapshot(buffer, 0, 0)
    stale = BufferDecorations.compose_window(next, next.workspace.windows.map[source], snapshot)
    assert stale.virtual_texts == snapshot.decorations.virtual_texts
    assert stale.generated_row_backgrounds == snapshot.decorations.generated_row_backgrounds

    refreshed = await_source_projection(ctx)
    rebased = Enum.find(review_models(refreshed), &(&1.window_id == source))

    assert [%{text: "third", buf_line: 3}] =
             Enum.filter(rebased.rows, &(&1.row_type == :virtual_line))

    assert Buffer.content(buffer) == "my line\nFIRST\nsecond\nTHIRD"
  end

  test "explicitly reopening the selected hunk reveals it after the source scrolls away", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir, input_only: false)
    source = active_window_id(ctx)
    buffer = ctx.buffer
    tail = "\n" <> String.duplicate("body\n", 75) <> "last"
    assert :ok = Buffer.move_to(buffer, {2, 5})
    assert :ok = Buffer.insert_text(buffer, tail)
    assert :ok = Buffer.save(buffer)
    path = Buffer.file_path(buffer)
    change(buffer, @original <> String.replace_suffix(tail, "last", "LAST"), "tail")

    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    review_window = active_window_id(ctx)
    send_keys_sync(ctx, "<CR>gg")
    assert active_window_id(ctx) == source
    wait_until(ctx, &(&1.workspace.windows.map[source].viewport.top == 0))
    assert Buffer.cursor(buffer) == {0, 0}

    send_keys_sync(ctx, "<SPC>ar")
    assert ^review = await_review(ctx, :open)
    reopened = editor_state(ctx)
    assert reopened.workspace.windows.active == review_window
    assert reopened.workspace.windows.map[source].viewport.top > 0
    assert Buffer.cursor(buffer) == {0, 0}
    assert %{^source => %{path: ^path, ordinal: 1, total: 1}} = review_headers(reopened, [source])
  end

  test "a user edit relocates the selected offer without reopening or moving keyboard focus", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir)
    buffer = ctx.buffer
    change(buffer, "first\nsecond\nTHIRD", "change")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    {before, {^review, id, source}} = TaskReviewWorkflow.focused(editor_state(ctx))
    assert {{^buffer, unit}, path, {2, 0}, old_offer, _} = TaskReview.selected(before)

    assert :ok = Buffer.move_to(buffer, {0, 0})
    assert :ok = Buffer.insert_text(buffer, "my line\n")

    refreshed =
      wait_until(ctx, fn state ->
        # The generated buffer may already contain the refreshed text while
        # this editor state still describes the previous offer.
        case TaskReviewWorkflow.focused(state) do
          {model, {^review, ^id, ^source}} ->
            match?({_, _, _, offer, _} when offer != old_offer, TaskReview.selected(model))

          _ ->
            false
        end
      end)

    {after_edit, _} = TaskReviewWorkflow.focused(refreshed)
    assert {{^buffer, ^unit}, ^path, {3, 0}, new_offer, _} = TaskReview.selected(after_edit)
    refute old_offer == new_offer
    assert Buffer.content(review) =~ "L4:1 replaced"

    assert %{^source => %{path: ^path, ordinal: 1, total: 1}} =
             review_headers(refreshed, [source])

    assert :ok = Buffer.save(buffer)
    send_review_decision(ctx, "n")
    assert ^review = await_review(ctx, :decide)
    assert Buffer.content(review) =~ "1 file · +1 −1"
    assert File.read!(path) == "my line\nfirst\nsecond\nthird"

    send_keys_sync(ctx, "q")
    assert active_window_buffer(ctx) == buffer
    send_keys_sync(ctx, "<SPC>ar")
    reopened = await_review(ctx, :open)
    assert reopened != review
    assert Buffer.content(reopened) =~ "Rejected 1"
    assert Buffer.content(reopened) =~ "1 file · +1 −1"
  end

  test "Enter reveals nested decoration folds in both views without changing sibling window state",
       %{tmp_dir: dir} do
    ctx = start_conversation_editor(dir)
    buffer = ctx.buffer
    assert :ok = Buffer.move_to(buffer, {2, 5})
    assert :ok = Buffer.insert_text(buffer, "\nfourth\nfifth\nsixth")
    # Minga edits only a buffer with nothing unsaved.
    assert :ok = Buffer.save(buffer)
    split = send_keys_sync(ctx, "gg02l:vsplit<CR>")
    %Windows{active: source, map: map} = split.workspace.windows
    [sibling] = Map.keys(Map.delete(map, source))

    task = open_task(ctx, "Review these folds")
    task_change(ctx, task, "first\nsecond\nTHIRD\nfourth\nfifth\nsixth", "folds")
    review = open_conversation_review(ctx)
    assert Buffer.content(review) =~ "L3:1"

    folded = fold_ordinary_panes(ctx, [{source, 0, 2}, {sibling, 3, 4}])
    sibling_fold = folded.map[sibling].fold_map
    assert FoldMap.folded?(sibling_fold, 4)

    assert :ok =
             Buffer.batch_decorations(buffer, fn decs ->
               {_, decs} = Decorations.add_fold_region(decs, 0, 3)
               {_, decs} = Decorations.add_fold_region(decs, 2, 3)
               {_, decs} = Decorations.add_fold_region(decs, 4, 5)
               decs
             end)

    refute {2, :normal} in projected_rows(folded.map[sibling], buffer)

    jumped = send_keys_sync(ctx, "<CR>")
    assert {2, 0} = Buffer.cursor(buffer)
    assert %{active: ^source, map: windows} = jumped.workspace.windows
    assert %Window{content: {:buffer, ^buffer}, cursor: {2, 0}} = windows[source]

    assert %Window{content: {:buffer, ^buffer}, cursor: {0, 2}, fold_map: ^sibling_fold} =
             windows[sibling]

    assert {2, :normal} in projected_rows(windows[source], buffer)
    assert {2, :normal} in projected_rows(windows[sibling], buffer)

    assert [%{start_line: 4, end_line: 5}] =
             buffer |> Buffer.decorations() |> Decorations.closed_fold_regions()
  end

  test "a review source without an ordinary pane opens its exact buffer only while file-backed",
       %{tmp_dir: dir} do
    ctx = start_conversation_editor(dir)
    b = open_task(ctx, "Back to this draft")
    task_change(ctx, b, "first\nsecond\nTHIRD", "c")

    review = open_conversation_review(ctx)
    {_, {^review, review_window, source}} = TaskReviewWorkflow.focused(editor_state(ctx))
    other = start_supervised!({Buffer, content: "already open"})

    :sys.replace_state(ctx.editor, fn state ->
      {:ok, window} = Windows.fetch(state.workspace.windows, source)

      workspace =
        SessionState.replace_window(state.workspace, source, Window.show_buffer(window, other))

      %{state | workspace: workspace}
    end)

    path = Buffer.file_path(ctx.buffer)
    backup = Path.join(dir, "backup.ex")
    File.rename!(path, backup)
    File.mkdir!(path)
    assert :ok = Buffer.move_to(ctx.buffer, {0, 2})

    refused = send_keys_sync(ctx, "<CR>")
    assert refused.workspace.windows.active == review_window
    assert refused.workspace.windows.map[source].content == {:buffer, other}
    assert active_window_buffer(ctx) == review
    assert buffer_cursor(ctx) == {0, 2}
    assert NoticeWorkflow.message(refused) == "The review location is unavailable"

    File.rmdir!(path)
    File.rename!(backup, path)

    opened = send_keys_sync(ctx, "<CR>")

    assert opened.workspace.windows.active == source
    assert active_window_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {2, 0}
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, b.task)
    returned = send_keys_sync(ctx, "<SPC>av")
    assert Conversations.focused_id(returned) == b.task
    assert returned.workspace.agent_ui.panel.prompt_buffer == b.prompt
    assert Buffer.content(b.prompt) == "Back to this draft"
  end

  test "a pending row with a stale unit refuses before moving either focus or cursor",
       %{tmp_dir: dir} do
    ctx = start_conversation_editor(dir)
    b = open_task(ctx, "Still a draft")
    change(ctx.buffer, "first\nsecond\nTHIRD", "c", b.task)
    review = open_conversation_review(ctx)
    opened = editor_state(ctx)
    before = opened.workspace.windows
    {source, _} = Windows.find_by_buffer(before, ctx.buffer)
    path = Buffer.file_path(ctx.buffer)
    assert %{^source => %{path: ^path, ordinal: 1, total: 1}} = review_headers(opened, [source])

    # A snapshot edit can leave the original unit pending at a provenance anchor.
    # Reopening the same file retires that history while keeping its backing path.
    assert :ok = Buffer.open(ctx.buffer, Buffer.file_path(ctx.buffer))
    assert {[], nil, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, b.task)
    assert :ok = Buffer.move_to(ctx.buffer, {0, 2})
    # Use the displayed state before its asynchronous inventory refresh returns.
    selection = TaskReviewWorkflow.source_selection(opened.workspace)
    snapshot = Buffer.render_snapshot(ctx.buffer, 0, 1)
    assert TaskReviewWorkflow.source_header(selection, source, ctx.buffer, snapshot) == nil
    refused = TaskReviewWorkflow.jump(opened)
    assert refused.workspace.windows.tree == before.tree
    assert refused.workspace.windows.active == before.active

    for {id, window} <- before.map do
      assert %Window{
               content: content,
               viewport: viewport,
               cursor: cursor,
               fold_map: fold_map
             } = refused.workspace.windows.map[id]

      assert {content, viewport, cursor, fold_map} ==
               {window.content, window.viewport, window.cursor, window.fold_map}
    end

    assert active_window_buffer(ctx) == review
    assert buffer_cursor(ctx) == {0, 2}
    assert NoticeWorkflow.message(refused) == "The review location is unavailable"
    wait_until(ctx, fn _ -> Buffer.content(review) =~ "Nothing to review." end)
  end

  test "a missing conversation cannot use a newer conversation's source or draft", %{
    tmp_dir: dir
  } do
    ctx = start_conversation_editor(dir)
    a = open_task(ctx, "Not this draft")
    send_keys_sync(ctx, "<Esc><Esc>q")
    b = open_task(ctx, "The original draft")
    change(ctx.buffer, "first\nsecond\nTHIRD", "c", b.task)
    review = open_conversation_review(ctx)
    review_window = editor_state(ctx).workspace.windows.active
    :sys.replace_state(ctx.editor, &Conversations.close(&1, b.task))
    assert :ok = Buffer.move_to(ctx.buffer, {0, 2})

    refused = send_keys_sync(ctx, "<CR>")
    assert refused.workspace.windows.active == review_window
    assert active_window_buffer(ctx) == review
    assert buffer_cursor(ctx) == {0, 2}
    assert Buffer.content(a.prompt) == "Not this draft"
    assert NoticeWorkflow.message(refused) == "That task's conversation is no longer available"

    send_keys_sync(ctx, "q")
    assert active_window_buffer(ctx) == ctx.buffer
    assert Buffer.content(a.prompt) == "Not this draft"
  end

  test "Ex review lists its changes in the quickfix drawer, and the list survives closing it", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "b")
    send_keys_sync(ctx, ":Minga review<CR>")
    assert await_review(ctx, :open_with_quickfix) == ctx.buffer

    state = editor_state(ctx)
    assert MingaEditor.FocusOwner.derive(state).surface == :quickfix
    assert state.interaction.quickfix.origin == ":Minga review"
    assert MingaEditor.Quickfix.size(state.interaction.quickfix) == 2

    send_keys_sync(ctx, "q")
    refute MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :quickfix
    send_keys_sync(ctx, "]q]q")
    assert active_window_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {2, 0}
    send_keys_sync(ctx, "[q")
    assert buffer_cursor(ctx) == {0, 0}
    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nTHIRD"

    send_keys_sync(ctx, ":cdo normal x<CR>")
    assert Buffer.content(ctx.buffer) == "IRST\nsecond\nHIRD"
  end

  test "quickfix moves display and command ownership together across files", %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    path = Path.join(dir, "second.ex")
    File.write!(path, "different")
    other = start_supervised!({Buffer, file_path: path, events_registry: ctx.events_registry})

    :sys.replace_state(ctx.editor, fn state ->
      buffers = Buffers.add_background(state.workspace.buffers, other)
      %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}
    end)

    change(ctx.buffer, "FIRST\nsecond\nthird", "first-file")
    change(other, "DIFFERENT", "second-file")
    send_keys_sync(ctx, ":Minga review<CR>")
    _review = await_review(ctx, :open_with_quickfix)
    send_keys_sync(ctx, "q:cdo normal x<CR>")

    assert active_window_buffer(ctx) == other
    assert active_buffer(ctx) == other
    assert Buffer.content(ctx.buffer) == "IRST\nsecond\nthird"
    assert Buffer.content(other) == "IFFERENT"
  end

  test "quickfix Reject decides only listed units, even when another task edited the same line",
       %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "First\nsecond\nthird", "a")
    change(ctx.buffer, "FirsT\nsecond\nthird", "other", "independent")
    change(ctx.buffer, "FirsT\nsecond\nTHIRD", "b")

    send_keys_sync(ctx, ":Minga review<CR>")
    await_review(ctx, :open_with_quickfix)
    send_keys_sync(ctx, "q:cdo Minga reject<CR>")
    await_review(ctx, :decide)

    assert Buffer.content(ctx.buffer) == "firsT\nsecond\nthird"
    assert {[], nil, {0, 2, _}} = Buffer.task_review_entries(ctx.buffer, @task)
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, "independent")
  end

  test "closing the review invalidates a pending refresh even when focus returns to the same file",
       %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")

    other = add_background_review_buffer(ctx, dir)

    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    manual_tab = active_tab(editor_state(ctx)).id
    send_keys_sync(ctx, "<CR>")
    assert active_window_buffer(ctx) == ctx.buffer
    assert active_tab(editor_state(ctx)).id == manual_tab

    editor = ctx.editor
    :ok = :sys.suspend(other)

    {request, closed_tree} =
      try do
        send_keys_sync(ctx, "<SPC>ar<SPC>wh")
        assert_receive {:review_started, ^editor, request}
        assert active_window_buffer(ctx) == review
        closed = send_keys_sync(ctx, "q")
        {request, closed.workspace.windows.tree}
      after
        :ok = :sys.resume(other)
      end

    assert_receive {:review_finished, ^editor, ^request, :open}
    assert editor_state(ctx).workspace.windows.tree == closed_tree
    assert active_window_buffer(ctx) == ctx.buffer
    send_keys_sync(ctx, "<SPC>ar")
    reopened = await_review(ctx, :open)
    refute reopened == review
    assert Buffer.content(reopened) =~ "L1:1"
  end

  test "force-kill closes the review instead of discarding its dirty source file", %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    # Minga's change is on disk, so your unsaved edit is what force-kill must not discard.
    assert :ok = Buffer.move_to(ctx.buffer, {2, 5})
    assert :ok = Buffer.insert_text(ctx.buffer, "!")
    send_keys_sync(ctx, "<SPC>ar")
    await_review(ctx, :open)

    send_keys_sync(ctx, "<SPC>bX")
    assert active_window_buffer(ctx) == ctx.buffer
    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nthird!"
    assert Buffer.dirty?(ctx.buffer)
  end

  test "a Keep acknowledged outside the review updates the mounted tree", %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    refute Buffer.content(review) =~ "Passt."

    assert {:ok, target, _, 1} = Buffer.prepare_review(ctx.buffer, {:task, {:minga, @task}})
    assert :ok = Buffer.decide_review(ctx.buffer, target, :keep)

    assert ^review = await_review(ctx, :refresh)
    wait_until(ctx, fn _state -> Buffer.content(review) =~ "Kept 1 · Rejected 0" end)
    text = Buffer.content(review)
    path = Buffer.file_path(ctx.buffer)
    assert text =~ "✓ #{path}  kept"
    assert [_] = :binary.matches(text, "Passt.")
  end

  test "a late Keep retires its quickfix entry with the review pane closed", %{tmp_dir: dir} do
    ctx = start_review_editor(dir, input_only: false)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    send_keys_sync(ctx, ":Minga review<CR>")
    await_review(ctx, :open_with_quickfix)
    send_keys_sync(ctx, "qG")
    assert {2, _} = before = buffer_cursor(ctx)

    assert {:ok, target, _, 1} = Buffer.prepare_review(ctx.buffer, {:task, {:minga, @task}})
    assert :ok = Buffer.decide_review(ctx.buffer, target, :keep)
    assert await_review(ctx, :refresh) == ctx.buffer
    wait_until(ctx, &(Quickfix.entries(&1.interaction.quickfix) == []))

    send_keys_sync(ctx, "]q")
    wait_until_screen(ctx, fn -> screen_contains?(ctx, "The quickfix list is empty") end)
    assert buffer_cursor(ctx) == before
  end

  defp start_conversation_editor(dir, file_name \\ "review.ex") do
    path = Path.join(dir, file_name)
    File.write!(path, @original)
    options = start_supervised!({Options, name: nil})

    ctx =
      start_editor(@original,
        file_path: path,
        project_root: dir,
        shell: :traditional,
        options_server: options,
        capabilities: %Capabilities{frontend_type: :native_gui, semantic_ui: true},
        agent_provider_module: Minga.Test.StubProvider,
        agent_arrival_budget_ms: 4_000
      )

    observe_review_completions(ctx)
    ctx
  end

  defp open_task(ctx, draft) do
    send_keys_sync(ctx, "<SPC>anReview #{draft}<CR>")

    ready =
      wait_until(ctx, fn state ->
        session = Conversations.session(state)

        is_pid(session) and
          match?(
            %{
              connection: %{provider_phase: :running, target: %{session: ^session}},
              draft_save: %{target: {^session, _}, request: {:ready, _, _}}
            },
            state.workspace.agent_ui
          )
      end)

    session = Conversations.session(ready)
    prompt = ready.workspace.agent_ui.panel.prompt_buffer

    send_keys_sync(ctx, "i#{draft}")
    assert Buffer.content(prompt) == draft

    %{
      task: Conversations.focused_id(ready),
      prompt: prompt,
      session: session
    }
  end

  defp open_conversation_review(ctx) do
    send_gui_action(ctx, {:execute_command, "task_review"})
    review = await_review(ctx, :open)
    assert Buffer.buffer_name(review) == "*minga-review*"
    review
  end

  defp open_review_split(ctx, dir) do
    path = Path.join(dir, "review.ex")
    File.write!(path, @original)
    assert :ok = MingaEditor.open_file(ctx.editor, path)
    buffer = active_window_buffer(ctx)
    sibling = ctx.buffer
    split = send_keys_sync(ctx, ":vsplit<CR>")
    %Windows{active: source, map: map} = split.workspace.windows
    [other] = Map.keys(Map.delete(map, source))

    send_gui_action(ctx, {:focus_window, other, map[other].accessibility_generation})

    :sys.replace_state(ctx.editor, fn state ->
      buffers = Buffers.switch_to_pid(state.workspace.buffers, sibling)
      MingaEditor.BufferActivation.activate(state, buffers, notify_shell?: false)
    end)

    send_keys_sync(ctx, "2l")
    assert active_window_buffer(ctx) == sibling

    state = editor_state(ctx)
    generation = state.workspace.windows.map[source].accessibility_generation
    send_gui_action(ctx, {:focus_window, source, generation})
    assert active_window_buffer(ctx) == buffer
    {%{ctx | buffer: buffer}, source, other, sibling}
  end

  @spec review_headers(MingaEditor.State.t(), [Window.id()]) ::
          %{Window.id() => Minga.RenderModel.Window.review_source() | nil}
  defp review_headers(state, windows) do
    for model <- review_models(state), model.window_id in windows, into: %{} do
      {model.window_id, model.review_source}
    end
  end

  defp review_models(state) do
    state = RenderPipeline.compute_layout(state)
    {scrolls, input} = run_scroll_stage(state, Layout.get(state))
    {contents, _cursor, _input} = Content.build_content(input, scrolls)

    for %{models: models} <- contents, model <- models, do: model
  end

  defp fold_ordinary_panes(ctx, ranges) do
    state =
      :sys.replace_state(ctx.editor, fn state ->
        windows =
          Enum.reduce(ranges, state.workspace.windows, fn {window, first, last}, windows ->
            windows
            |> Windows.set_extension_fold_ranges(window, [FoldRange.new!(first, last)], [])
            |> Windows.fold_at(window, first, [])
          end)

        %{state | workspace: SessionState.set_windows(state.workspace, windows)}
      end)

    state.workspace.windows
  end

  defp projected_rows(window, buffer) do
    window.fold_map
    |> DisplayMap.compute(Buffer.decorations(buffer), 0, 20, Buffer.line_count(buffer))
    |> DisplayMap.to_visible_line_map()
  end

  defp task_change(ctx, task, text, step) do
    path = Buffer.file_path(ctx.buffer)
    before = Buffer.content(ctx.buffer)
    change(ctx.buffer, text, step, task.task)
    notify_task_file(ctx, task, path, before, text, step, "edit")
  end

  defp notify_task_file(ctx, task, path, before, text, step, tool) do
    %{connection: %{conversation: generation}} = Session.editor_snapshot(task.session)
    event = {:file_changed, generation, path, before, text, step, tool}
    send(ctx.editor, {:agent_event, task.session, event})
    editor_state(ctx)
  end

  defp active_tab(state), do: Runtime.active_tab(state.shell_runtime)

  defp start_review_editor(dir, opts \\ []) do
    path = Path.join(dir, "review.ex")
    File.write!(path, @original)
    opts = opts |> Keyword.put_new(:input_only, true) |> Keyword.put_new(:file_path, path)
    ctx = start_editor(@original, opts)
    connect_review(ctx)
    observe_review_completions(ctx)
    ctx
  end

  defp connect_review(ctx) do
    connection = %ConnectionSnapshot{
      target: ConnectionTarget.new(self(), @task, nil, make_ref()),
      credential_readiness: :configured,
      model_selection: nil,
      provider_phase: :running,
      operation: :idle,
      problem: nil
    }

    :sys.replace_state(ctx.editor, fn state ->
      ui = UIState.project_connection(state.workspace.agent_ui, connection)
      Workflow.install_agent_ui(state, ui)
    end)
  end

  defp add_background_review_buffer(ctx, dir, name \\ "background.ex") do
    path = Path.join(dir, name)
    File.write!(path, "background")

    other =
      start_supervised!({Buffer, file_path: path, events_registry: ctx.events_registry},
        id: {:background, path}
      )

    :sys.replace_state(ctx.editor, fn state ->
      buffers = Buffers.add_background(state.workspace.buffers, other)
      %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}
    end)

    other
  end

  defp review_pointer_target(ctx, review, label) do
    {_, {^review, window, _}} = TaskReviewWorkflow.focused(editor_state(ctx))
    {content, version} = Buffer.content_with_version(review)

    {line, text, byte} =
      content
      |> String.split("\n")
      |> Enum.with_index()
      |> Enum.find_value(fn {row, index} ->
        case :binary.match(row, label) do
          {start, _} -> {index, row, start}
          :nomatch -> nil
        end
      end)

    row_id = Row.stable_id(:normal, line)
    row = %Row{row_id: row_id, row_type: :normal, buf_line: line, text: text, spans: []}
    offsets = SourceOffsetMap.new(text, text, Decorations.new(), line)
    visual = VisualRow.new(row, offsets, 0, Unicode.display_width(text), 0)

    presentation =
      TextPresentation.new(window, review, version, :displayed, {:windowed, {visual}}, 1)

    utf16 = SourceOffsetMap.source_to_composed_utf16(offsets, byte, :start)

    assert {:ok, %TextTarget{} = target} =
             TextPresentation.resolve(presentation, 0, row_id, utf16)

    event =
      TextEvent.new(%{
        window_id: window,
        presentation_id: 1,
        row_index: 0,
        row_id: row_id,
        utf16_offset: utf16,
        button: :left,
        mods: 0,
        event_type: :press,
        click_count: 1,
        scroll_x: 0,
        scroll_y: 0
      })

    {event, target}
  end

  # HeadlessPort has no frontend interaction index, so dispatch through the same
  # mouse ingress once the retained semantic resolver has produced the target.
  defp click_review(ctx, {event, target}) do
    :sys.replace_state(ctx.editor, &Mouse.handle_text_event(&1, event, target))
  end

  defp semantic_review_target(ctx, command) do
    {id, _, _, view, _, _} = TaskReviewWorkflow.document(editor_state(ctx).workspace)

    {node, field} =
      Enum.find_value(view.nodes, fn node ->
        case Enum.find_index(node.fields, &(&1.action == {:command, command})) do
          nil -> nil
          index -> {node, index}
        end
      end)

    {id, view.generation, node.line, field, view.offer}
  end

  defp review_decision_action(ctx, key) do
    command =
      Map.fetch!(
        %{"y" => :task_review_keep, "n" => :task_review_reject, "Y" => :task_review_keep_all},
        key
      )

    {id, generation, _, _, offer} = semantic_review_target(ctx, command)
    {:task_review_action, id, generation, offer, {:decision, command}}
  end

  defp send_review_decision(ctx, key) do
    send(ctx.editor, {:minga_input, {:gui_action, review_decision_action(ctx, key)}})
    editor_state(ctx)
  end

  defp click_semantic_review(ctx, {id, generation, line, field, offer}) do
    :sys.replace_state(
      ctx.editor,
      &TaskReviewWorkflow.press(&1, id, generation, line, field, offer)
    )
  end

  defp change(buffer, text, step, task \\ @task) do
    path = Buffer.file_path(buffer)
    {before, version} = Buffer.content_with_version(buffer)
    expected = FileMutation.revision(before, version, {:buffer, path})

    assert {:ok, _receipt} =
             Buffer.conditional_mutate(
               buffer,
               expected,
               {:replace, text},
               {:buffer, path},
               {:minga, task, step}
             )
  end

  defp observe_review_completions(%{editor: editor}) do
    owner = self()

    observe = fn
      acc,
      {:in,
       {:effect_lifecycle,
        %Outcome{request: %{id: id, effect: %TaskReviewWorkflow{action: :open}}, value: :running}}},
      _state ->
        send(owner, {:review_started, editor, id})
        acc

      acc,
      {:in,
       {:effect_result, _,
        %Outcome{
          request: %{id: id, effect: %TaskReviewWorkflow{action: action}},
          value: {:completed, _}
        }}},
      _state ->
        action = if is_tuple(action), do: elem(action, 0), else: action
        send(owner, {:review_finished, editor, id, action})
        acc

      acc, _event, _state ->
        acc
    end

    assert :ok = :sys.install(editor, {observe, nil})
  end

  defp pause_deferred_review(ctx, action \\ :none) do
    owner = self()
    gate = make_ref()
    scheduler = editor_state(ctx).effect_scheduler
    source = %Minga.Events.BufferEvent{buffer: ctx.buffer, path: Buffer.file_path(ctx.buffer)}

    intercept = fn
      :key,
      {:in,
       {:minga_input,
        {:gui_action, {:task_review_action, _, _, _, {:decision, :task_review_keep}}}}},
      _name ->
        # Queue the history event before the decision worker can return.
        send(self(), {:minga_event, :buffer_review_changed, source})
        :decision

      :decision,
      {:in,
       {:effect_result, _,
        %Outcome{request: %{effect: %TaskReviewWorkflow{action: {:decide, _, _, _}}}}}},
      _name ->
        intervene_before_review_refresh(action)
        # This snapshot precedes the retry message that applying the decision enqueues.
        send(self(), {:system, {owner, gate}, :get_state})
        :refresh

      :refresh, {:in, {:retry_task_review_refresh, _tab}}, _name ->
        # Same sender as finalize: the scheduler must now report its lane idle.
        send(
          owner,
          {:review_before_refresh, gate,
           EffectScheduler.active_activity?(scheduler, :task_review)}
        )

        receive do
          {:continue_review_refresh, ^gate} -> :done
        after
          2_000 -> exit(:missing_review_refresh_release)
        end

      step, _event, _name ->
        step
    end

    assert :ok = :sys.install(ctx.editor, {intercept, :key})
    gate
  end

  defp intervene_before_review_refresh(:none), do: :ok

  defp intervene_before_review_refresh(:close),
    do: send(self(), {:minga_input, {:key_press, ?q, 0}})

  defp intervene_before_review_refresh(:change_target) do
    replace = fn state ->
      ui = state.workspace.agent_ui
      target = ConnectionTarget.new(self(), "another-task", nil, make_ref())

      Workflow.install_agent_ui(
        state,
        UIState.project_connection(ui, %{ui.connection | target: target})
      )
    end

    send(self(), {:system, {self(), make_ref()}, {:replace_state, replace}})
  end

  defp await_source_projection(ctx) do
    wait_until(ctx, fn state ->
      projection = TaskReviewWorkflow.source_projection(state.workspace)

      projection != nil and
        projection.version == Buffer.version(projection.buffer)
    end)
  end

  defp await_review(ctx, expected) do
    editor = ctx.editor

    assert_receive {:review_finished, ^editor, id, ^expected}

    case expected do
      :open ->
        assert_received({:review_started, ^editor, ^id})

        state =
          wait_until(ctx, fn state ->
            TaskReviewWorkflow.focused(state) != nil
          end)

        {_, {buffer, _, _}} = TaskReviewWorkflow.focused(state)
        buffer

      :open_with_quickfix ->
        wait_until(ctx, fn state ->
          MingaEditor.FocusOwner.derive(state).surface == :quickfix and
            match?({:task_review, _, _, _}, state.interaction.quickfix.source)
        end)

        active_window_buffer(ctx)

      _ ->
        active_window_buffer(ctx)
    end
  end
end
