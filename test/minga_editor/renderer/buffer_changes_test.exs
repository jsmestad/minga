defmodule MingaEditor.Renderer.BufferChangesTest do
  use ExUnit.Case, async: true

  alias MingaEditor.RenderPipeline.{Intent, TestHelpers, WindowIntent}
  alias MingaEditor.Renderer.{BufferChanges, RenderWindow, State, WindowCache}
  alias MingaEditor.Shell.Traditional.ClickRegions
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Windows
  alias MingaEditor.Window

  test "one changed buffer is consumed once and ordered deltas fan out to both resident windows" do
    buffer = start_supervised!({Minga.Buffer, content: "one\ntwo\nthree"})
    intent = intent(buffer, 0)

    {state, _input} = BufferChanges.prepare(State.new([]), intent)
    assert map_size(state.resident_windows) == 2
    assert state.resident_windows[1].hydration == :renderer_restart
    assert state.resident_windows[1].render_cache.hydration_reason == :renderer_restart

    :ok = Minga.Buffer.move_to(buffer, {1, 0})
    :ok = Minga.Buffer.insert_text(buffer, "changed ")
    version = Minga.Buffer.version(buffer)

    calls = trace_buffer_calls(buffer, fn -> BufferChanges.prepare(state, intent) end)
    {state, input} = calls.result

    assert Enum.count(calls.messages, &match?({:renderer_consume, _}, &1)) == 1
    refute Enum.any?(calls.messages, &match?(:version, &1))

    for id <- [1, 2] do
      assert RenderWindow.expected_buffer_version(input.windows.map[id]) == version
    end

    first_pending = state.resident_windows[1].render_cache.pending_edit_deltas
    second_pending = state.resident_windows[2].render_cache.pending_edit_deltas
    first_snapshot = state.resident_windows[1].render_cache.changed_snapshot
    second_snapshot = state.resident_windows[2].render_cache.changed_snapshot

    assert first_pending != []
    assert first_pending == second_pending
    assert first_snapshot == second_snapshot
    assert first_snapshot.lines == ["changed two"]
    refute Map.has_key?(Map.from_struct(first_snapshot), :document)
    assert {:ok, []} = Minga.Buffer.consume_edit_deltas(buffer, :renderer)
  end

  test "windowed build completion consumes pending edit and hydration inputs" do
    buffer = start_supervised!({Minga.Buffer, content: "one"})
    snapshot = Minga.Buffer.render_snapshot(buffer, 0, 1)
    delta = Minga.Buffer.EditDelta.insertion(0, {0, 0}, "o", {0, 1})

    cache = WindowCache.reset() |> WindowCache.apply_edit_deltas(buffer, [delta], snapshot)

    assert WindowCache.pending_edit_deltas(cache) == [delta]
    assert WindowCache.changed_snapshot(cache) == snapshot
    assert WindowCache.hydration_reason(cache) == :initial

    completed = WindowCache.complete_resident_build(cache, nil, nil)

    assert WindowCache.pending_edit_deltas(completed) == []
    assert WindowCache.changed_snapshot(completed) == nil
    assert WindowCache.hydration_reason(completed) == nil
  end

  test "a third uncommitted consume preserves a pending range shifted by structural edits" do
    buffer = start_supervised!({Minga.Buffer, content: "zero\none\ntwo\nthree\nfour"})
    intent = intent(buffer, 0)
    {state, _input} = BufferChanges.prepare(State.new([]), intent)

    :ok = Minga.Buffer.move_to(buffer, {3, 0})
    :ok = Minga.Buffer.insert_text(buffer, "X")
    {state, _input} = BufferChanges.prepare(state, intent)

    :ok = Minga.Buffer.move_to(buffer, {0, 0})
    :ok = Minga.Buffer.insert_text(buffer, "new\n")
    {state, _input} = BufferChanges.prepare(state, intent)

    :ok = Minga.Buffer.move_to(buffer, {0, 0})
    :ok = Minga.Buffer.insert_text(buffer, "Y")
    {state, _input} = BufferChanges.prepare(state, intent)

    first_snapshot = state.resident_windows[1].render_cache.changed_snapshot
    second_snapshot = state.resident_windows[2].render_cache.changed_snapshot

    assert first_snapshot == second_snapshot
    assert first_snapshot.first_line == 0
    assert first_snapshot.lines == ["Ynew", "zero"]
    assert [{4, _offset, ["Xthree"]}] = first_snapshot.extra_ranges
  end

  test "materialization does not reconstruct broad input" do
    buffer = start_supervised!({Minga.Buffer, content: "one"})
    intent = intent(buffer, 0)

    {_state, input} = BufferChanges.prepare(State.new([]), intent)

    assert Map.keys(Map.from_struct(input)) |> Enum.sort() ==
             [
               :caches,
               :composed_highlights,
               :edit_histories,
               :focus_tree,
               :font_registry,
               :frame_admission,
               :frame_seq,
               :intent,
               :layout,
               :message_store,
               :prompt,
               :windows,
               :workspace
             ]

    for field <- [
          :theme,
          :capabilities,
          :shell_state,
          :sidebar_registry,
          :highlighting,
          :semantic_tokens,
          :git_syncing,
          :terminal_viewport
        ] do
      refute Map.has_key?(Map.from_struct(input), field)
    end
  end

  test "window close, buffer replacement, and exact buffer DOWN share centralized cleanup" do
    first = start_supervised!({Minga.Buffer.Process, content: "first"}, id: :first_buffer)
    second = start_supervised!({Minga.Buffer.Process, content: "second"}, id: :second_buffer)
    {state, _} = BufferChanges.prepare(State.new([]), intent(first, 0))
    first_ref = state.observed_buffers.monitors[first]

    {state, _} = BufferChanges.prepare(state, intent(second, 0))
    refute Map.has_key?(state.observed_buffers.monitors, first)
    assert Map.has_key?(state.observed_buffers.monitors, second)

    assert Enum.all?(state.resident_windows, fn {_id, resident} ->
             resident.buffer == second and resident.hydration == :buffer_replacement and
               resident.render_cache.hydration_reason == :buffer_replacement
           end)

    # A stale DOWN for the replaced buffer cannot remove the new resident state.
    assert {stale, false} = State.drop_buffer_down(state, first_ref, first)
    assert stale == state

    second_ref = state.observed_buffers.monitors[second]
    assert {dropped, true} = State.drop_buffer_down(state, second_ref, second)
    assert dropped.resident_windows == %{}
    assert dropped.observed_buffers.monitors == %{}
  end

  test "a buffer's edit history lasts as long as the renderer observes the buffer" do
    first = start_supervised!({Minga.Buffer.Process, content: "first"}, id: :first_buffer)
    second = start_supervised!({Minga.Buffer.Process, content: "second"}, id: :second_buffer)
    {state, _} = BufferChanges.prepare(State.new([]), intent(first, 0))
    assert Map.has_key?(state.edit_histories, first)

    # A buffer the windows no longer show keeps no history.
    {state, _} = BufferChanges.prepare(state, intent(second, 0))
    assert Map.keys(state.edit_histories) == [second]

    # Nor does a buffer that went down.
    assert {dropped, true} =
             State.drop_buffer_down(state, state.observed_buffers.monitors[second], second)

    assert dropped.edit_histories == %{}
  end

  test "focused receipt excludes resident/cache stores and stays within a fixed small bound" do
    receipt = %MingaEditor.Renderer.RenderReceipt{
      layout: nil,
      focus_tree: nil,
      shell_id: :traditional,
      shell_identity: nil,
      click_regions: %ClickRegions{},
      frame_seq: 1,
      keyframe?: false,
      render_sent_at: 0
    }

    fields = Map.keys(Map.from_struct(receipt))
    refute :windows in fields
    refute :caches in fields
    refute :message_store in fields
    assert :erlang.external_size(receipt) < 2_000
  end

  test "intent boundary structs expose only explicitly reviewed fields" do
    buffer = start_supervised!({Minga.Buffer, content: "one"})
    bounded = intent(buffer, 0)
    binary = :erlang.term_to_binary(bounded)

    assert Map.keys(Map.from_struct(bounded.frame)) |> Enum.sort() ==
             [
               :act_menu,
               :backend,
               :capabilities,
               :cursor_animate,
               :diagnostics_drawer,
               :diff_views,
               :editing_model,
               :extension_surfaces,
               :face_override_registries,
               :focus_owner,
               :focus_tree,
               :force_keyframe?,
               :git_syncing,
               :gui_config_state,
               :highlighting,
               :home_tasks,
               :keymap_server,
               :last_input_seq,
               :layout,
               :line_spacing,
               :message_store,
               :notifications,
               :port_manager,
               :presentation_target,
               :semantic_token_revisions,
               :semantic_tokens,
               :shell,
               :shell_id,
               :shell_identity,
               :shell_state,
               :sidebar_registry,
               :status_bar_data,
               :tasks_drawer,
               :terminal_viewport,
               :theme
             ]

    assert Map.keys(Map.from_struct(bounded.workspace)) |> Enum.sort() ==
             [
               :agent_transcript,
               :agent_transcript_lines,
               :agent_ui,
               :buffers,
               :cmd_hover_link,
               :document_highlights,
               :editing,
               :file_identities,
               :file_tree,
               :keymap_scope,
               :last_search_pattern,
               :launchpad,
               :mouse,
               :peek_transcript,
               :search,
               :subagent_peek
             ]

    assert :erlang.external_size(bounded) < 100_000
    refute binary =~ "Minga.Buffer.Document"
    refute binary =~ "Minga.RenderModel.Window.Row"
    refute binary =~ "MingaEditor.Renderer.WindowCache"
    refute binary =~ "ResidentWindowState"
    refute binary =~ "ResidentStore"
    refute binary =~ "MingaEditor.RenderPipeline.Input"

    invalid_intent = :erlang.binary_to_term(:erlang.term_to_binary(%{windows: bounded.windows}))

    assert_raise FunctionClauseError, fn ->
      BufferChanges.prepare(State.new([]), invalid_intent)
    end

    window_intent_fields =
      ~w(accessibility_generation authoritative_scroll_seq content cursor fold_map fold_ranges horizontal_pan_ack popup_meta scroll_detach_cursor scroll_echo_anchor scroll_velocity viewport)a

    render_window_fields =
      [:id, :render_cache, :review_frame_rendered? | window_intent_fields] |> Enum.sort()

    assert Enum.all?(bounded.windows, fn {id, carrier} ->
             render_window = RenderWindow.materialize(id, carrier, WindowCache.reset())

             Map.keys(Map.from_struct(carrier)) |> Enum.sort() == window_intent_fields and
               Map.keys(Map.from_struct(render_window)) |> Enum.sort() == render_window_fields and
               :pinned not in Map.keys(Map.from_struct(render_window))
           end)

    assert_raise ArgumentError, fn -> struct!(WindowIntent, content: {:empty, :semantic}) end
    assert_raise ArgumentError, fn -> struct!(RenderWindow, id: 1) end
  end

  test "materialization preserves window intent values with resident renderer cache" do
    buffer = start_supervised!({Minga.Buffer, content: "one"})
    intent = intent(buffer, 0)
    {state, _input} = BufferChanges.prepare(State.new([]), intent)
    identity = Minga.RenderModel.Window.LineIdentity.new(1, 42)
    cache = WindowCache.put_lineage(state.resident_windows[1].render_cache, buffer, identity, 7)
    state = put_in(state.resident_windows[1].render_cache, cache)
    {_state, input} = BufferChanges.prepare(state, intent)
    carrier = Map.fetch!(intent.windows, 1)
    render_window = Map.fetch!(input.windows.map, 1)

    assert render_window.render_cache ==
             WindowCache.with_fetch_version(cache, state.resident_windows[1].last_version)

    assert WindowCache.line_identity(render_window.render_cache) == identity

    assert Map.take(Map.from_struct(render_window), Map.keys(Map.from_struct(carrier))) ==
             Map.from_struct(carrier)
  end

  defp trace_buffer_calls(buffer, fun) do
    :erlang.trace(buffer, true, [:receive, {:tracer, self()}])

    try do
      result = fun.()
      delivery_ref = :erlang.trace_delivered(buffer)
      assert_receive {:trace_delivered, ^buffer, ^delivery_ref}
      %{result: result, messages: drain_buffer_calls(buffer, [])}
    after
      :erlang.trace(buffer, false, [:receive])
    end
  end

  defp drain_buffer_calls(buffer, acc) do
    receive do
      {:trace, ^buffer, :receive, {:"$gen_call", _from, message}} ->
        drain_buffer_calls(buffer, [message | acc])

      {:trace, ^buffer, :receive, _message} ->
        drain_buffer_calls(buffer, acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp intent(buffer, version) do
    one = Window.new(1, buffer, 24, 80)
    two = Window.new(2, buffer, 24, 80)
    windows = %Windows{map: %{1 => one, 2 => two}, active: 1, tree: {:leaf, 1}, next_id: 3}

    TestHelpers.base_state()
    |> put_windows(windows, buffer)
    |> Intent.from_editor_state()
    |> Map.put(:buffer_versions, %{buffer => version})
  end

  defp put_windows(state, windows, buffer) do
    workspace = %{
      state.workspace
      | buffers: %Buffers{active: buffer, list: [buffer], active_index: 0},
        windows: windows
    }

    %{state | workspace: workspace}
  end
end
