defmodule MingaEditor.Shell.Traditional.OutputDrawerWorkflowTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.RenderModel.UI.OutputDrawer, as: View
  alias MingaEditor.Input.OutputDrawer, as: Input
  alias MingaEditor.MessageLog
  alias MingaEditor.PromptUI
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow, as: Drawer
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State
  alias MingaEditor.UI.Panel.MessageStore
  alias MingaEditor.UI.Prompt.OutputQuery

  test "follows the newest matching identity over the cap without selecting nonmatching rows" do
    state = Drawer.open(base_state(), :warnings)
    state = action(state, {:query, "KeEp"})
    state = MessageLog.append_to_store(state, "KEEP first", :warning)
    assert %{selected_id: 1, follow: true, offer: offer} = view(state)

    state =
      Enum.reduce(2..1000, state, fn _, acc ->
        MessageLog.append_to_store(acc, "keep only if warning", :info)
      end)

    state = MessageLog.append_to_store(state, "not matching", :error)
    assert %{offer: ^offer, selected_id: 0, first_retained_id: 2} = view(state)
    assert View.rows_since(view(state), 0) == []

    state = MessageLog.append_to_store(state, "keep newest", :warning)
    assert %{selected_id: 1002, first_retained_id: 3} = view(state)
    assert [%{id: 1002}] = View.rows_since(view(state), 1001)
  end

  test "pins keyboard selection independently of a scroll anchor and resumes by ID" do
    state =
      base_state()
      |> MessageLog.append_to_store("first", :warning)
      |> MessageLog.append_to_store("hidden debug", :debug)
      |> MessageLog.append_to_store("third", :error)
      |> Drawer.open(:messages)

    assert %{selected_id: 3, follow: true} = view(state)
    assert {:handled, pinned} = Input.handle_key(state, ?k, 0)
    assert %{selected_id: 1, follow: false} = view(pinned)

    scrolled = action(pinned, {:scrolled_away, 3, 1})
    assert %{anchor_id: 3, selected_id: 1, follow: false} = view(scrolled)

    newer = MessageLog.append_to_store(scrolled, "fourth", :info)
    assert %{selected_id: 1, follow: false} = view(newer)
    assert {:handled, next} = Input.handle_key(newer, 57_353, 0)
    assert %{anchor_id: 3, selected_id: 3, follow: false} = view(next)
    assert {:handled, tail} = Input.handle_key(next, ?G, 0)
    assert %{anchor_id: 0, selected_id: 4, follow: true, resume_generation: 1} = view(tail)
  end

  test "measured first row, not the selected row, survives Hold and visible selection" do
    state =
      base_state()
      |> MessageLog.append_to_store("first", :warning)
      |> MessageLog.append_to_store("second", :warning)
      |> MessageLog.append_to_store("third", :warning)
      |> Drawer.open(:warnings)
      |> action({:viewport, 1, 0})

    assert %{anchor_id: 0, selected_id: 3, follow: true} = view(state)
    assert {:handled, held} = Input.handle_key(state, ?H, 0)
    assert %{anchor_id: 1, selected_id: 3, follow: false} = view(held)
    assert {:handled, moved} = Input.handle_key(held, ?k, 0)
    assert %{anchor_id: 1, selected_id: 2, follow: false} = view(moved)
    assert %{anchor_id: 1, selected_id: 3} = moved |> action({:select, 3}) |> view()
    assert %{anchor_id: 2, selected_id: 2} = moved |> action({:viewport, 2, 0}) |> view()

    resumed = action(moved, :latest)
    assert action(resumed, {:viewport, 2, 0}) == resumed
  end

  test "clamps a filtered anchor to the next match, or the last match past the tail" do
    state =
      base_state()
      |> MessageLog.append_to_store("keep first", :warning)
      |> MessageLog.append_to_store("hidden", :warning)
      |> MessageLog.append_to_store("keep third", :warning)
      |> MessageLog.append_to_store("also hidden", :warning)
      |> Drawer.open(:warnings)
      |> action({:select, 1})

    for anchor <- [2, 4] do
      filtered = state |> action({:scrolled_away, anchor, 1}) |> action({:query, "keep"})
      assert %{anchor_id: 3, selected_id: 1, follow: false, resume_generation: 0} = view(filtered)
      assert %{anchor_id: 0, selected_id: 0} = filtered |> action({:query, "absent"}) |> view()
    end
  end

  test "rejects malformed, filtered and evicted targets and resets to the preset defaults" do
    state =
      base_state()
      |> MessageLog.append_to_store("Opened: /do/not/parse", :info)
      |> MessageLog.append_to_store("[LSP] an issue", :warning)
      |> Drawer.open(:warnings)

    assert action(state, {:visit, "/do/not/parse"}) == state
    assert action(state, {:select, 1}) == state
    assert action(state, {:toggle_level, 4}) == state
    assert action(state, {:toggle_subsystem, 8}) == state
    assert action(state, {:query, <<255>>}) == state
    assert action(state, {:move, :previous}) == state

    filtered = state |> action({:toggle_subsystem, 1}) |> action({:query, "issue"})
    assert %{selected_id: 0} = view(filtered)
    assert action(filtered, {:visit, 2}) == filtered

    assert %{selected_id: 2, level_mask: 12, subsystem_mask: 255, query: ""} =
             filtered |> action(:reset_filters) |> view()

    pinned = state |> action({:scrolled_away, 2, 1}) |> action({:select, 2})

    evicted =
      Enum.reduce(1..1000, pinned, fn _, acc ->
        MessageLog.append_to_store(acc, "new", :warning)
      end)

    assert %{first_retained_id: 3, anchor_id: 3, selected_id: 3, follow: false} = view(evicted)
    assert action(evicted, {:select, 2}) == evicted
    assert action(evicted, {:scrolled_away, 2, 1}) == evicted

    assert %{anchor_id: 3, scroll_sequence: 2} =
             evicted |> action({:scrolled_away, 2, 2}) |> view()

    assert action(evicted, {:visit, 2}) == evicted
  end

  test "submitting the output query requires the captured offer and stream" do
    state = base_state() |> Drawer.open(:warnings) |> action({:query, "old"})
    {offer, stream} = Drawer.target(state)
    prompt = Drawer.key(state, :open_query)

    assert {"Filter output: ", "old", _cursor} = PromptUI.render_data(prompt)
    prompt = PromptUI.insert_text(prompt, " query")
    assert {submitted, nil} = PromptUI.handle_key(prompt, 13, 0)
    assert %{query: "old query"} = view(submitted)

    reopened = Drawer.open(prompt, :messages)
    assert {next_offer, ^stream} = Drawer.target(reopened)
    assert next_offer != offer
    assert {rejected_offer, nil} = PromptUI.handle_key(reopened, 13, 0)
    assert %{query: ""} = view(rejected_offer)

    replaced_stream = %{prompt | render: %{prompt.render | message_store: MessageStore.new()}}
    assert {^offer, next_stream} = Drawer.target(replaced_stream)
    assert next_stream != stream
    assert {rejected_stream, nil} = PromptUI.handle_key(replaced_stream, 13, 0)
    assert %{query: "old"} = view(rejected_stream)
  end

  test "submitting an output query without a captured target leaves the query unchanged" do
    state = base_state() |> Drawer.open(:warnings) |> action({:query, "old"})

    for context <- [nil, %{}, %{target: :invalid}] do
      prompt = PromptUI.open(state, OutputQuery, default: "new", context: context)
      assert {submitted, nil} = PromptUI.handle_key(prompt, 13, 0)
      assert %{query: "old"} = view(submitted)
    end
  end

  @tag :tmp_dir
  test "two editors visit only their exact captured local source", %{tmp_dir: dir} do
    first_path = Path.join([dir, "one", "same.txt"])
    second_path = Path.join([dir, "two", "same.txt"])
    other_path = Path.join(dir, "active.txt")

    for path <- [first_path, second_path, other_path] do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, path)
    end

    first = start_editor("original one")
    second = start_editor("original two")
    assert :ok = MingaEditor.open_file(first.editor, first_path)
    assert :ok = MingaEditor.open_file(second.editor, second_path)

    assert :ok = MingaEditor.open_file(first.editor, other_path)
    show_messages(first)
    show_messages(second)

    one = editor_state(first)
    two = editor_state(second)
    assert {first_offer, first_stream} = Drawer.target(one)
    assert {second_offer, second_stream} = Drawer.target(two)
    assert first_offer != second_offer
    assert first_stream != second_stream

    assert %{id: id} = Enum.find(View.rows_since(view(one), 0), &(&1.text == "Opened: same.txt"))
    assert MessageStore.source(one.render.message_store, id) == first_path

    assert %{id: second_id} =
             Enum.find(View.rows_since(view(two), 0), &(&1.text == "Opened: same.txt"))

    assert MessageStore.source(two.render.message_store, second_id) == second_path

    assert Drawer.click(one, second_offer, second_stream, {:visit, id}) == one
    assert Drawer.click(one, first_offer, second_stream, {:visit, id}) == one
    assert Buffer.file_path(active_buffer(first)) == other_path
    assert Buffer.file_path(active_buffer(second)) == second_path

    send(
      first.editor,
      {:minga_input,
       {:gui_action, {:output_drawer_action, first_offer, first_stream, {:select, id}}}}
    )

    assert view(editor_state(first)).selected_id == id
    send(first.editor, {:minga_input, {:key_press, 13, 0}})
    assert Buffer.file_path(active_buffer(first)) == first_path
    assert view(editor_state(first)) == nil
    assert Drawer.target(editor_state(second)) == {second_offer, second_stream}
  end

  defp base_state, do: %State{workspace: %SessionState{}}

  defp show_messages(ctx),
    do: :ok = GenServer.call(ctx.editor, {:api_execute_command, :view_messages})

  defp action(state, action) do
    {offer, stream} = Drawer.target(state)
    Drawer.click(state, offer, stream, action)
  end

  defp view(state),
    do: ShellState.output_drawer(state.shell_runtime.state, state.render.message_store)
end
