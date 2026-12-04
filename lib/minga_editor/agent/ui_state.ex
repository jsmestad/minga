defmodule MingaEditor.Agent.UIState do
  @moduledoc """
  Presentation retained by one conversation, including its transcript, composer, queue, and edit timeline.

  `connection` caches the Session's authoritative connection projection; nil means it has not been attached or hydrated, not that credentials are absent.

  `chat_lifecycle` records whether the Agent pane can display a live conversation. Turn execution and provider credential status are separate.

  Most callers use the functions on this module. Input handlers and
  renderers read the focused UI value from the editor workspace.
  """
  alias MingaEditor.Agent.UIState.Panel
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaEditor.Agent.QueueSurface
  alias MingaEditor.Agent.ConnectionPrompt
  alias MingaEditor.Agent.UIState.Compaction
  alias MingaEditor.Agent.Activity
  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.Agent.StartFailure

  @typedoc "Vim mode for the input field when focused."
  @type input_mode :: :insert | :normal | :visual | :visual_line | :operator_pending

  @typedoc "Thinking level for models that support extended reasoning."
  @type thinking_level :: String.t()

  @typedoc "Availability of the Agent chat and the exact attached Session, if any."
  @type chat_lifecycle ::
          :starting | {:conversation, pid()} | {:failed, StartFailure.t()} | :unavailable

  @typedoc "A notification toast."
  @type toast :: %{message: String.t(), icon: String.t(), level: :info | :warning | :error}

  @typedoc "Presentation and draft state for one conversation."
  @type t :: %__MODULE__{
          panel: Panel.t(),
          edit_timeline: EditTimeline.t(),
          activity: Activity.t(),
          compaction: Compaction.t(),
          toast: toast() | nil,
          toast_queue: :queue.queue(toast()) | nil,
          draft_save: MingaEditor.Agent.DraftSave.t() | nil,
          queue: QueueSurface.t(),
          connection: ConnectionSnapshot.t() | nil,
          connection_prompt: ConnectionPrompt.t() | nil,
          chat_lifecycle: chat_lifecycle()
        }

  defstruct panel: %Panel{},
            edit_timeline: EditTimeline.new(),
            activity: Activity.new(),
            compaction: Compaction.new(),
            toast: nil,
            toast_queue: nil,
            draft_save: nil,
            queue: %QueueSurface{},
            connection: nil,
            connection_prompt: nil,
            chat_lifecycle: :starting

  # Placeholder prefix used in input lines to represent a collapsed paste block.
  @paste_placeholder_prefix "\0PASTE:"

  @doc "Creates a new UIState with credential-aware panel defaults."
  @spec new() :: t()
  def new, do: %__MODULE__{panel: Panel.new()}

  @doc "Installs the next projection returned by the queue surface owner."
  @spec install_queue(t(), QueueSurface.t()) :: t()
  def install_queue(%__MODULE__{} = state, %QueueSurface{} = queue), do: %{state | queue: queue}

  @doc "Returns queue focus to the current surface without restoring the old focus."
  @spec blur_queue(t()) :: t()
  def blur_queue(%__MODULE__{} = state) do
    case QueueSurface.close(state.queue) do
      {:closed, _return, queue} -> clear_prefix(%{state | queue: queue})
      :not_focused -> state
    end
  end

  @doc """
  Installs the observed chat lifecycle without changing the live draft or conversation.

  A failed start enters only through `fail_start/2`, which requires a classified `StartFailure`.
  """
  @spec transition_chat(t(), :starting | {:conversation, pid()} | :unavailable) :: t()
  def transition_chat(%__MODULE__{} = state, lifecycle)
      when lifecycle in [:starting, :unavailable],
      do: retire_chat_queue(state, lifecycle)

  def transition_chat(%__MODULE__{} = state, {:conversation, session} = lifecycle)
      when is_pid(session),
      do: %{state | chat_lifecycle: lifecycle}

  @doc "Shows a failed start with its cause and remedy, keeping the draft."
  @spec fail_start(t(), StartFailure.t()) :: t()
  def fail_start(%__MODULE__{} = state, %StartFailure{} = failure),
    do: retire_chat_queue(state, {:failed, failure})

  @doc """
  Restores a lifecycle observed earlier on this value, such as one saved across an event dispatch.

  Use `transition_chat/2` or `fail_start/2` to install a new lifecycle.
  """
  @spec restore_chat(t(), chat_lifecycle()) :: t()
  def restore_chat(%__MODULE__{} = state, {:failed, %StartFailure{} = failure}),
    do: fail_start(state, failure)

  def restore_chat(%__MODULE__{} = state, lifecycle), do: transition_chat(state, lifecycle)

  @spec retire_chat_queue(t(), chat_lifecycle()) :: t()
  defp retire_chat_queue(state, lifecycle) do
    state = blur_queue(state)
    %{state | chat_lifecycle: lifecycle, queue: QueueSurface.bind(state.queue, nil)}
  end

  @doc """
  The model label the chat header shows for this lifecycle.

  A starting tab shows its configured model, else "Starting…". A failed start never claims to be resolving a model: it reads "No model configured" without credentials and "Not started" otherwise. A tab with no session reads "No session"; a live conversation shows the panel's model.
  """
  @spec model_label(t()) :: String.t()
  def model_label(%__MODULE__{chat_lifecycle: :starting, panel: panel}) do
    if Panel.configured_model?(panel), do: Panel.chat_model_label(panel), else: "Starting…"
  end

  def model_label(%__MODULE__{
        chat_lifecycle: {:failed, _failure},
        panel: %Panel{credential_readiness: :unconfigured}
      }),
      do: "No model configured"

  def model_label(%__MODULE__{chat_lifecycle: {:failed, _failure}}), do: "Not started"
  def model_label(%__MODULE__{chat_lifecycle: :unavailable}), do: "No session"

  def model_label(%__MODULE__{chat_lifecycle: {:conversation, _session}, panel: panel}),
    do: Panel.chat_model_label(panel)

  @doc "The failure the tab shows when its start failed, otherwise nil."
  @spec start_failure(t()) :: StartFailure.t() | nil
  def start_failure(%__MODULE__{chat_lifecycle: {:failed, %StartFailure{} = failure}}),
    do: failure

  def start_failure(%__MODULE__{}), do: nil

  @doc "The kind of remedy a failed start offers, for keymap context and rendering, otherwise nil."
  @spec start_remedy(t()) :: :retry | :set_up_provider | nil
  def start_remedy(%__MODULE__{chat_lifecycle: {:failed, %StartFailure{remedy: {:retry, _}}}}),
    do: :retry

  def start_remedy(%__MODULE__{
        chat_lifecycle: {:failed, %StartFailure{remedy: :set_up_provider}}
      }),
      do: :set_up_provider

  def start_remedy(%__MODULE__{}), do: nil

  @doc """
  The id of the connected Session's task, or nil before a connection is known.

  It is the task id the Session's tool edits carry into buffers as their author, `Minga.Buffer.Author.minga/1` (#4047).
  """
  @spec task_id(t()) :: String.t() | nil
  def task_id(%__MODULE__{connection: %{target: %{session_id: session_id}}})
      when is_binary(session_id),
      do: session_id

  def task_id(%__MODULE__{}), do: nil

  @doc "Caches canonical connection facts without changing draft, focus, history or scroll."
  @spec project_connection(t(), ConnectionSnapshot.t()) :: t()
  def project_connection(%__MODULE__{panel: panel} = state, %ConnectionSnapshot{} = connection) do
    panel =
      panel
      |> Panel.set_credential_readiness(connection.credential_readiness)
      |> Panel.project_model_selection(connection.model_selection)
      |> Panel.project_model_problem(ConnectionSnapshot.resolution_message(connection))

    state = retire_previous_changes(state, connection)

    prompt = current_connection_prompt(state.connection_prompt, connection)
    queue = queue_for_connection(state.queue, connection)

    state = %{
      state
      | connection: connection,
        panel: panel,
        connection_prompt: prompt,
        queue: queue
    }

    restore_chat(state, connection_lifecycle(connection, state.chat_lifecycle))
  end

  @spec queue_for_connection(QueueSurface.t(), ConnectionSnapshot.t()) :: QueueSurface.t()
  defp queue_for_connection(
         %QueueSurface{origin: {_, session, record}} = queue,
         %ConnectionSnapshot{
           persistent_drafts?: true,
           target: %{session: session, session_id: record}
         }
       ),
       do: queue

  defp queue_for_connection(queue, _connection), do: QueueSurface.bind(queue, nil)

  @spec connection_lifecycle(ConnectionSnapshot.t(), chat_lifecycle()) :: chat_lifecycle()
  defp connection_lifecycle(
         %ConnectionSnapshot{problem: {:provider, :startup_failed}},
         {:failed, _failure} = previous
       ),
       do: previous

  defp connection_lifecycle(%ConnectionSnapshot{problem: {:provider, :startup_failed}} = c, _),
    do: {:failed, StartFailure.provider_startup_failed(c)}

  defp connection_lifecycle(%ConnectionSnapshot{provider_phase: :starting}, _), do: :starting

  defp connection_lifecycle(%ConnectionSnapshot{target: %{session: session}}, _),
    do: {:conversation, session}

  @spec retire_previous_changes(t(), ConnectionSnapshot.t()) :: t()
  defp retire_previous_changes(
         %{connection: %ConnectionSnapshot{target: %{session: pid}, conversation: previous}} =
           state,
         %ConnectionSnapshot{target: %{session: pid}, conversation: current}
       )
       when is_reference(current) and previous != current,
       do: reset_edit_timeline(state)

  defp retire_previous_changes(state, _connection), do: state

  @doc "Installs acknowledgement metadata without changing the live prompt buffer."
  @spec project_draft_save(t(), MingaEditor.Agent.DraftSave.t() | nil) :: t()
  def project_draft_save(%__MODULE__{} = state, save), do: %{state | draft_save: save}

  @doc "Remembers the exact outstanding input operation without retaining the input."
  @spec offer_connection_prompt(t(), ConnectionPrompt.t()) :: t()
  def offer_connection_prompt(%__MODULE__{} = state, %ConnectionPrompt{} = prompt) do
    if ConnectionPrompt.current?(prompt, state.connection),
      do: %{state | connection_prompt: prompt},
      else: state
  end

  @doc "Removes only the specified outstanding input request."
  @spec retire_connection_prompt(t(), ConnectionPrompt.t()) :: t()
  def retire_connection_prompt(%__MODULE__{connection_prompt: prompt} = state, prompt),
    do: %{state | connection_prompt: nil}

  def retire_connection_prompt(%__MODULE__{} = state, _prompt), do: state

  @spec current_connection_prompt(ConnectionPrompt.t() | nil, ConnectionSnapshot.t()) ::
          ConnectionPrompt.t() | nil
  defp current_connection_prompt(nil, _connection), do: nil

  defp current_connection_prompt(prompt, connection) do
    if ConnectionPrompt.current?(prompt, connection), do: prompt, else: nil
  end

  @doc "Projects credential facts only until an authoritative connection snapshot is attached."
  @spec project_credential_readiness(t(), MingaAgent.Credentials.readiness()) :: t()
  def project_credential_readiness(
        %__MODULE__{connection: %ConnectionSnapshot{}} = state,
        _readiness
      ),
      do: state

  def project_credential_readiness(%__MODULE__{connection: nil, panel: panel} = state, readiness),
    do: %{state | panel: Panel.set_credential_readiness(panel, readiness)}

  @doc "Drops a retired Session's cached connection without discarding its draft."
  @spec clear_connection(t()) :: t()
  def clear_connection(%__MODULE__{} = state),
    do: %{
      state
      | connection: nil,
        connection_prompt: nil,
        queue: QueueSurface.bind(state.queue, nil)
    }

  @doc "Attaches the process-backed prompt buffer to this UI value."
  @spec attach_prompt_buffer(t(), pid()) :: t()
  def attach_prompt_buffer(%__MODULE__{panel: panel} = state, pid) when is_pid(pid) do
    %{
      state
      | panel: %{panel | prompt_buffer: pid, prompt_viewport: %MingaEditor.Agent.PromptViewport{}}
    }
  end

  @doc "Forgets a dead prompt buffer while preserving prompt metadata."
  @spec detach_prompt_buffer(t()) :: t()
  def detach_prompt_buffer(%__MODULE__{panel: panel} = state) do
    %{
      state
      | panel: %{panel | prompt_buffer: nil, prompt_viewport: %MingaEditor.Agent.PromptViewport{}}
    }
  end

  @doc "Forgets a prompt buffer only when the retiring process owns it."
  @spec retire_prompt_buffer(t(), pid()) :: t()
  def retire_prompt_buffer(%__MODULE__{panel: %{prompt_buffer: pid}} = state, pid) do
    detach_prompt_buffer(state)
  end

  def retire_prompt_buffer(%__MODULE__{} = state, _pid), do: state

  @doc "Records metadata shared by ordinary prompt edits."
  @spec record_prompt_edit(t()) :: t()
  def record_prompt_edit(%__MODULE__{panel: panel} = state) do
    %{state | panel: Panel.follow_prompt_cursor(%{panel | history_index: -1})}
  end

  @doc "Resets prompt history selection and collapsed-paste metadata."
  @spec reset_prompt_metadata(t()) :: t()
  def reset_prompt_metadata(%__MODULE__{panel: panel} = state) do
    %{state | panel: %{panel | history_index: -1, pasted_blocks: []}}
  end

  @doc "Clears collapsed-paste metadata after complete prompt replacement."
  @spec reset_paste_metadata(t()) :: t()
  def reset_paste_metadata(%__MODULE__{panel: panel} = state) do
    %{state | panel: %{panel | pasted_blocks: []}}
  end

  @doc "Installs paste metadata for the restored prompt's placeholder positions."
  @spec restore_prompt_pastes(t(), [MingaAgent.DraftSnapshot.paste_block()]) :: t()
  def restore_prompt_pastes(%__MODULE__{panel: panel} = state, saved) do
    blocks = Enum.map(saved, fn {text, expanded?} -> %{text: text, expanded: expanded?} end)

    %{
      state
      | panel: Panel.follow_prompt_cursor(%{panel | history_index: -1, pasted_blocks: blocks})
    }
  end

  @doc "Records a submitted prompt in newest-first history order."
  @spec remember_prompt(t(), String.t()) :: t()
  def remember_prompt(%__MODULE__{panel: panel} = state, text) when is_binary(text) do
    %{state | panel: %{panel | prompt_history: [text | panel.prompt_history]}}
  end

  @doc "Selects one prompt-history position after the workflow replaces text."
  @spec select_prompt_history(t(), integer()) :: t()
  def select_prompt_history(%__MODULE__{panel: panel} = state, index) when is_integer(index) do
    %{state | panel: %{panel | history_index: index}}
  end

  @doc "Appends one collapsed paste block and marks the prompt as freshly edited."
  @spec append_paste_block(t(), String.t()) :: t()
  def append_paste_block(%__MODULE__{panel: panel} = state, text) when is_binary(text) do
    block = %{text: text, expanded: false}
    blocks = Enum.concat(panel.pasted_blocks, [block])
    %{state | panel: %{panel | pasted_blocks: blocks, history_index: -1}}
  end

  @doc "Records whether a paste block is expanded in the process-backed prompt."
  @spec mark_paste_expanded(t(), non_neg_integer(), boolean()) :: t()
  def mark_paste_expanded(%__MODULE__{panel: panel} = state, index, expanded?)
      when is_integer(index) and index >= 0 and is_boolean(expanded?) do
    blocks = List.update_at(panel.pasted_blocks, index, &%{&1 | expanded: expanded?})
    %{state | panel: %{panel | pasted_blocks: blocks}}
  end

  @doc "Installs a complete panel projection produced by a named Panel transition."
  @spec replace_panel(t(), Panel.t()) :: t()
  def replace_panel(%__MODULE__{} = state, %Panel{} = panel), do: %{state | panel: panel}

  @doc "Toggles panel visibility."
  @spec toggle(t()) :: t()
  def toggle(%__MODULE__{panel: panel} = state) do
    %{state | panel: %{panel | visible: !panel.visible}}
  end

  @doc "Clears the active file mention completion."
  @spec clear_mention_completion(t()) :: t()
  def clear_mention_completion(%__MODULE__{panel: panel} = state) do
    %{state | panel: Panel.clear_mention_completion(panel)}
  end

  @doc "Installs the activity produced by an Activity transition."
  @spec replace_activity(t(), Activity.t()) :: t()
  def replace_activity(%__MODULE__{} = state, %Activity{} = activity) do
    %{state | activity: activity}
  end

  @doc "Installs the timeline produced by an EditTimeline transition."
  @spec replace_edit_timeline(t(), EditTimeline.t()) :: t()
  def replace_edit_timeline(%__MODULE__{} = state, %EditTimeline{} = timeline) do
    %{state | edit_timeline: timeline}
  end

  @doc "Installs the compaction lifecycle produced by a Compaction transition."
  @spec replace_compaction(t(), Compaction.t()) :: t()
  def replace_compaction(%__MODULE__{} = state, %Compaction{} = compaction) do
    %{state | compaction: compaction}
  end

  @doc "Marks compaction as no longer running."
  @spec finish_compaction(t()) :: t()
  def finish_compaction(%__MODULE__{compaction: compaction} = state) do
    %{state | compaction: Compaction.finish(compaction)}
  end

  @doc "Advances the spinner animation frame."
  @spec tick_spinner(t()) :: t()
  def tick_spinner(%__MODULE__{panel: panel} = state) do
    %{state | panel: %{panel | spinner_frame: panel.spinner_frame + 1}}
  end

  @doc "Returns true if the given line is a paste placeholder token."
  @spec paste_placeholder?(String.t()) :: boolean()
  def paste_placeholder?(line) do
    String.starts_with?(line, @paste_placeholder_prefix)
  end

  @doc "Returns the paste block index for a placeholder line, or nil if not a placeholder."
  @spec paste_block_index(String.t()) :: non_neg_integer() | nil
  def paste_block_index(<<@paste_placeholder_prefix, rest::binary>>) when byte_size(rest) > 0 do
    case Integer.parse(rest) do
      {index, ""} when index >= 0 -> index
      _other -> nil
    end
  end

  def paste_block_index(_line), do: nil

  @doc "Returns the line count for a paste block at the given index."
  @spec paste_block_line_count(t() | [Panel.paste_block()], non_neg_integer()) ::
          non_neg_integer()
  def paste_block_line_count(%__MODULE__{panel: panel}, index) do
    paste_block_line_count(panel.pasted_blocks, index)
  end

  def paste_block_line_count(blocks, index) when is_list(blocks) do
    case Enum.at(blocks, index) do
      %{text: text} -> text |> String.split("\n") |> Enum.count()
      nil -> 0
    end
  end

  # ── Scrolling (delegates to Minga.Editing.Scroll) ────────────────────────────────

  @doc "Returns a renderer-boundary copy whose transcript travels separately as presentation changes."
  @spec render_snapshot(t()) :: t()
  def render_snapshot(%__MODULE__{panel: panel} = state) do
    case Panel.render_snapshot(panel) do
      ^panel -> state
      snapshot -> %{state | panel: snapshot}
    end
  end

  @doc "Records transcript scroll metrics observed during rendering."
  @spec record_scroll_metrics(t(), non_neg_integer(), pos_integer()) :: t()
  def record_scroll_metrics(%__MODULE__{panel: panel} = state, total_lines, visible_height) do
    scroll = Minga.Editing.Scroll.update_metrics(panel.scroll, total_lines, visible_height)
    %{state | panel: Panel.set_scroll(panel, scroll)}
  end

  @doc "Scrolls the content up. Delegates to `Minga.Editing.scroll_up/2`."
  @spec scroll_up(t(), non_neg_integer()) :: t()
  def scroll_up(%__MODULE__{panel: panel} = state, amount) do
    %{state | panel: %{panel | scroll: Minga.Editing.scroll_up(panel.scroll, amount)}}
  end

  @doc "Scrolls the content down. Delegates to `Minga.Editing.scroll_down/2`."
  @spec scroll_down(t(), non_neg_integer()) :: t()
  def scroll_down(%__MODULE__{panel: panel} = state, amount) do
    %{state | panel: %{panel | scroll: Minga.Editing.scroll_down(panel.scroll, amount)}}
  end

  @doc "Pins chat to bottom. Delegates to `Minga.Editing.pin_to_bottom/1`."
  @spec scroll_to_bottom(t()) :: t()
  def scroll_to_bottom(%__MODULE__{panel: panel} = state) do
    %{state | panel: %{panel | scroll: Minga.Editing.pin_to_bottom(panel.scroll)}}
  end

  @doc """
  Sets the chat pin flag without moving the scroll offset.

  Drives the BEAM-authoritative pin state from a frontend that owns its
  transcript scroll locally (#2654 pin intents). `pinned: true` re-follows the
  bottom, `pinned: false` pauses auto-follow, both without disturbing the
  concrete offset a round-trip frontend still relies on.
  """
  @spec set_pinned(t(), boolean()) :: t()
  def set_pinned(%__MODULE__{panel: panel} = state, pinned) when is_boolean(pinned) do
    %{state | panel: %{panel | scroll: Minga.Editing.set_pinned(panel.scroll, pinned)}}
  end

  @doc "Scrolls to top. Delegates to `Minga.Editing.scroll_to_top/1`."
  @spec scroll_to_top(t()) :: t()
  def scroll_to_top(%__MODULE__{panel: panel} = state) do
    %{state | panel: %{panel | scroll: Minga.Editing.scroll_to_top(panel.scroll)}}
  end

  @doc "Focuses the draft in chat, or releases input without changing the selected body."
  @spec set_input_focused(t(), boolean()) :: t()
  def set_input_focused(%__MODULE__{} = state, true) do
    state = state |> blur_queue() |> clear_prefix()
    %{state | panel: %{state.panel | input_focused: true}}
  end

  def set_input_focused(%__MODULE__{panel: panel} = state, false) do
    clear_prefix(%{state | panel: %{panel | input_focused: false}})
  end

  @doc """
  Clears the chat display without affecting conversation history.

  Sets `transcript.display_start` to the given message count so the renderer skips all messages before this point. Scrolls to bottom.
  """
  @spec clear_display(t(), non_neg_integer()) :: t()
  def clear_display(%__MODULE__{panel: panel} = state, message_count) do
    panel =
      panel
      |> Panel.set_display_start(message_count)
      |> Panel.set_scroll(Minga.Editing.new_scroll())

    %{state | panel: panel}
  end

  # ── Model/provider config ──────────────────────────────────────────────────

  @doc "The model the attached session runs on, or nil before a session's connection is attached."
  @spec model_selection(t()) :: MingaAgent.ModelSelection.t() | nil
  def model_selection(%__MODULE__{connection: %ConnectionSnapshot{model_selection: selection}}),
    do: selection

  def model_selection(%__MODULE__{}), do: nil

  @doc "Makes the next session started in this workspace run on `selection`'s exact route."
  @spec start_on_model(t(), MingaAgent.ModelSelection.t()) :: t()
  def start_on_model(%__MODULE__{panel: panel} = state, %MingaAgent.ModelSelection{} = selection),
    do: %{state | panel: Panel.start_on_model(panel, selection)}

  @doc "Projects model facts only until an authoritative connection snapshot is attached."
  @spec project_model_selection(t(), MingaAgent.ModelSelection.t() | nil) :: t()
  def project_model_selection(%__MODULE__{connection: %ConnectionSnapshot{}} = state, _selection),
    do: state

  def project_model_selection(%__MODULE__{} = state, nil), do: state

  def project_model_selection(
        %__MODULE__{panel: panel} = state,
        %MingaAgent.ModelSelection{} = selection
      ) do
    %{state | panel: Panel.project_model_selection(panel, selection)}
  end

  @doc """
  Returns the contributed route id the attached session's model runs through, or nil for a built-in provider or before a connection is attached.
  """
  @spec contributed_route_id(t()) :: String.t() | nil
  def contributed_route_id(%__MODULE__{
        connection: %ConnectionSnapshot{
          model_selection: %MingaAgent.ModelSelection{
            route: %MingaAgent.ModelSelection.Route{origin: {:contributed, route_id, _model}}
          }
        }
      }),
      do: route_id

  def contributed_route_id(%__MODULE__{}), do: nil

  @doc "Sets the thinking level."
  @spec set_thinking_level(t(), String.t() | nil) :: t()
  def set_thinking_level(%__MODULE__{panel: panel} = state, level) do
    %{state | panel: %{panel | thinking_level: level}}
  end

  @doc "Sets the model name."
  @spec set_model_name(t(), String.t()) :: t()
  def set_model_name(%__MODULE__{panel: panel} = state, model) do
    %{state | panel: Panel.set_model_name(panel, model)}
  end

  @doc "Sets the provider name."
  @spec set_provider_name(t(), String.t()) :: t()
  def set_provider_name(%__MODULE__{panel: panel} = state, provider) do
    %{state | panel: Panel.set_provider_name(panel, provider)}
  end

  @doc "Sets the scroll offset to an absolute value. Unpins from bottom."
  @spec set_scroll(t(), non_neg_integer()) :: t()
  def set_scroll(%__MODULE__{panel: panel} = state, offset)
      when is_integer(offset) and offset >= 0 do
    %{state | panel: %{panel | scroll: Minga.Editing.set_scroll_offset(panel.scroll, offset)}}
  end

  @doc "Returns the transcript's pending key sequence."
  @spec pending_prefix(t()) :: Minga.Keymap.Bindings.Node.t() | nil
  def pending_prefix(%__MODULE__{panel: panel}), do: panel.pending_prefix

  @doc "Sets a pending transcript key sequence."
  @spec set_prefix(t(), Minga.Keymap.Bindings.Node.t()) :: t()
  def set_prefix(%__MODULE__{panel: panel} = state, %Minga.Keymap.Bindings.Node{} = prefix),
    do: %{state | panel: %{panel | pending_prefix: prefix}}

  @doc "Clears the transcript's pending key sequence."
  @spec clear_prefix(t()) :: t()
  def clear_prefix(%__MODULE__{panel: %{pending_prefix: nil}} = state), do: state

  def clear_prefix(%__MODULE__{panel: panel} = state),
    do: %{state | panel: %{panel | pending_prefix: nil}}

  @doc "Discards transient transcript controls without changing the draft or connection."
  @spec blur_transcript(t()) :: t()
  def blur_transcript(%__MODULE__{panel: %{pending_prefix: nil, help_visible: false}} = state),
    do: state

  def blur_transcript(%__MODULE__{panel: panel} = state),
    do: %{state | panel: %{panel | pending_prefix: nil, help_visible: false}}

  @doc "Toggles the conversation help overlay."
  @spec toggle_help(t()) :: t()
  def toggle_help(%__MODULE__{panel: panel} = state),
    do: %{state | panel: %{panel | help_visible: not panel.help_visible}}

  @doc "Dismisses the conversation help overlay."
  @spec dismiss_help(t()) :: t()
  def dismiss_help(%__MODULE__{panel: panel} = state),
    do: %{state | panel: %{panel | help_visible: false}}

  @doc "Records the attached conversation's latest context estimate."
  @spec record_context_estimate(t(), non_neg_integer()) :: t()
  def record_context_estimate(%__MODULE__{panel: panel} = state, estimated_tokens),
    do: %{state | panel: %{panel | context_estimate: estimated_tokens}}

  @doc "Starts a transcript search, saving the current scroll position."
  @spec start_search(t(), non_neg_integer()) :: t()
  def start_search(%__MODULE__{panel: panel} = ui, scroll),
    do: %{ui | panel: Panel.start_search(panel, scroll)}

  @spec searching?(t()) :: boolean()
  def searching?(%__MODULE__{panel: panel}), do: Panel.searching?(panel)

  @spec search_input_active?(t()) :: boolean()
  def search_input_active?(%__MODULE__{panel: panel}), do: Panel.search_input_active?(panel)

  @spec update_search_query(t(), String.t()) :: t()
  def update_search_query(%__MODULE__{panel: panel} = ui, query),
    do: %{ui | panel: Panel.update_search_query(panel, query)}

  @spec set_search_matches(t(), [Panel.search_match()]) :: t()
  def set_search_matches(%__MODULE__{panel: panel} = ui, matches),
    do: %{ui | panel: Panel.set_search_matches(panel, matches)}

  @spec next_search_match(t()) :: t()
  def next_search_match(%__MODULE__{panel: panel} = ui),
    do: %{ui | panel: Panel.next_search_match(panel)}

  @spec prev_search_match(t()) :: t()
  def prev_search_match(%__MODULE__{panel: panel} = ui),
    do: %{ui | panel: Panel.prev_search_match(panel)}

  @spec cancel_search(t()) :: t()
  def cancel_search(%__MODULE__{panel: panel} = ui),
    do: %{ui | panel: Panel.cancel_search(panel)}

  @spec confirm_search(t()) :: t()
  def confirm_search(%__MODULE__{panel: panel} = ui),
    do: %{ui | panel: Panel.confirm_search(panel)}

  @spec search_saved_scroll(t()) :: non_neg_integer() | nil
  def search_saved_scroll(%__MODULE__{panel: panel}), do: Panel.search_saved_scroll(panel)

  @spec search_query(t()) :: String.t() | nil
  def search_query(%__MODULE__{panel: panel}), do: Panel.search_query(panel)

  # ── Toasts ──────────────────────────────────────────────────────────────────

  @doc "Pushes a toast. If no toast is showing, it becomes the current toast."
  @spec push_toast(t(), String.t(), :info | :warning | :error) :: t()
  def push_toast(%__MODULE__{toast: nil} = view, message, level) do
    toast = make_toast(message, level)
    %{view | toast: toast}
  end

  def push_toast(%__MODULE__{} = view, message, level) do
    toast = make_toast(message, level)
    %{view | toast_queue: :queue.in(toast, view.toast_queue || :queue.new())}
  end

  @doc "Dismisses the current toast. Shows the next one in the queue if any."
  @spec dismiss_toast(t()) :: t()
  def dismiss_toast(%__MODULE__{toast: nil} = view), do: view
  def dismiss_toast(%__MODULE__{toast_queue: nil} = view), do: %{view | toast: nil}

  def dismiss_toast(%__MODULE__{} = view) do
    case :queue.out(view.toast_queue) do
      {{:value, next}, rest} ->
        %{view | toast: next, toast_queue: rest}

      {:empty, _} ->
        %{view | toast: nil, toast_queue: nil}
    end
  end

  @doc "Returns true if a toast is currently visible."
  @spec toast_visible?(t()) :: boolean()
  def toast_visible?(%__MODULE__{toast: nil}), do: false
  def toast_visible?(%__MODULE__{}), do: true

  @doc "Clears all toasts."
  @spec clear_toasts(t()) :: t()
  def clear_toasts(%__MODULE__{} = view) do
    %{view | toast: nil, toast_queue: nil}
  end

  @spec make_toast(String.t(), :info | :warning | :error) :: toast()
  defp make_toast(message, :info), do: %{message: message, icon: "✓", level: :info}
  defp make_toast(message, :warning), do: %{message: message, icon: "⚠", level: :warning}
  defp make_toast(message, :error), do: %{message: message, icon: "✗", level: :error}

  @doc "Resets the edit timeline and cleans up file-backed entry snapshots."
  @spec reset_edit_timeline(t()) :: t()
  def reset_edit_timeline(%__MODULE__{} = state) do
    %{state | edit_timeline: EditTimeline.reset(state.edit_timeline)}
  end
end
