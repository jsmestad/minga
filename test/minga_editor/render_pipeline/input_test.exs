defmodule MingaEditor.RenderPipeline.InputTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Test.EffectProbe
  alias Minga.RenderModel.UI.OutputDrawer
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Handlers.RenderHandler
  alias MingaEditor.Renderer.BufferChanges
  alias MingaEditor.Renderer.RenderReceipt
  alias MingaEditor.Renderer.WindowObservation
  alias MingaEditor.Renderer.State, as: RendererState
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.FocusTree.Node, as: FocusNode
  alias MingaEditor.RenderPipeline.Chrome
  alias MingaEditor.RenderModel.UI.Builder, as: UIBuilder
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Shell.Entry
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ClickRegions
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Render, as: RenderState
  alias MingaEditor.State.LSP, as: LSPState

  setup do
    state = TestHelpers.base_state()
    %{state: state}
  end

  defp materialized_window(input, id) do
    Map.fetch!(input.windows.map, id)
  end

  describe "strict render input materialization" do
    test "preserves accepted intent identity through renderer materialization", %{state: state} do
      intent = Intent.from_editor_state(state, 7)
      {_renderer, input} = BufferChanges.prepare(RendererState.new([]), intent)

      assert input.intent == intent
      assert input.workspace == intent.workspace
      assert input.windows.active == intent.window_layout.active

      assert Enum.all?(input.windows.map, fn {id, window} ->
               match?(%MingaEditor.Renderer.RenderWindow{}, window) and
                 match?(%MingaEditor.RenderPipeline.WindowIntent{}, intent.windows[id])
             end)
    end

    test "exposes nested render input fields and rejects invalid render models", %{state: state} do
      input = Input.from_editor_state(state)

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

      invalid = put_in(input.intent.frame.editing_model, :emacs)
      assert_raise ArgumentError, fn -> MingaEditor.Input.editing_dispatch_handler(invalid) end
    end

    test "workspace intent preserves reviewed workspace fields without windows", %{state: state} do
      intent = Intent.from_editor_state(state)

      assert intent.workspace.launchpad == state.workspace.launchpad
      assert intent.workspace.cmd_hover_link == state.workspace.hover_observation.link
      assert intent.workspace.document_highlights == state.workspace.document_highlights
      assert intent.workspace.mouse == state.workspace.mouse
      assert intent.workspace.search.active == false
      assert intent.workspace.search.match_count == 0
      refute Map.has_key?(Map.from_struct(intent.workspace.search), :gui_search)
      assert intent.workspace.keymap_scope == state.workspace.keymap_scope
      refute Map.has_key?(Map.from_struct(intent.workspace), :windows)

      invalid_workspace = :erlang.binary_to_term(:erlang.term_to_binary(%{}))

      assert_raise FunctionClauseError, fn ->
        MingaEditor.RenderPipeline.WorkspaceIntent.from_workspace(
          invalid_workspace,
          intent.workspace.search
        )
      end
    end

    test "editor state no longer owns the font registry", %{state: state} do
      refute Map.has_key?(Map.from_struct(state), :font_registry)
    end

    test "snapshots Git syncing as nested frame data without carrying the scheduler process", %{
      state: state
    } do
      intent = Intent.from_editor_state(state)
      refute intent.frame.git_syncing

      idle_scheduler = start_scheduler()
      idle_intent = Intent.from_editor_state(%{state | effect_scheduler: idle_scheduler})
      refute idle_intent.frame.git_syncing

      %{scheduler: scheduler, worker: worker, request: request} = start_git_syncing_activity()
      active_state = %{state | effect_scheduler: scheduler}
      active_intent = Intent.from_editor_state(active_state)
      assert active_intent.frame.git_syncing

      {_renderer, input} = BufferChanges.prepare(RendererState.new([]), active_intent)
      ctx = Context.from_input(input)
      assert input.intent.frame.git_syncing
      assert ctx.intent.frame.git_syncing
      assert ctx.intent == active_intent
      refute Map.has_key?(Map.from_struct(active_intent.frame), :effect_scheduler)
      refute Map.has_key?(Map.from_struct(input), :effect_scheduler)
      refute Map.has_key?(Map.from_struct(ctx), :effect_scheduler)

      send(worker, {:release_effect, :git_syncing})
      assert_receive {:effect_result, ^scheduler, %Outcome{request: %{id: request_id}} = outcome}
      assert request_id == request.id
      assert :ok = EffectScheduler.claim(scheduler, outcome)
      assert :ok = EffectScheduler.finalize(scheduler, outcome)

      refute Intent.from_editor_state(active_state).frame.git_syncing
    end

    test "with_font_registry/2 attaches renderer-owned registry", %{state: state} do
      input = Input.from_editor_state(state)

      {_id, registry, true} =
        MingaEditor.UI.FontRegistry.get_or_register(input.font_registry, "Fira Code")

      assert Input.with_font_registry(input, registry).font_registry == registry
    end
  end

  describe "frame-local renderer transitions" do
    test "records a renderer working window without passing it through State.Windows", %{
      state: state
    } do
      input = Input.from_editor_state(state)
      id = state.workspace.windows.active
      render_window = materialized_window(input, id)

      result = Input.record_render_window(input, id, render_window)

      assert result.windows.map[id] == render_window
      assert result.windows.tree == input.windows.tree
      assert result.intent == input.intent
    end

    test "records agent scroll metrics in the frame-local workspace", %{state: state} do
      input = Input.from_editor_state(state)

      result = Input.record_agent_scroll_metrics(input, 40, 10)

      assert result.workspace.agent_ui ==
               MingaEditor.Agent.UIState.record_scroll_metrics(input.workspace.agent_ui, 40, 10)
    end
  end

  describe "EditorState.reset_frontend_render_state/1" do
    test "fences pre-reset receipts without discarding message history", %{state: state} do
      render = RenderState.append_message(state.render, "first", :info, :editor, nil)
      state = %{state | render: render}

      {correlation, revision} =
        MingaEditor.State.RenderCorrelation.submit(state.render.render_correlation)

      state = %{
        state
        | render: MingaEditor.State.Render.accept_correlation(state.render, correlation)
      }

      result = EditorState.reset_frontend_render_state(state)

      assert result.render.message_store == state.render.message_store
      assert result.render.render_correlation.keyframe_pending?

      assert MingaEditor.State.RenderCorrelation.classify_receipt(
               result.render.render_correlation,
               revision,
               1
             ) == {:stale, :superseded_intent}

      assert result.workspace == state.workspace
    end
  end

  describe "cache-free render intent" do
    test "contains only semantic window carriers", %{state: state} do
      intent = Intent.from_editor_state(state, 7)

      assert intent.revision == 7
      assert intent.frame.highlighting == state.parser.highlighting
      assert intent.frame.semantic_tokens == state.lsp.semantic_tokens

      assert Enum.all?(intent.windows, fn {_id, window} ->
               match?(%MingaEditor.RenderPipeline.WindowIntent{}, window)
             end)

      refute Enum.any?(intent.windows, fn {_id, window} ->
               Map.has_key?(Map.from_struct(window), :render_cache)
             end)

      refute Map.has_key?(intent.frame, :caches)
      refute Map.has_key?(intent.frame, :font_registry)
    end

    test "captures output rows without exposing the store or source path", %{state: state} do
      path = "/private/source-only.ex"
      render = RenderState.append_message(state.render, "warning", :warning, :editor, path)
      state = %{state | render: render}

      assert Intent.from_editor_state(state).frame.output_drawer == nil

      state = OutputDrawerWorkflow.open(state, :messages)
      intent = Intent.from_editor_state(state)
      assert %OutputDrawer{} = view = intent.frame.output_drawer

      assert [%{id: 1, text: "warning", has_source: true}] = OutputDrawer.rows_since(view, 0)

      packed = :erlang.term_to_binary(intent)
      refute packed =~ path
      refute packed =~ "MingaEditor.UI.Panel.MessageStore"

      {_renderer, input} = BufferChanges.prepare(RendererState.new([]), intent)
      ui = input |> Context.from_input() |> UIBuilder.build_ui()
      assert ui.output_drawer == view
    end

    test "carries Git syncing data through intent materialization and emit context", %{
      state: state
    } do
      %{scheduler: scheduler, worker: worker} = start_git_syncing_activity()
      state = %{state | effect_scheduler: scheduler}

      state =
        %{
          state
          | lsp:
              LSPState.accept_semantic_tokens(
                state.lsp,
                state.workspace.buffers.active,
                {"@lsp.type.variable"},
                {<<>>},
                0
              )
        }

      intent = Intent.from_editor_state(state, 7)
      assert intent.frame.git_syncing
      assert intent.frame.semantic_tokens == state.lsp.semantic_tokens
      refute Map.has_key?(Map.from_struct(intent.frame), :effect_scheduler)

      renderer_state =
        RendererState.new(editor_pid: nil, pipeline: &MingaEditor.RenderPipeline.run/1)

      {_renderer_state, materialized} = BufferChanges.prepare(renderer_state, intent)
      assert materialized.intent.frame.git_syncing
      assert materialized.intent.frame.semantic_tokens == state.lsp.semantic_tokens
      refute Map.has_key?(Map.from_struct(materialized), :effect_scheduler)
      assert Context.from_input(materialized).intent.frame.git_syncing

      send(worker, {:release_effect, :git_syncing})
    end
  end

  describe "renderer receipt ingress" do
    test "applies only editor-owned receipt fields and Editor has no renderer caches",
         %{state: state} do
      input = Input.from_editor_state(state)
      windows = state.workspace.windows
      focus_tree = FocusNode.new(:editor_area, {0, 0, 80, 24})

      layout = MingaEditor.Layout.compute(state)

      receipt =
        receipt(input, 10, false,
          layout: layout,
          focus_tree: focus_tree,
          click_regions: %ClickRegions{modeline: [{0, 1, :modeline}]}
        )

      result = integrate_receipt(state, receipt)

      assert result.render.layout == layout
      assert result.render.focus_tree == focus_tree
      assert result.workspace.windows == windows
      refute Map.has_key?(Map.from_struct(result), :caches)

      assert TraditionalState.click_regions(Runtime.state(result.shell_runtime)) == %ClickRegions{
               modeline: [{0, 1, :modeline}]
             }
    end

    test "receipt derives click regions from current Chrome without mutating intent", %{
      state: state
    } do
      input = Input.from_editor_state(state)
      empty_regions = TraditionalState.click_regions(input.intent.frame.shell_state)
      modeline = [{0, 4, :modeline}]
      chrome = %Chrome{modeline_click_regions: modeline}
      output = Input.record_chrome_result(input, 123, chrome)

      receipt = MingaEditor.Renderer.RenderReceipt.from_output(output, 10, 0, 0)

      assert receipt.click_regions == ClickRegions.install(%ClickRegions{}, modeline)
      assert TraditionalState.click_regions(input.intent.frame.shell_state) == empty_regions

      result = integrate_receipt(state, receipt)

      assert TraditionalState.click_regions(Runtime.state(result.shell_runtime)) ==
               receipt.click_regions
    end

    test "fresh receipt commits renderer-computed viewport observations", %{state: state} do
      input = Input.from_editor_state(state)
      id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, id)
      viewport = MingaEditor.Viewport.put_top(window.viewport, 12)

      snapshot = Buffer.render_snapshot(state.workspace.buffers.active, 0, 0)

      render_window =
        input
        |> materialized_window(id)
        |> MingaEditor.Renderer.RenderWindow.sync_line_identity(snapshot)
        |> MingaEditor.Renderer.RenderWindow.set_viewport(viewport)

      windows = MingaEditor.State.Windows.set_map(input.windows, %{id => render_window})
      output = %{input | windows: windows}
      receipt = MingaEditor.Renderer.RenderReceipt.from_output(output, 10, 0, 0)

      assert %MingaEditor.Renderer.WindowObservation{viewport: ^viewport} =
               receipt.window_observations[id]

      result = integrate_receipt(state, receipt)
      observed = Map.fetch!(result.workspace.windows.map, id)

      assert observed.viewport.top == 12
      assert observed.render_cache.viewport_top == 12
    end

    test "fresh receipt can restore a viewport with an earlier content version", %{
      state: state
    } do
      id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, id)
      buffer = state.workspace.buffers.active
      original = observe_viewport(buffer, window.viewport, 3)
      :ok = Buffer.insert_text(buffer, "!")
      edited = Buffer.render_snapshot(buffer, 0, 0)
      cached_window = MingaEditor.Window.observe_render(window, window.viewport, edited.version)
      windows = MingaEditor.State.Windows.set_map(state.workspace.windows, %{id => cached_window})
      state = %{state | workspace: %{state.workspace | windows: windows}}
      input = Input.from_editor_state(state)
      :ok = Buffer.undo(buffer)
      observation = observe_viewport(buffer, window.viewport, 12)
      assert observation.buffer_version == original.buffer_version
      assert observation.buffer_version < edited.version
      assert observation.buffer_sequence > edited.change_sequence

      fresh = receipt(input, 20, false, window_observations: %{id => observation})
      result = integrate_receipt(state, fresh)
      observed = Map.fetch!(result.workspace.windows.map, id)

      assert observed.viewport.top == 12
      assert observed.render_cache.viewport_top == 12
      assert observed.render_cache.buffer_version == original.buffer_version

      obsolete = receipt(input, 21, false, window_observations: %{id => original})
      result = integrate_receipt(result, obsolete)

      assert Map.fetch!(result.workspace.windows.map, id).viewport.top == 12
      assert result.render.render_correlation.last_receipt_seq == 21
    end

    test "receipt from before an external edit cannot regress during pending render", %{
      state: state
    } do
      id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, id)
      buffer = state.workspace.buffers.active
      cached_window = MingaEditor.Window.observe_render(window, window.viewport, 0)
      windows = MingaEditor.State.Windows.set_map(state.workspace.windows, %{id => cached_window})
      state = %{state | workspace: %{state.workspace | windows: windows}}
      input = Input.from_editor_state(state)

      observation = observe_viewport(buffer, window.viewport, 12)
      :ok = Buffer.insert_text(buffer, "!")

      old_receipt = receipt(input, 20, false, window_observations: %{id => observation})
      result = integrate_receipt(state, old_receipt)

      observed = Map.fetch!(result.workspace.windows.map, id)
      assert observed.viewport.top == window.viewport.top
      assert observed.render_cache.buffer_version == 0

      # A snapshot from a sequence the buffer has not reached is not a match either.
      future = %{observation | buffer_sequence: observation.buffer_sequence + 2}
      future_receipt = receipt(input, 21, false, window_observations: %{id => future})
      result = integrate_receipt(result, future_receipt)
      assert Map.fetch!(result.workspace.windows.map, id).viewport == window.viewport
    end

    test "a fresh buffer accepts its viewport and ignores a delayed receipt from the old buffer",
         %{
           state: state
         } do
      id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, id)
      old_buffer = state.workspace.buffers.active
      {:ok, new_buffer} = BufferProcess.start_link(content: "new\nbuffer")
      window = MingaEditor.Window.show_buffer(window, new_buffer)
      windows = MingaEditor.State.Windows.set_map(state.workspace.windows, %{id => window})
      state = %{state | workspace: %{state.workspace | windows: windows}}
      input = Input.from_editor_state(state)

      fresh = observe_viewport(new_buffer, window.viewport, 12)
      old = observe_viewport(old_buffer, window.viewport, 3)
      wrong_handle = %{old | buffer: new_buffer}

      result =
        state
        |> integrate_receipt(receipt(input, 20, false, window_observations: %{id => fresh}))
        |> integrate_receipt(receipt(input, 21, false, window_observations: %{id => old}))
        |> integrate_receipt(
          receipt(input, 22, false, window_observations: %{id => wrong_handle})
        )

      assert Map.fetch!(result.workspace.windows.map, id).viewport.top == 12
    end

    test "two windows sharing a buffer both reject a receipt from before an external edit", %{
      state: state
    } do
      id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, id)
      buffer = state.workspace.buffers.active
      second = MingaEditor.Window.new(2, buffer, window.viewport.rows, window.viewport.cols)

      windows =
        MingaEditor.State.Windows.set_map(state.workspace.windows, %{id => window, 2 => second})

      state = %{state | workspace: %{state.workspace | windows: windows}}
      input = Input.from_editor_state(state)

      observations = %{
        id => observe_viewport(buffer, window.viewport, 12),
        2 => observe_viewport(buffer, second.viewport, 6)
      }

      :ok = Buffer.insert_text(buffer, "!")

      result =
        integrate_receipt(state, receipt(input, 20, false, window_observations: observations))

      assert Map.fetch!(result.workspace.windows.map, id).viewport.top == window.viewport.top
      assert Map.fetch!(result.workspace.windows.map, 2).viewport.top == second.viewport.top
    end

    test "a vanished buffer skips its viewport without dropping the other windows", %{
      state: state
    } do
      Process.flag(:trap_exit, true)
      buffer = state.workspace.buffers.active
      id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, id)
      other = start_supervised!({Buffer, content: "other buffer"})
      second = MingaEditor.Window.new(2, other, window.viewport.rows, window.viewport.cols)

      windows =
        MingaEditor.State.Windows.set_map(state.workspace.windows, %{id => window, 2 => second})

      state = %{state | workspace: %{state.workspace | windows: windows}}
      input = Input.from_editor_state(state)

      observations = %{
        id => observe_viewport(buffer, window.viewport, 12),
        2 => observe_viewport(other, second.viewport, 6)
      }

      Process.exit(buffer, :kill)
      assert_receive {:EXIT, ^buffer, :killed}

      result =
        integrate_receipt(
          state,
          receipt(input, 20, false, window_observations: observations)
        )

      observed = Map.fetch!(result.workspace.windows.map, id)
      assert observed.viewport == window.viewport
      assert Map.fetch!(result.workspace.windows.map, 2).viewport.top == 6
    end

    test "receipt for a suspended buffer does not block projection", %{state: state} do
      buffer = state.workspace.buffers.active
      id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, id)
      input = Input.from_editor_state(state)
      observation = observe_viewport(buffer, window.viewport, 12)
      receipt = receipt(input, 20, false, window_observations: %{id => observation})
      :ok = :sys.suspend(buffer)

      result =
        try do
          integrate_receipt(state, receipt)
        after
          :ok = :sys.resume(buffer)
        end

      assert Map.fetch!(result.workspace.windows.map, id).viewport.top == 12
    end

    test "stale receipt cannot overwrite newer editor-owned transitions", %{state: state} do
      input = Input.from_editor_state(state)
      newer_layout = MingaEditor.Layout.compute(state)
      older_layout = %{newer_layout | terminal: {1, 1, 1, 1}}
      newer = receipt(input, 20, false, layout: newer_layout)
      older = receipt(input, 19, false, layout: older_layout)

      result =
        state
        |> integrate_receipt(newer)
        |> integrate_receipt(older)

      assert result.render.layout == newer_layout
      assert result.render.render_correlation.last_receipt_seq == 20
    end

    test "newer frame sequence cannot resurrect content before an edit intent", %{
      state: state
    } do
      input = Input.from_editor_state(state)
      id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, id)

      observation = observe_viewport(state.workspace.buffers.active, window.viewport, 12)

      {correlation, old_revision} =
        MingaEditor.State.RenderCorrelation.submit(state.render.render_correlation)

      state = %{
        state
        | render: MingaEditor.State.Render.accept_correlation(state.render, correlation)
      }

      stale =
        receipt(input, 20, false,
          intent_revision: old_revision,
          window_observations: %{id => observation}
        )

      :ok = Minga.Buffer.insert_text(state.workspace.buffers.active, "!")
      assert Minga.Buffer.version(state.workspace.buffers.active) == 1

      {correlation, new_revision} =
        MingaEditor.State.RenderCorrelation.submit(state.render.render_correlation)

      changed = %{
        state
        | render: MingaEditor.State.Render.accept_correlation(state.render, correlation)
      }

      assert new_revision == old_revision + 1

      assert EditorState.integrate_renderer_receipt(
               changed,
               stale,
               RenderReceipt.read_buffer_revisions(stale)
             ) ==
               {changed, {:stale, :superseded_intent}}
    end

    test "pending acknowledgement is stale after a newer resize/focus/shell intent", %{
      state: state
    } do
      input = Input.from_editor_state(state)

      {correlation, old_revision} =
        MingaEditor.State.RenderCorrelation.submit(state.render.render_correlation)

      state = %{
        state
        | render: MingaEditor.State.Render.accept_correlation(state.render, correlation)
      }

      old_layout = MingaEditor.Layout.compute(state)
      pending = receipt(input, 20, false, layout: old_layout, intent_revision: old_revision)

      {correlation, new_revision} =
        MingaEditor.State.RenderCorrelation.submit(state.render.render_correlation)

      state = %{
        state
        | render: MingaEditor.State.Render.accept_correlation(state.render, correlation)
      }

      changed =
        %{state | render: MingaEditor.State.Render.invalidate_layout(state.render)}

      assert new_revision == old_revision + 1
      assert integrate_receipt(changed, pending) == changed
    end

    test "receipt from a replaced shell identity is side-effect free", %{state: state} do
      input = Input.from_editor_state(state)
      stale = receipt(input, 10, false, layout: MingaEditor.Layout.compute(state))

      fake_entry = %Entry{
        id: :fake,
        source: :config,
        module: MingaEditor.Test.FakeShell,
        display_name: "Fake",
        description: "Fake shell",
        capabilities: [:gui],
        generation: 1
      }

      switched = %{
        state
        | shell_runtime:
            Runtime.activate(
              state.shell_runtime,
              fake_entry,
              %{modeline_click_regions: []}
            )
      }

      assert {^switched, {:stale, :shell_identity}} =
               EditorState.integrate_renderer_receipt(switched, stale, %{})
    end

    test "renderer receipts do not consume a keyframe request before handoff", %{state: state} do
      input = Input.from_editor_state(state)

      state = %{
        state
        | render:
            MingaEditor.State.Render.accept_correlation(
              state.render,
              MingaEditor.State.RenderCorrelation.request_keyframe(
                state.render.render_correlation
              )
            )
      }

      state = integrate_receipt(state, receipt(input, 10, false))
      state = integrate_receipt(state, receipt(input, 11, true))
      assert state.render.render_correlation.keyframe_pending?
    end
  end

  describe "sync_active_window_cursor/1" do
    test "syncs cursor from buffer into active window", %{state: state} do
      # Move cursor in the buffer
      buf = state.workspace.buffers.active
      Minga.Buffer.move_to(buf, {1, 0})

      input = Input.from_editor_state(state)
      synced = Input.sync_active_window_cursor(input)

      win_id = synced.windows.active
      window = Map.get(synced.windows.map, win_id)
      assert window.cursor == {1, 0}
    end

    test "does not copy the active buffer cursor into a window showing another buffer", %{
      state: state
    } do
      original_window = Map.fetch!(state.workspace.windows.map, state.workspace.windows.active)
      original_cursor = original_window.cursor
      {:ok, other_buf} = BufferProcess.start_link(content: "other buffer")
      :ok = Minga.Buffer.move_to(other_buf, {0, 5})

      state = %{
        state
        | workspace:
            SessionState.set_buffers(
              state.workspace,
              Buffers.add(state.workspace.buffers, other_buf)
            )
      }

      input = Input.from_editor_state(state)
      synced = Input.sync_active_window_cursor(input)

      window = Map.fetch!(synced.windows.map, synced.windows.active)
      assert window.content == original_window.content
      assert window.cursor == original_cursor
    end

    test "no-op when no active buffer", %{state: state} do
      ws = state.workspace
      state = %{state | workspace: %{ws | buffers: %{ws.buffers | active: nil}}}
      input = Input.from_editor_state(state)

      assert Input.sync_active_window_cursor(input) == input
    end
  end

  defp start_scheduler do
    task_supervisor =
      start_supervised!(Supervisor.child_spec({Task.Supervisor, name: nil}, id: make_ref()))

    scheduler =
      start_supervised!(
        Supervisor.child_spec({EffectScheduler, task_supervisor: task_supervisor}, id: make_ref())
      )

    :ok = EffectScheduler.attach(scheduler, self())
    scheduler
  end

  defp start_git_syncing_activity do
    scheduler = start_scheduler()

    label = :git_syncing
    effect = %EffectProbe{test_pid: self(), label: label, payloads: [label], action: :wait}

    request =
      Request.new(effect, :git_syncing_resource, Policy.fifo(0), activity: :git_syncing)

    assert {:ok, _request_id, :running} = EffectScheduler.schedule(scheduler, request)
    assert_receive {:effect_started, :git_syncing, worker, [:git_syncing]}

    %{scheduler: scheduler, worker: worker, request: request}
  end

  defp integrate_receipt(state, receipt), do: RenderHandler.handle_render_done(state, receipt)

  defp observe_viewport(buffer, viewport, top) do
    snapshot = Buffer.render_snapshot(buffer, 0, 0)

    %WindowObservation{
      buffer: buffer,
      buffer_version: snapshot.version,
      buffer_sequence: snapshot.change_sequence,
      revision_handle: snapshot.revision_handle,
      viewport: MingaEditor.Viewport.put_top(viewport, top)
    }
  end

  defp receipt(input, frame_seq, keyframe?, overrides \\ []) do
    struct!(
      MingaEditor.Renderer.RenderReceipt,
      Keyword.merge(
        [
          layout: nil,
          focus_tree: nil,
          shell_id: input.intent.frame.shell_id,
          shell_identity: input.intent.frame.shell_identity,
          click_regions: %ClickRegions{},
          frame_seq: frame_seq,
          keyframe?: keyframe?,
          render_sent_at: 0,
          intent_revision: 0
        ],
        overrides
      )
    )
  end
end
