defmodule MingaEditor.Journeys.TaskReviewTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Buffer.FileMutation
  alias Minga.Config.Options
  alias Minga.Core.{Decorations, Unicode}
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias Minga.Project.FileRef
  alias Minga.RenderModel.Window.Row
  alias MingaAgent.Session
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaEditor.Agent.TaskReview
  alias MingaEditor.Agent.UIState
  alias MingaEditor.DisplayMap
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.FoldMap
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Mouse
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.PromptUI
  alias MingaEditor.Quickfix
  alias MingaEditor.RenderModel.Window.{SourceOffsetMap, VisualRow}
  alias MingaEditor.Renderer.TextPresentation
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.{NoticeWorkflow, TaskReviewWorkflow, Workflow}
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{Tab, TabBar, Windows}
  alias MingaEditor.{Window, WorkspaceWorkflow}

  @task "task-review-journey"
  @original "first\nsecond\nthird"

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  test "the review opens once beside a split, previews, and confirms Keep all", %{tmp_dir: dir} do
    ctx = start_review_editor(dir, input_only: false)
    send_keys_sync(ctx, ":vsplit<CR>")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    assert Buffer.buffer_name(review) == "*minga-review*"
    assert Buffer.get_option(review, :line_numbers) == :none
    assert Buffer.get_option(ctx.buffer, :line_numbers) != :none
    assert Buffer.read_only?(review)
    assert Buffer.content(review) =~ "Task review"
    assert Buffer.content(review) =~ "No changes to review."

    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "b")
    send_keys_sync(ctx, "<SPC>ar")
    wait_until(ctx, fn _state -> Buffer.content(review) =~ "L3:1  THIRD" end)
    assert ^review = await_review(ctx, :open)
    assert Buffer.content(review) =~ "L1:1  FIRST"
    assert Buffer.content(review) =~ "L3:1  THIRD"
    assert Buffer.content(review) =~ "Change 1 of 2 · 1 file"
    assert Buffer.content(review) =~ "Selected: review.ex"
    refute Buffer.content(review) =~ "Starting"

    send_keys_sync(ctx, "]h=")
    assert ^review = await_review(ctx, :diff)
    assert Buffer.content(review) =~ "- third"
    assert Buffer.content(review) =~ "+ THIRD"
    refute Buffer.content(review) =~ "+ FIRST"
    send_keys_sync(ctx, "=")
    refute Buffer.content(review) =~ "+ THIRD"

    send_keys_sync(ctx, "/n<Esc>")
    assert {[_first, _last], _, {0, 0}} = Buffer.task_review_entries(ctx.buffer, @task)

    send_keys_sync(ctx, "Yn")
    assert Buffer.content(review) =~ "L3:1  THIRD"
    refute Buffer.content(review) =~ "Passt."

    send_keys_sync(ctx, "Yy")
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

  test "pointer actions select and decide only the change from the painted review", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "b")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)

    old_reject = review_pointer_target(ctx, review, "n Reject")
    third = review_pointer_target(ctx, review, "L3:1")
    assert Minga.Editing.in_leader?(send_keys_sync(ctx, "<SPC>"))
    click_review(ctx, third)
    selected = editor_state(ctx)
    refute Minga.Editing.in_leader?(selected)
    assert {model, _pane} = TaskReviewWorkflow.focused(selected)
    assert {_, _, {2, 0}, _, _} = TaskReview.selected(model)

    click_review(ctx, old_reject)
    assert {[_first, _third], _, {0, 0}} = Buffer.task_review_entries(ctx.buffer, @task)

    last = review_pointer_target(ctx, review, "Keep all", byte_size("Keep all") - 1)
    blank = review_pointer_target(ctx, review, "Keep all", byte_size("Keep all"))
    assert {_, %TextTarget{painted_source?: true} = last_target} = last
    assert {_, %TextTarget{painted_source?: false} = blank_target} = blank
    assert TextTarget.position(last_target) == TextTarget.position(blank_target)

    click_review(ctx, blank)
    refute PromptUI.open?(editor_state(ctx))
    click_review(ctx, last)
    assert PromptUI.open?(editor_state(ctx))
    send_keys_sync(ctx, "n")
    assert {[_first, _third], _, {0, 0}} = Buffer.task_review_entries(ctx.buffer, @task)

    click_review(ctx, review_pointer_target(ctx, review, "n Reject"))
    assert ^review = await_review(ctx, :decide)
    assert ^review = await_review(ctx, :refresh)
    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nthird"
    assert {[_first], _, {0, 1}} = Buffer.task_review_entries(ctx.buffer, @task)

    click_review(ctx, review_pointer_target(ctx, review, "↩"))
    assert active_window_buffer(ctx) == ctx.buffer
    assert Buffer.cursor(ctx.buffer) == {0, 0}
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
    close = review_pointer_target(ctx, review, "Close")
    monitor = Process.monitor(review)

    send_keys_sync(ctx, "<SPC>wli")
    assert active_window_buffer(ctx) == ctx.buffer
    assert editor_mode(ctx) == :insert
    click_review(ctx, close)
    assert editor_mode(ctx) == :normal
    assert active_window_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {1, 0}
    assert buffer_content(ctx) == edited
    assert_receive {:DOWN, ^monitor, :process, ^review, :shutdown}
  end

  test "a stale painted Reject cannot exit Insert or decide a replacement", %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "old")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    old_hit = review_pointer_target(ctx, review, "n Reject")
    old_text = Buffer.content(review)

    send_keys_sync(ctx, "n")
    assert ^review = await_review(ctx, :decide)
    assert ^review = await_review(ctx, :refresh)
    assert Buffer.content(ctx.buffer) == @original

    change(ctx.buffer, "FIRST\nsecond\nthird", "replacement")
    send_keys_sync(ctx, "<SPC>ar")
    assert ^review = await_review(ctx, :open)
    refute Buffer.content(review) =~ "Passt."
    assert Buffer.content(review) =~ "L1:1  FIRST"
    assert old_text =~ "L1:1  FIRST"

    keep = review_pointer_target(ctx, review, "y Keep")
    send_keys_sync(ctx, "<SPC>wli")
    assert active_window_buffer(ctx) == ctx.buffer
    assert editor_mode(ctx) == :insert
    click_review(ctx, old_hit)
    assert editor_mode(ctx) == :insert
    assert active_window_buffer(ctx) == ctx.buffer
    # A fresh Keep must win; a stale Reject accepted first would occupy the decision slot
    # or already have removed the replacement from disk and retired its attribution.
    click_review(ctx, keep)
    assert editor_mode(ctx) == :normal
    assert ^review = await_review(ctx, :decide)
    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nthird"
    assert {[], nil, {1, 1}} = Buffer.task_review_entries(ctx.buffer, @task)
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
      assert Buffer.content(review) =~ "Selected: review.txt"

      send_keys_sync(ctx, "=")
      assert ^review = await_review(ctx, :diff)
      assert Buffer.content(review) =~ "- gamma; user"
      assert Buffer.content(review) =~ "+ GAMMA; user"
      send_keys_sync(ctx, "<CR>")
      assert active_window_buffer(ctx) == ctx.buffer
      assert buffer_cursor(ctx) == {2, 0}

      send_keys_sync(ctx, "<SPC>ar")
      assert ^review = await_review(ctx, :open)
      send_keys_sync(ctx, unquote(key))
      assert ^review = await_review(ctx, :decide)
      assert File.read!(path) == "alpha\nbeta\n#{unquote(expected)}; user\n"
      assert {[], nil, _} = Buffer.task_review_entries(ctx.buffer, @task)
      send_keys_sync(ctx, "q")
      assert active_window_buffer(ctx) == ctx.buffer
      assert buffer_cursor(ctx) == {2, 0}
    end
  end

  test "Close still dismisses the mounted review after its connection changes", %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    reject = review_pointer_target(ctx, review, "Reject")
    close = review_pointer_target(ctx, review, "Close")

    connect_review(ctx)
    click_review(ctx, reject)
    assert active_window_buffer(ctx) == review
    assert {[_first], _, {0, 0}} = Buffer.task_review_entries(ctx.buffer, @task)

    monitor = Process.monitor(review)
    click_review(ctx, close)
    assert active_window_buffer(ctx) == ctx.buffer
    assert_receive {:DOWN, ^monitor, :process, ^review, :shutdown}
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

    assert Decorations.generated_row_background(dark, 0) !=
             Decorations.generated_row_background(light, 0)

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
    {ctx, ordinary, source_window, sibling_window, sibling, tree} = open_review_split(ctx, dir)
    a = open_task(ctx, "Draft A")
    send_keys_sync(ctx, "<Esc><SPC>av")
    b = open_task(ctx, "Draft B, unsent")
    refute a.id == b.id
    edited = task_change(ctx, b, "first\nsecond\nTHIRD", "c")
    tabs = Runtime.traditional_tab_bar(edited.shell_runtime)
    assert %Tab{group_id: 0} = TabBar.get(tabs, ordinary)

    assert Enum.any?(
             TabBar.get_workspace(tabs, b.group_id).files,
             &match?(%FileRef{relative_path: "review.ex"}, &1)
           )

    review = open_conversation_review(ctx)
    assert %Tab{kind: :file, group_id: group} = active_tab(editor_state(ctx))
    assert group == b.group_id
    assert Buffer.content(review) =~ "L3:1"

    send_keys_sync(ctx, "<SPC>ar")
    assert ^review = await_review(ctx, :open)
    assert :ok = Buffer.move_to(ctx.buffer, {0, 0})
    assert :ok = Buffer.insert_text(ctx.buffer, "new first line\n")
    assert Buffer.content(review) =~ "L3:1"

    folded = fold_ordinary_panes(ctx, ordinary, [{source_window, 0, 3}, {sibling_window, 0, 2}])
    assert FoldMap.folded?(folded.map[source_window].fold_map, 3)
    sibling_fold = folded.map[sibling_window].fold_map
    assert FoldMap.folded?(sibling_fold, 1)

    jumped = send_keys_sync(ctx, "<CR>")
    assert %Tab{id: ^ordinary, kind: :file, group_id: 0} = active_tab(jumped)
    assert jumped.workspace.keymap_scope == :editor
    assert active_window_buffer(ctx) == ctx.buffer
    assert active_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {3, 0}
    assert %{active: ^source_window, tree: ^tree, map: windows} = jumped.workspace.windows
    assert %Window{cursor: {3, 0}, fold_map: source_fold} = windows[source_window]
    refute FoldMap.folded?(source_fold, 3)

    assert %Window{content: {:buffer, ^sibling}, cursor: {0, 2}, fold_map: ^sibling_fold} =
             windows[sibling_window]

    assert Buffer.content(sibling) == @original
    assert Buffer.content(ctx.buffer) == "new first line\nfirst\nsecond\nTHIRD"
    assert Buffer.dirty?(ctx.buffer)
    assert {[_], _, {0, 0}} = Buffer.task_review_entries(ctx.buffer, b.task)

    returned = send_keys_sync(ctx, "<SPC>av")
    assert active_tab(returned).id == b.id
    assert returned.workspace.agent_ui.panel.prompt_buffer == b.prompt
    assert Buffer.content(b.prompt) == "Draft B, unsent"
    assert Buffer.content(a.prompt) == "Draft A"
    refute Enum.any?(Session.messages(b.session), &match?({:user, _}, &1))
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
    ordinary = active_tab(split).id
    %Windows{active: source, tree: tree, map: map} = split.workspace.windows
    [sibling] = Map.keys(Map.delete(map, source))

    task = open_task(ctx, "Review these folds")
    task_change(ctx, task, "first\nsecond\nTHIRD\nfourth\nfifth\nsixth", "folds")
    review = open_conversation_review(ctx)
    assert Buffer.content(review) =~ "L3:1"

    folded = fold_ordinary_panes(ctx, ordinary, [{source, 0, 2}, {sibling, 3, 4}])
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
    assert %Tab{id: ^ordinary, group_id: 0} = active_tab(jumped)
    assert {2, 0} = Buffer.cursor(buffer)
    assert %{active: ^source, tree: ^tree, map: windows} = jumped.workspace.windows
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
    ordinary = active_tab(editor_state(ctx)).id
    b = open_task(ctx, "Back to this draft")
    edited = task_change(ctx, b, "first\nsecond\nTHIRD", "c")
    tabs = Runtime.traditional_tab_bar(edited.shell_runtime)
    assert %Tab{group_id: group} = TabBar.get(tabs, ordinary)
    assert group == b.group_id

    review = open_conversation_review(ctx)
    before = active_tab(editor_state(ctx))

    path = Buffer.file_path(ctx.buffer)
    backup = Path.join(dir, "backup.ex")
    File.rename!(path, backup)
    File.mkdir!(path)
    assert :ok = Buffer.move_to(ctx.buffer, {0, 2})

    refused = send_keys_sync(ctx, "<CR>")
    assert active_tab(refused).id == before.id
    assert active_window_buffer(ctx) == review
    assert buffer_cursor(ctx) == {0, 2}
    assert NoticeWorkflow.message(refused) == "The review location is unavailable"

    File.rmdir!(path)
    File.rename!(backup, path)

    opened = send_keys_sync(ctx, "<CR>")

    assert %Tab{
             id: file_tab,
             kind: :file,
             group_id: 0,
             payload: %Tab.File{conversation_return: {_, _, _} = receipt}
           } = active_tab(opened)

    assert map_size(opened.workspace.windows.map) == 1
    assert active_window_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {2, 0}
    assert {[_], _, {0, 0}} = Buffer.task_review_entries(ctx.buffer, b.task)
    assert active_tab(send_keys_sync(ctx, "<SPC>av")).id == b.id

    edited_again = task_change(ctx, b, "first\nSECOND\nTHIRD", "next")
    tabs = Runtime.traditional_tab_bar(edited_again.shell_runtime)

    assert %Tab{group_id: 0, payload: %Tab.File{conversation_return: ^receipt}} =
             TabBar.get(tabs, file_tab)

    assert active_tab(send_keys_sync(ctx, "<Esc><SPC>av")).id == file_tab
    returned = send_keys_sync(ctx, "<SPC>av")
    assert active_tab(returned).id == b.id
    assert returned.workspace.agent_ui.panel.prompt_buffer == b.prompt
    assert Buffer.content(b.prompt) == "Back to this draft"
  end

  test "a pending row with a stale unit refuses before moving either focus or cursor",
       %{tmp_dir: dir} do
    ctx = start_conversation_editor(dir)
    b = open_task(ctx, "Still a draft")
    change(ctx.buffer, "first\nsecond\nTHIRD", "c", b.task)
    review = open_conversation_review(ctx)
    before = active_tab(editor_state(ctx))

    # A snapshot edit can leave the original unit pending at a provenance anchor.
    # Reopening the same file retires that history while keeping its backing path.
    assert :ok = Buffer.open(ctx.buffer, Buffer.file_path(ctx.buffer))
    assert {[], nil, {0, 0}} = Buffer.task_review_entries(ctx.buffer, b.task)
    assert :ok = Buffer.move_to(ctx.buffer, {0, 2})
    assert Buffer.content(review) =~ "L3:1"

    refused = send_keys_sync(ctx, "<CR>")
    assert active_tab(refused).id == before.id
    assert active_window_buffer(ctx) == review
    assert buffer_cursor(ctx) == {0, 2}
    assert NoticeWorkflow.message(refused) == "The review location is unavailable"
  end

  test "a missing conversation is not substituted, and closing clears its review origin", %{
    tmp_dir: dir
  } do
    ctx = start_conversation_editor(dir)
    a = open_task(ctx, "Not this draft")
    send_keys_sync(ctx, "<Esc><SPC>av")
    b = open_task(ctx, "The original draft")
    change(ctx.buffer, "first\nsecond\nTHIRD", "c", b.task)
    review = open_conversation_review(ctx)
    before = active_tab(editor_state(ctx))
    drop_inactive_tab(ctx, b.id)
    assert :ok = Buffer.move_to(ctx.buffer, {0, 2})

    refused = send_keys_sync(ctx, "<CR>")
    assert active_tab(refused).id == before.id
    assert active_window_buffer(ctx) == review
    assert buffer_cursor(ctx) == {0, 2}
    assert Buffer.content(a.prompt) == "Not this draft"
    assert NoticeWorkflow.message(refused) == "That task's conversation is no longer available"

    send_keys_sync(ctx, "q<SPC>ar")
    manual_review = await_review(ctx, :open)
    refute manual_review == review
    assert Buffer.content(manual_review) =~ "L3:1"
    jumped = send_keys_sync(ctx, "<CR>")
    assert active_tab(jumped).id == before.id
    assert active_window_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {2, 0}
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
    assert {[], nil, {0, 2}} = Buffer.task_review_entries(ctx.buffer, @task)
    assert {[_], _, {0, 0}} = Buffer.task_review_entries(ctx.buffer, "independent")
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
    wait_until(ctx, fn _state -> Buffer.content(review) =~ "Kept\n  review.ex · 1 change" end)
    text = Buffer.content(review)
    assert text =~ "Kept\n  review.ex · 1 change"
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
    send_keys_sync(ctx, "<SPC>aSn")

    ready =
      wait_until(ctx, fn state ->
        session = Runtime.active_session(state.shell_runtime)

        is_pid(session) and
          match?(
            %{
              connection: %{provider_phase: :running, target: %{session: ^session}},
              draft_save: %{target: {^session, _}, request: {:ready, _, _}}
            },
            state.workspace.agent_ui
          )
      end)

    session = Runtime.active_session(ready.shell_runtime)
    %Tab{kind: :agent, id: id, group_id: group_id} = active_tab(ready)
    prompt = ready.workspace.agent_ui.panel.prompt_buffer

    send_keys_sync(ctx, draft)
    assert Buffer.content(prompt) == draft

    %{
      id: id,
      group_id: group_id,
      prompt: prompt,
      task: Session.session_id(session),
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
    %Windows{active: source, tree: tree, map: map} = split.workspace.windows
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
    state = editor_state(ctx)

    assert %Tab{id: id, payload: %Tab.File{file_ref: %FileRef{relative_path: "review.ex"}}} =
             active_tab(state)

    assert id == active_tab(split).id
    assert active_window_buffer(ctx) == buffer
    {%{ctx | buffer: buffer}, id, source, other, sibling, tree}
  end

  defp fold_ordinary_panes(ctx, tab, ranges) do
    state =
      :sys.replace_state(ctx.editor, fn state ->
        tabs = Runtime.traditional_tab_bar(state.shell_runtime)
        context = Tab.Context.to_workspace_map(TabBar.get(tabs, tab).context)

        windows =
          Enum.reduce(ranges, context.windows, fn {window, first, last}, windows ->
            windows
            |> Windows.set_extension_fold_ranges(window, [FoldRange.new!(first, last)], [])
            |> Windows.fold_at(window, first, [])
          end)

        WorkspaceWorkflow.install_tab_bar(
          state,
          TabBar.update_context(tabs, tab, %{context | windows: windows})
        )
      end)

    tabs = Runtime.traditional_tab_bar(state.shell_runtime)
    TabBar.get(tabs, tab).context.windows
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
    %{connection: %{conversation: generation}} = Session.editor_snapshot(task.session)
    event = {:file_changed, generation, path, before, text, step, "edit"}
    send(ctx.editor, {:agent_event, task.session, event})
    editor_state(ctx)
  end

  defp drop_inactive_tab(ctx, tab_id) do
    :sys.replace_state(ctx.editor, fn state ->
      tabs = Runtime.traditional_tab_bar(state.shell_runtime)
      refute tabs.active_id == tab_id
      {:ok, tabs} = TabBar.remove(tabs, tab_id)
      WorkspaceWorkflow.install_tab_bar(state, tabs)
    end)
  end

  defp active_tab(state), do: Runtime.active_tab(state.shell_runtime)

  defp start_review_editor(dir, opts \\ []) do
    path = Path.join(dir, "review.ex")
    File.write!(path, @original)
    ctx = start_editor(@original, Keyword.put_new(opts, :input_only, true) ++ [file_path: path])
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

  defp add_background_review_buffer(ctx, dir) do
    path = Path.join(dir, "background.ex")
    File.write!(path, "background")
    other = start_supervised!({Buffer, file_path: path, events_registry: ctx.events_registry})

    :sys.replace_state(ctx.editor, fn state ->
      buffers = Buffers.add_background(state.workspace.buffers, other)
      %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}
    end)

    other
  end

  defp review_pointer_target(ctx, review, label, offset \\ 0) do
    {_, {^review, window, _}} = TaskReviewWorkflow.focused(editor_state(ctx))
    {content, version} = Buffer.content_with_version(review)

    {line, text, byte} =
      content
      |> String.split("\n")
      |> Enum.with_index()
      |> Enum.find_value(fn {row, index} ->
        case :binary.match(row, label) do
          {start, _} -> {index, row, start + offset}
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
