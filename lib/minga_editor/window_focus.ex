defmodule MingaEditor.WindowFocus do
  @moduledoc "Focused workflow for window focus, buffer cursor calls, and shell focus presentation."

  alias Minga.Buffer
  alias Minga.Buffer.Cursor
  alias MingaEditor.HighlightSync
  alias MingaEditor.NativeIPC.NavigationFinalizer
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.BufferLifecycle
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Windows
  alias MingaEditor.Window

  @type state :: EditorState.t()
  @type focus_failure ::
          :window_not_found | :cursor_source_mismatch | :buffer_unavailable | :target_mismatch
  @type focus_result :: {:ok, state()} | {:error, focus_failure()}
  @opaque prepared_buffer_focus :: {EditorState.t(), pid() | nil}

  @doc "Focuses a window after saving and restoring its buffer cursor state."
  @spec focus(state(), Window.id(), MingaEditor.Agent.ConversationWorkflow.arrival()) :: state()
  def focus(%EditorState{} = state, target_id, arrival \\ :fetch) do
    case focus_result(state, target_id, arrival) do
      {:ok, focused} -> focused
      {:error, _reason} -> state
    end
  end

  @doc "Focuses a window and reports why an ownership-safe transition was rejected."
  @spec focus_result(state(), Window.id(), MingaEditor.Agent.ConversationWorkflow.arrival()) ::
          focus_result()
  def focus_result(state, target_id, arrival \\ :fetch)

  def focus_result(
        %EditorState{workspace: %{windows: %{active: active}}} = state,
        target_id,
        _arrival
      )
      when target_id == active,
      do: {:ok, blur_drawer(state)}

  def focus_result(%EditorState{} = state, target_id, arrival) do
    windows = state.workspace.windows
    old_buffer = state.workspace.buffers.active

    with {:ok, old_window} <- fetch_window(windows, windows.active),
         {:ok, target_window} <- fetch_window(windows, target_id),
         {:ok, outgoing_cursor} <- outgoing_cursor(old_window, state.workspace.buffers.active),
         :ok <- restore_target_cursor(target_window),
         :ok <- restore_departing_search(state, target_window) do
      focused = apply_workspace_focus(state, target_id, target_window.content, outgoing_cursor)

      {:ok,
       focused
       |> commit_conversation_focus(old_window.content, target_window.content, arrival)
       |> blur_drawer()
       |> HighlightSync.ensure_active_buffer_presentation(old_buffer)}
    end
  end

  @spec restore_departing_search(state(), Window.t()) :: :ok | {:error, :buffer_unavailable}
  defp restore_departing_search(
         %{workspace: %{buffers: %{active: buffer}} = workspace},
         %Window{content: content}
       )
       when is_pid(buffer) and content != {:buffer, buffer} do
    case SessionState.pending_search_origin(workspace) do
      nil ->
        :ok

      origin ->
        # The new pane owns a different buffer cursor. Restore the old
        # buffer too; shared-buffer panes instead save the origin in
        # SessionState without moving the destination's physical cursor.
        case restore_buffer_cursor(buffer, origin) do
          :ok -> :ok
          :error -> {:error, :buffer_unavailable}
        end
    end
  end

  defp restore_departing_search(_state, _target), do: :ok

  @spec commit_conversation_focus(
          state(),
          Window.Content.t(),
          Window.Content.t(),
          MingaEditor.Agent.ConversationWorkflow.arrival()
        ) :: state()
  defp commit_conversation_focus(state, _previous, {:agent_chat, id}, arrival)
       when is_binary(id) do
    # An inactive refresh may have queued replay behind a file while this chat remained
    # remembered. Reacquire from its applied cursor when it actually takes focus.
    case {arrival, state.last_conversation, MingaEditor.State.Conversations.fetch(state, id)} do
      {:fetch, ^id, {:ok, %{remote_session: remote, pending_catchup_events: [_ | _]}}}
      when remote != nil ->
        MingaEditor.Agent.ConversationRestore.refresh(state, remote)

      _not_pending ->
        MingaEditor.Agent.ConversationWorkflow.activate(state, id, arrival)
    end
  end

  defp commit_conversation_focus(state, {:agent_chat, id}, {kind, _}, _arrival)
       when is_binary(id) and kind in [:buffer, :empty],
       do: MingaEditor.Commands.Agent.scope_unfocus_input(state)

  defp commit_conversation_focus(state, _previous, _target, _arrival), do: state

  @doc "Focuses a window only while it still presents the expected buffer."
  @spec focus_buffer_result(state(), Window.id(), pid()) :: focus_result()
  def focus_buffer_result(%EditorState{} = state, target_id, target_buffer)
      when is_pid(target_buffer) do
    case target_buffer_available(target_buffer) do
      :ok -> focus_matching_buffer(state, target_id, target_buffer)
      {:error, :buffer_unavailable} = error -> error
    end
  end

  @doc "Prepares an effect-free exact focus transition without changing the target cursor."
  @spec prepare_buffer_focus_result(state(), Window.id(), pid()) ::
          {:ok, prepared_buffer_focus()} | {:error, focus_failure()}
  def prepare_buffer_focus_result(%EditorState{} = state, target_id, target_buffer)
      when is_pid(target_buffer),
      do:
        prepare_buffer_focus_result(
          state,
          target_id,
          target_buffer,
          state.workspace.buffers.active
        )

  @doc "Prepares a staged buffer replacement using the active buffer before staging for presentation finalization."
  @spec prepare_buffer_focus_result(state(), Window.id(), pid(), pid() | nil) ::
          {:ok, prepared_buffer_focus()} | {:error, focus_failure()}
  def prepare_buffer_focus_result(
        %EditorState{} = state,
        target_id,
        target_buffer,
        previous_buffer
      )
      when is_pid(target_buffer) do
    with :ok <- target_buffer_available(target_buffer),
         {:ok, %Window{content: {:buffer, ^target_buffer}}} <-
           fetch_window(state.workspace.windows, target_id) do
      prepare_matching_buffer_focus(state, target_id, target_buffer, previous_buffer)
    else
      {:ok, %Window{}} -> {:error, :target_mismatch}
      {:error, _reason} = error -> error
    end
  end

  @doc "Returns the effect-free editor state from a prepared focus transition."
  @spec prepared_buffer_focus_state(prepared_buffer_focus()) :: EditorState.t()
  def prepared_buffer_focus_state({state, _old_buffer}), do: state

  @doc "Restores the selected pane's cursor after a prepared file visit has passed its final checks."
  @spec restore_prepared_buffer_cursor(prepared_buffer_focus()) ::
          :ok | {:error, :buffer_unavailable}
  def restore_prepared_buffer_cursor({state, _old_buffer}) do
    state.workspace.windows
    |> Windows.active_struct()
    |> restore_target_cursor()
  end

  @doc "Runs presentation effects for an accepted prepared focus transition."
  @spec commit_prepared_buffer_focus(prepared_buffer_focus(), EditorState.t()) :: EditorState.t()
  def commit_prepared_buffer_focus(
        {_staged_state, old_buffer},
        %EditorState{} = accepted_state
      ) do
    accepted_state
    |> NavigationFinalizer.run(:pane_presentation, &blur_drawer/1)
    |> NavigationFinalizer.run(
      :pane_highlight,
      &HighlightSync.ensure_active_buffer_presentation(&1, old_buffer)
    )
  end

  @spec prepare_matching_buffer_focus(state(), Window.id(), pid(), pid() | nil) ::
          {:ok, prepared_buffer_focus()} | {:error, focus_failure()}
  defp prepare_matching_buffer_focus(
         %EditorState{workspace: %{windows: %{active: target_id}}} = state,
         target_id,
         target_buffer,
         previous_buffer
       ) do
    prepared_buffer_focus_result(state, previous_buffer, target_buffer)
  end

  defp prepare_matching_buffer_focus(state, target_id, target_buffer, previous_buffer) do
    windows = state.workspace.windows
    old_buffer = state.workspace.buffers.active

    with {:ok, old_window} <- fetch_window(windows, windows.active),
         {:ok, outgoing_cursor} <- outgoing_cursor(old_window, old_buffer) do
      focused = apply_workspace_focus(state, target_id, {:buffer, target_buffer}, outgoing_cursor)
      prepared_buffer_focus_result(focused, previous_buffer, target_buffer)
    end
  end

  @spec apply_workspace_focus(
          state(),
          Window.id(),
          Window.Content.t(),
          Cursor.checkpoint() | nil
        ) ::
          state()
  defp apply_workspace_focus(state, target_id, content, outgoing_cursor) do
    state = %{
      state
      | workspace: SessionState.focus_window(state.workspace, target_id, outgoing_cursor)
    }

    case content do
      {:buffer, buffer} ->
        if BufferLifecycle.result_list(state.buffer_lifecycle, buffer) != nil and
             Minga.Editing.selecting?(state),
           do: %{state | workspace: SessionState.transition_mode(state.workspace, :normal)},
           else: state

      _other ->
        state
    end
  end

  @spec prepared_buffer_focus_result(EditorState.t(), pid() | nil, pid()) ::
          {:ok, prepared_buffer_focus()} | {:error, :cursor_source_mismatch}
  defp prepared_buffer_focus_result(state, old_buffer, target_buffer) do
    case verify_focused_buffer({:ok, state}, target_buffer) do
      {:ok, verified} -> {:ok, {verified, old_buffer}}
      {:error, :cursor_source_mismatch} = error -> error
    end
  end

  @spec target_buffer_available(pid()) :: :ok | {:error, :buffer_unavailable}
  defp target_buffer_available(target_buffer) do
    _cursor = Buffer.cursor(target_buffer)
    :ok
  catch
    :exit, _reason -> {:error, :buffer_unavailable}
  end

  @spec focus_matching_buffer(state(), Window.id(), pid()) :: focus_result()
  defp focus_matching_buffer(state, target_id, target_buffer) do
    case Windows.fetch(state.workspace.windows, target_id) do
      {:ok, %Window{content: {:buffer, ^target_buffer}}} ->
        verify_focused_buffer(focus_result(state, target_id), target_buffer)

      {:ok, %Window{}} ->
        {:error, :target_mismatch}

      :error ->
        {:error, :window_not_found}
    end
  end

  @spec verify_focused_buffer(focus_result(), pid()) :: focus_result()
  defp verify_focused_buffer(
         {:ok, %EditorState{workspace: %{buffers: %{active: target_buffer}}} = focused},
         target_buffer
       ),
       do: {:ok, focused}

  defp verify_focused_buffer({:ok, %EditorState{}}, _target_buffer),
    do: {:error, :cursor_source_mismatch}

  defp verify_focused_buffer({:error, _reason} = error, _target_buffer), do: error

  @doc "Restores focus without reading the outgoing window's buffer, for popup dismissal."
  @spec restore_focus(state(), Window.id()) :: {:ok, state()} | :error
  def restore_focus(%EditorState{} = state, target_id) do
    old_buffer = state.workspace.buffers.active

    with {:ok, target_window} <- Windows.fetch(state.workspace.windows, target_id),
         :ok <- restore_target_cursor(target_window) do
      state = %{
        state
        | workspace: SessionState.focus_window(state.workspace, target_id, nil)
      }

      {:ok, blur_drawer(state) |> HighlightSync.ensure_active_buffer_presentation(old_buffer)}
    else
      _failure -> :error
    end
  catch
    :exit, _reason -> :error
  end

  @doc "Repairs a window with a viable buffer or empty surface, then restores focus to it."
  @spec repair_focus(state(), Window.id()) :: {:ok, state()} | :error
  def repair_focus(%EditorState{} = state, target_id) do
    case Windows.fetch(state.workspace.windows, target_id) do
      {:ok, target_window} -> repair_focus_target(state, target_id, target_window)
      :error -> :error
    end
  end

  @doc "Focuses a surviving window after the active split was removed."
  @spec focus_surviving_window(state(), Windows.t(), Window.id()) :: state()
  def focus_surviving_window(%EditorState{} = state, %Windows{} = windows, target_id) do
    old_buffer = state.workspace.buffers.active

    with {:ok, target_window} <- Windows.fetch(windows, target_id),
         :ok <- restore_target_cursor(target_window) do
      state = %{
        state
        | workspace: SessionState.focus_surviving_window(state.workspace, windows, target_id)
      }

      blur_drawer(state) |> HighlightSync.ensure_active_buffer_presentation(old_buffer)
    else
      _failure -> state
    end
  catch
    :exit, _reason -> state
  end

  @doc "Snapshots the active cursor only when the active window owns its buffer source."
  @spec remember_active_cursor(state()) :: state()
  def remember_active_cursor(%EditorState{} = state) do
    case remember_active_cursor_result(state) do
      {:ok, remembered} -> remembered
      {:error, _reason} -> state
    end
  end

  @doc "Snapshots the active cursor and reports ownership failures without changing state."
  @spec remember_active_cursor_result(state()) :: focus_result()
  def remember_active_cursor_result(%EditorState{} = state) do
    windows = state.workspace.windows

    with {:ok, outgoing_window} <- fetch_window(windows, windows.active),
         {:ok, cursor} <- outgoing_cursor(outgoing_window, state.workspace.buffers.active) do
      remember_cursor_result(state, cursor)
    end
  end

  @spec remember_cursor_result(state(), Cursor.checkpoint() | nil) :: {:ok, state()}
  defp remember_cursor_result(state, {{_, _}, _} = cursor) do
    {:ok,
     %{
       state
       | workspace: SessionState.remember_active_window_cursor(state.workspace, cursor)
     }}
  end

  defp remember_cursor_result(state, nil), do: {:ok, state}

  @spec fetch_window(Windows.t(), Window.id()) :: {:ok, Window.t()} | {:error, :window_not_found}
  defp fetch_window(windows, id) do
    case Windows.fetch(windows, id) do
      {:ok, window} -> {:ok, window}
      :error -> {:error, :window_not_found}
    end
  end

  @spec outgoing_cursor(Window.t(), pid() | nil) ::
          {:ok, Cursor.checkpoint() | nil} | {:error, focus_failure()}
  defp outgoing_cursor(%Window{content: {:buffer, buffer}}, buffer) when is_pid(buffer) do
    {:ok, Buffer.cursor_checkpoint(buffer)}
  catch
    :exit, _reason -> {:error, :buffer_unavailable}
  end

  defp outgoing_cursor(%Window{content: {:buffer, _buffer}}, _active_buffer),
    do: {:error, :cursor_source_mismatch}

  defp outgoing_cursor(%Window{}, nil), do: {:ok, nil}
  defp outgoing_cursor(%Window{}, _active_buffer), do: {:error, :cursor_source_mismatch}

  @spec restore_target_cursor(Window.t()) :: :ok | {:error, :buffer_unavailable}
  defp restore_target_cursor(%Window{
         content: {:buffer, buffer},
         cursor: cursor,
         cursor_sequence: sequence
       })
       when is_integer(sequence) do
    Buffer.restore_cursor(buffer, {cursor, sequence})
  catch
    :exit, _reason -> {:error, :buffer_unavailable}
  end

  defp restore_target_cursor(%Window{content: {:buffer, buffer}, cursor: cursor})
       when is_pid(buffer) do
    Buffer.move_to(buffer, cursor)
  catch
    :exit, _reason -> {:error, :buffer_unavailable}
  end

  defp restore_target_cursor(%Window{}), do: :ok

  @spec repair_focus_target(state(), Window.id(), Window.t()) :: {:ok, state()}
  defp repair_focus_target(%EditorState{} = state, target_id, %Window{cursor: cursor}) do
    case find_restorable_buffer(state.workspace.buffers.list, cursor) do
      {:ok, buffer} -> repair_focus_with_buffer(state, target_id, buffer)
      :error -> repair_focus_with_empty_surface(state, target_id)
    end
  end

  @spec find_restorable_buffer([pid()], SessionState.position()) :: {:ok, pid()} | :error
  defp find_restorable_buffer(buffers, cursor) do
    Enum.reduce_while(buffers, :error, fn buffer, :error ->
      case restore_buffer_cursor(buffer, cursor) do
        :ok -> {:halt, {:ok, buffer}}
        :error -> {:cont, :error}
      end
    end)
  end

  @spec restore_buffer_cursor(pid(), SessionState.position()) :: :ok | :error
  defp restore_buffer_cursor(buffer, cursor) when is_pid(buffer) do
    Buffer.move_to(buffer, cursor)
  catch
    :exit, _reason -> :error
  end

  @spec repair_focus_with_buffer(state(), Window.id(), pid()) :: {:ok, state()}
  defp repair_focus_with_buffer(%EditorState{} = state, target_id, buffer) do
    old_buffer = state.workspace.buffers.active
    buffers = Buffers.switch_to_pid(state.workspace.buffers, buffer)

    workspace = SessionState.focus_window(state.workspace, target_id, nil)
    state = %{state | workspace: SessionState.activate_buffer(workspace, buffers)}

    {:ok, blur_drawer(state) |> HighlightSync.ensure_active_buffer_presentation(old_buffer)}
  end

  @spec repair_focus_with_empty_surface(state(), Window.id()) :: {:ok, state()}
  defp repair_focus_with_empty_surface(%EditorState{} = state, target_id) do
    workspace = SessionState.focus_window(state.workspace, target_id, nil)
    state = %{state | workspace: SessionState.enter_empty_state(workspace)}
    repaired = blur_drawer(state)

    {:ok, repaired}
  end

  @spec blur_drawer(state()) :: state()
  defp blur_drawer(%EditorState{} = state) do
    state = %{state | shell_runtime: Runtime.blur_drawer(state.shell_runtime)}

    state
    |> MingaEditor.Agent.ConnectionSetup.retire_prompt()
    |> MingaEditor.UI.Picker.AgentRetainedOutputSource.dismiss_if_stale()
    |> MingaEditor.UI.Picker.AgentHistorySource.dismiss_if_stale()
  end
end
