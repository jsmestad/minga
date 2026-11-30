defmodule MingaEditor.Handlers.HighlightHandler do
  @moduledoc """
  Owns highlight/parser transitions and their focused external actions.

  `dispatch/2` applies the transition first, then actions in list order. The buffer process owns each buffer's syntax and every output of its parses: the Editor's copy adopts what the buffer publishes on `:buffer_syntax_changed`, fold ranges included, and accepts or rejects no parse result. The Editor holds no parse correlation and handles no parse event. The buffer also keeps the injected regions and places the tree-sitter conceals; `:buffer_conceals_changed` only draws a frame. Rendering, prettification, parser logs, and eviction timers all execute from the Editor process; `Process.send_after/3` therefore targets the process that receives the timer.

  Parser work remains supervised by `Minga.Parser.Pool`. Its programs report their status (`parser_crashed`, `parser_restarted`, `parser_unavailable`) for the status bar; that is pool status, not parse output. Prettification is admitted to its Buffer-keyed latest-wins typed effect with immutable highlight/filetype input. Unknown messages are ignored.
  """

  alias Minga.Buffer.Syntax
  alias Minga.Events.BufferConcealsChangedEvent
  alias Minga.Events.BufferSyntaxEvent
  alias MingaEditor.HighlightSync
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Parser, as: ParserState
  alias MingaEditor.UI.Highlight
  alias MingaEditor.UI.PrettifySymbolsEffect

  @typedoc "Effects that the highlight handler may return."
  @type highlight_effect ::
          :render
          | {:render, pos_integer()}
          | {:log_message, String.t()}
          | {:log, atom(), :debug | :info | :warning | :error, String.t()}
          | {:prettify_symbols, pid()}
          | {:evict_parser_trees_timer}

  @doc "Applies one parser/highlight message and its focused actions."
  @spec dispatch(EditorState.t(), term()) :: EditorState.t()
  def dispatch(%EditorState{} = state, message) do
    {state, effects} = handle(state, message)
    apply_effects(state, effects)
  end

  @doc """
  Dispatches a highlight/parser message to the appropriate handler.

  Returns `{state, effects}` where effects encode all side-effectful
  operations (render, log, timer scheduling, etc.).
  """
  @spec handle(EditorState.t(), term()) :: {EditorState.t(), [highlight_effect()]}

  # ── :setup_highlight and :ensure_highlight ────────────────────────────────

  # A file event: register the active buffer again, which resets and reparses it.
  def handle(state, :setup_highlight), do: {HighlightSync.setup_for_buffer(state), []}

  # Activation, a frontend connecting or a restore: register the buffer only when it has no highlight yet.
  def handle(state, {:ensure_highlight, buffer}) when is_pid(buffer),
    do: {HighlightSync.ensure_buffer(state, buffer), []}

  # ── the buffer's syntax ──────────────────────────────────────────────────

  # The buffer published its syntax. The copy carries it through the buffer's edits since to the text it has, and a
  # changed store draws one frame and asks for prettification. Changed fold ranges draw a frame too, and the windows
  # showing the buffer keep the closed folds that still match them (`HighlightSync.put_highlight/3`).
  def handle(
        state,
        {:minga_event, :buffer_syntax_changed,
         %BufferSyntaxEvent{buffer: buffer_pid, syntax: syntax, deltas: deltas}}
      ) do
    case HighlightSync.fetch_highlight(state, buffer_pid) do
      {:ok, highlight} ->
        adopted = Highlight.adopt(highlight, syntax, deltas)
        state = HighlightSync.put_highlight(state, buffer_pid, adopted)
        {state, adoption_effects(state, buffer_pid, highlight, adopted)}

      :error ->
        {state, []}
    end
  end

  # The buffer placed or removed its tree-sitter conceals; a buffer on screen draws a frame to show them.
  def handle(
        state,
        {:minga_event, :buffer_conceals_changed, %BufferConcealsChangedEvent{buffer: buffer_pid}}
      ),
      do: {state, frame_effects(state, buffer_pid)}

  # ── grammar_loaded ───────────────────────────────────────────────────────

  def handle(state, {tag, {:grammar_loaded, true, name}})
      when tag in [:minga_highlight, :minga_input] do
    {state, [{:log, :editor, :info, "Grammar loaded: #{name}"}]}
  end

  def handle(state, {tag, {:grammar_loaded, false, name}})
      when tag in [:minga_highlight, :minga_input] do
    {state, [{:log, :editor, :warning, "Grammar failed to load: #{name}"}]}
  end

  # ── log_message (from renderer port) ─────────────────────────────────────

  def handle(state, {:minga_input, {:log_message, level, text}}) do
    prefix = MingaEditor.MessageLog.frontend_prefix(state)
    {state, [{:log_message, "[#{prefix}/#{level}] #{text}"}]}
  end

  # ── log_message (from parser port) ───────────────────────────────────────

  def handle(state, {:minga_highlight, {:log_message, level, text}}) do
    {state, [{:log_message, "[PARSER/#{level}] #{text}"}]}
  end

  # ── parser_crashed ───────────────────────────────────────────────────────

  # One program of the pool died or stalled. Buffers on the other programs keep their colors.
  def handle(state, {:minga_highlight, {:parser_crashed, index, _buffers}}) do
    {%{state | parser: ParserState.report_worker_status(state.parser, index, :restarting)}, []}
  end

  # ── parser_restarted ─────────────────────────────────────────────────────

  def handle(state, {:minga_highlight, {:parser_restarted, index, _buffers}}) do
    handle_parser_restarted(state, index)
  end

  # ── parser_unavailable ───────────────────────────────────────────────────

  # The parser binary is missing. The worker does not retry, so the status bar says the parser failed until
  # :parser-restart finds the binary. *Messages* already has the worker's warning about it.
  def handle(state, {:minga_highlight, {:parser_unavailable, index}}) do
    {%{state | parser: ParserState.report_worker_status(state.parser, index, :unavailable)}, []}
  end

  # ── evict_parser_trees ───────────────────────────────────────────────────

  def handle(state, :evict_parser_trees) do
    handle_evict_parser_trees(state)
  end

  # ── Catch-all for unrecognized highlight messages ────────────────────────

  def handle(state, _msg) do
    {state, []}
  end

  # ── Private helpers ──────────────────────────────────────────────────────

  @spec apply_effects(EditorState.t(), [highlight_effect()]) :: EditorState.t()
  defp apply_effects(state, []), do: state

  defp apply_effects(state, [effect | rest]) do
    state = apply_effect(state, effect)
    apply_effects(state, rest)
  end

  @spec apply_effect(EditorState.t(), highlight_effect()) :: EditorState.t()
  defp apply_effect(state, :render), do: MingaEditor.schedule_render(state, 16)

  defp apply_effect(state, {:render, delay_ms}),
    do: MingaEditor.schedule_render(state, delay_ms)

  defp apply_effect(state, {:log_message, message}) do
    Minga.Log.info(:editor, message)
    state
  end

  defp apply_effect(state, {:log, subsystem, level, message}) do
    log(subsystem, level, message)
    state
  end

  defp apply_effect(state, {:prettify_symbols, pid}),
    do: PrettifySymbolsEffect.schedule(state, pid)

  defp apply_effect(state, {:evict_parser_trees_timer}) do
    if state.frontend.backend != :headless do
      Process.send_after(self(), :evict_parser_trees, HighlightSync.eviction_check_interval_ms())
    end

    state
  end

  @spec log(atom(), :debug | :info | :warning | :error, String.t()) :: :ok
  defp log(subsystem, :debug, message), do: Minga.Log.debug(subsystem, message)
  defp log(subsystem, :info, message), do: Minga.Log.info(subsystem, message)
  defp log(subsystem, :warning, message), do: Minga.Log.warning(subsystem, message)
  defp log(subsystem, :error, message), do: Minga.Log.error(subsystem, message)

  # An adopted store that changed draws a frame. Prettification follows the active buffer's spans, and clears the
  # prettify conceals of any buffer whose syntax was withdrawn.
  @spec adoption_effects(EditorState.t(), pid(), Highlight.t(), Highlight.t()) ::
          [highlight_effect()]
  defp adoption_effects(state, pid, before, adopted) do
    cond do
      store_changed?(before, adopted) ->
        prettify_effects(state, pid, adopted) ++ frame_effects(state, pid)

      folds_changed?(before, adopted) ->
        frame_effects(state, pid)

      true ->
        []
    end
  end

  # Fold ranges arrive with the parse's completion, after the publication of its records drew a frame, so the gutter
  # needs a frame of its own to draw them (#4314). Prettification follows spans only.
  @spec folds_changed?(Highlight.t(), Highlight.t()) :: boolean()
  defp folds_changed?(before, adopted),
    do: Highlight.fold_ranges(before) != Highlight.fold_ranges(adopted)

  @spec store_changed?(Highlight.t(), Highlight.t()) :: boolean()
  defp store_changed?(before, adopted) do
    {Syntax.identity(before.syntax), before.syntax.result} !=
      {Syntax.identity(adopted.syntax), adopted.syntax.result}
  end

  @spec prettify_effects(EditorState.t(), pid(), Highlight.t()) :: [highlight_effect()]
  defp prettify_effects(%EditorState{workspace: %{buffers: %{active: pid}}}, pid, _adopted),
    do: [{:prettify_symbols, pid}]

  defp prettify_effects(%EditorState{}, pid, adopted) do
    if Highlight.has_line_spans?(adopted), do: [], else: [{:prettify_symbols, pid}]
  end

  # The frame a highlight change draws: for the active buffer, or one a window shows.
  @spec frame_effects(EditorState.t(), pid()) :: [highlight_effect()]
  defp frame_effects(%EditorState{workspace: %{buffers: %{active: pid}}}, pid), do: [:render]

  defp frame_effects(%EditorState{} = state, pid) do
    if buffer_visible_in_window?(state, pid), do: [:render], else: []
  end

  # Only the buffers of the restarted program start over; buffers on other programs keep their results.
  @spec handle_parser_restarted(EditorState.t(), non_neg_integer()) ::
          {EditorState.t(), [highlight_effect()]}
  defp handle_parser_restarted(state, index) do
    # The new parser counts versions from 1 again. Each buffer resets its own syntax version, drops what the old
    # program's parses produced, and publishes the result.
    state = %{
      state
      | parser: ParserState.report_worker_status(state.parser, index, :available)
    }

    new_state = EditorState.reset_frontend_render_state(state)

    {new_state, [{:log_message, "Parser restarted, syntax highlighting recovered"}]}
  end

  @spec handle_evict_parser_trees(EditorState.t()) :: {EditorState.t(), [highlight_effect()]}
  defp handle_evict_parser_trees(state) do
    ttl_seconds = Minga.Config.get(:parser_tree_ttl)

    new_state =
      HighlightSync.evict_inactive(state,
        ttl_ms: ttl_seconds * 1_000,
        protected_pids: parser_eviction_protected_pids(state)
      )

    effects =
      if state.frontend.backend != :headless do
        [{:evict_parser_trees_timer}]
      else
        []
      end

    {new_state, effects}
  end

  @spec parser_eviction_protected_pids(EditorState.t()) :: [pid()]
  defp parser_eviction_protected_pids(state), do: HighlightSync.shown_buffers(state)

  # Returns true if the given buffer PID is visible in any window.
  @spec buffer_visible_in_window?(EditorState.t(), pid()) :: boolean()
  defp buffer_visible_in_window?(state, buf_pid) do
    Enum.any?(state.workspace.windows.map, fn
      {_id, %{content: {:buffer, ^buf_pid}}} -> true
      _entry -> false
    end)
  end
end
