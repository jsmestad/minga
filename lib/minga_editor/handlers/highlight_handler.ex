defmodule MingaEditor.Handlers.HighlightHandler do
  @moduledoc """
  Owns highlight/parser transitions and their focused external actions.

  `dispatch/2` applies parser state first, then actions in list order. Parser
  correlation is checked before mutation, so stale buffer versions are
  dropped. Rendering, semantic-token requests, conceal updates, prettification,
  parser logs, and eviction timers all execute from the Editor process;
  `Process.send_after/3` therefore targets the process that receives the timer.

  Parser work remains supervised by `Minga.Parser.Manager`. Prettification is
  admitted to its Buffer-keyed latest-wins typed effect with immutable
  highlight/filetype input. Parser failures become status/log transitions,
  while stale or unknown messages are ignored.
  """

  alias Minga.Buffer
  alias Minga.Core.Decorations
  alias Minga.Core.Face
  alias Minga.Parser.EventCorrelation
  alias MingaEditor.HighlightSync
  alias MingaEditor.SemanticTokenSync
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Highlighting
  alias MingaEditor.State.Parser, as: ParserState
  alias MingaEditor.UI.Highlight
  alias MingaEditor.UI.PrettifySymbolsEffect
  alias MingaEditor.Window
  alias Minga.Editing.Fold.Range, as: FoldRange

  @typedoc "Effects that the highlight handler may return."
  @type highlight_effect ::
          :render
          | {:render, pos_integer()}
          | {:log_message, String.t()}
          | {:log, atom(), :debug | :info | :warning | :error, String.t()}
          | {:request_semantic_tokens, pid()}
          | {:conceal_spans, pid(), [map()]}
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

  # ── :setup_highlight ──────────────────────────────────────────────────────

  def handle(state, :setup_highlight) do
    new_state = HighlightSync.setup_for_buffer(state)

    case new_state.workspace.buffers.active do
      buffer when is_pid(buffer) -> {new_state, [{:request_semantic_tokens, buffer}]}
      nil -> {new_state, []}
    end
  end

  # ── correlated buffer events ─────────────────────────────────────────────

  def handle(
        state,
        {:minga_highlight,
         {:buffer_event, buffer_pid, %EventCorrelation{} = correlation, payload}}
      )
      when is_pid(buffer_pid) do
    case HighlightSync.fetch_highlight(state, buffer_pid) do
      {:ok, highlight} ->
        if Highlight.accepts_correlation?(highlight, correlation),
          do: apply_correlated(state, buffer_pid, highlight, correlation, payload),
          else: {state, []}

      :error ->
        {state, []}
    end
  end

  # ── highlight_names ──────────────────────────────────────────────────────

  def handle(state, {:minga_highlight, {:highlight_names, buffer_pid, names}})
      when is_pid(buffer_pid) do
    handle_highlight_names(state, buffer_pid, names)
  end

  # ── injection_ranges ─────────────────────────────────────────────────────

  def handle(state, {:minga_highlight, {:injection_ranges, buffer_pid, ranges}})
      when is_pid(buffer_pid) do
    handle_injection_ranges(state, buffer_pid, ranges)
  end

  # ── highlight_spans ──────────────────────────────────────────────────────

  def handle(state, {:minga_highlight, {:highlight_spans, buffer_pid, spans}})
      when is_pid(buffer_pid) do
    case HighlightSync.fetch_highlight(state, buffer_pid) do
      {:ok, highlight} ->
        updated = Highlight.put_spans(highlight, highlight.version + 1, spans)
        install_spans(state, buffer_pid, updated)

      :error ->
        {state, []}
    end
  end

  # ── conceal_spans ────────────────────────────────────────────────────────

  def handle(state, {:minga_highlight, {:conceal_spans, buffer_pid, spans}})
      when is_pid(buffer_pid) do
    handle_conceal_spans(state, buffer_pid, spans)
  end

  # ── fold_ranges ──────────────────────────────────────────────────────────

  def handle(state, {:minga_highlight, {:fold_ranges, buffer_pid, ranges}})
      when is_pid(buffer_pid) do
    handle_fold_ranges(state, buffer_pid, ranges, :unversioned)
  end

  # ── textobject_positions ─────────────────────────────────────────────────

  def handle(state, {:minga_highlight, {:textobject_positions, buffer_pid, positions}})
      when is_pid(buffer_pid) do
    handle_textobject_positions(state, buffer_pid, positions)
  end

  # ── document_symbols ─────────────────────────────────────────────────────

  def handle(state, {:minga_highlight, {:document_symbols, buffer_pid, symbols}})
      when is_pid(buffer_pid) do
    handle_document_symbols(state, buffer_pid, symbols)
  end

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

  def handle(state, {:minga_highlight, :parser_crashed}) do
    {%{state | parser: ParserState.report_status(state.parser, :restarting)}, []}
  end

  # ── parser_restarted ─────────────────────────────────────────────────────

  def handle(state, {:minga_highlight, :parser_restarted}) do
    handle_parser_restarted(state)
  end

  # ── parser_gave_up ───────────────────────────────────────────────────────

  def handle(state, {:minga_highlight, :parser_gave_up}) do
    new_state = %{
      state
      | parser: ParserState.report_status(state.parser, :unavailable)
    }

    {new_state,
     [
       {:log_message,
        "Parser crashed repeatedly, syntax highlighting disabled. Use :parser-restart to retry."}
     ]}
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

  defp apply_effect(state, {:request_semantic_tokens, buffer}),
    do: SemanticTokenSync.request_tokens_for_buffer(state, buffer)

  defp apply_effect(state, {:conceal_spans, pid, spans}) do
    apply_conceal_spans(pid, spans)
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

  @spec attach_buffer(term(), pid()) :: term()
  defp attach_buffer({:highlight_names, names}, pid), do: {:highlight_names, pid, names}
  defp attach_buffer({:injection_ranges, ranges}, pid), do: {:injection_ranges, pid, ranges}
  defp attach_buffer({:conceal_spans, spans}, pid), do: {:conceal_spans, pid, spans}
  defp attach_buffer({:fold_ranges, ranges}, pid), do: {:fold_ranges, pid, ranges}

  defp attach_buffer({:textobject_positions, positions}, pid),
    do: {:textobject_positions, pid, positions}

  defp attach_buffer({:document_symbols, symbols}, pid), do: {:document_symbols, pid, symbols}
  defp attach_buffer(payload, _pid), do: payload

  @spec handle_highlight_names(EditorState.t(), pid(), [String.t()]) ::
          {EditorState.t(), [highlight_effect()]}
  defp handle_highlight_names(
         %{parser: %{highlighting: %{highlights: highlights}}} = state,
         pid,
         _names
       )
       when not is_map_key(highlights, pid),
       do: {state, []}

  defp handle_highlight_names(state, pid, names) do
    existing = HighlightSync.get_highlight(state, pid)
    updated = Highlight.put_names(existing, names)
    new_state = HighlightSync.put_highlight(state, pid, updated)
    {new_state, []}
  end

  @spec handle_injection_ranges(EditorState.t(), pid(), term()) ::
          {EditorState.t(), [highlight_effect()]}
  defp handle_injection_ranges(
         %{parser: %{highlighting: %{highlights: highlights}}} = state,
         pid,
         _ranges
       )
       when not is_map_key(highlights, pid),
       do: {state, []}

  defp handle_injection_ranges(state, pid, ranges) do
    new_state =
      %{
        state
        | parser:
            ParserState.accept_injection_ranges(
              state.parser,
              (&Map.put(&1, pid, ranges)).(state.parser.injection_ranges)
            )
      }

    {new_state, []}
  end

  @spec apply_correlated(EditorState.t(), pid(), Highlight.t(), EventCorrelation.t(), term()) ::
          {EditorState.t(), [highlight_effect()]}
  defp apply_correlated(state, pid, highlight, correlation, :parse_complete) do
    completed = Highlight.complete_parse(highlight, correlation)
    {HighlightSync.put_highlight(state, pid, completed), []}
  end

  # The parser sends a result's line spans right after its spans, and windows paint from the line spans.
  # So the frame for this result is scheduled when the line spans arrive: one frame per result.
  defp apply_correlated(state, pid, highlight, correlation, {:highlight_spans, spans}) do
    updated =
      highlight
      |> Highlight.put_spans(highlight.version + 1, spans)
      |> Highlight.accept_correlation(correlation)

    state = HighlightSync.put_highlight(state, pid, updated)
    {state, highlight_span_effects(state, pid)}
  end

  defp apply_correlated(state, pid, highlight, correlation, {:highlight_line_spans, lines}) do
    updated =
      highlight
      |> Highlight.put_line_spans(correlation, lines)
      |> Highlight.accept_correlation(correlation)

    state = HighlightSync.put_highlight(state, pid, updated)
    {state, frame_effects(state, pid)}
  end

  defp apply_correlated(state, pid, _highlight, correlation, payload) do
    {state, effects} = apply_payload(state, pid, correlation, payload)

    updated =
      state
      |> HighlightSync.get_highlight(pid)
      |> Highlight.accept_correlation(correlation)

    {HighlightSync.put_highlight(state, pid, updated), effects}
  end

  # Fold ranges are line numbers in the text the parse read, so they carry the sequence that parse read through.
  @spec apply_payload(EditorState.t(), pid(), EventCorrelation.t(), term()) ::
          {EditorState.t(), [highlight_effect()]}
  defp apply_payload(state, pid, %EventCorrelation{sequence: sequence}, {:fold_ranges, ranges}),
    do: handle_fold_ranges(state, pid, ranges, sequence)

  defp apply_payload(state, pid, _correlation, payload),
    do: handle(state, {:minga_highlight, attach_buffer(payload, pid)})

  @spec install_spans(EditorState.t(), pid(), Highlight.t()) ::
          {EditorState.t(), [highlight_effect()]}
  defp install_spans(state, pid, updated) do
    state = HighlightSync.put_highlight(state, pid, updated)
    {state, highlight_span_effects(state, pid) ++ frame_effects(state, pid)}
  end

  # New spans ask for semantic tokens, and prettification of the active buffer.
  # The frame is separate: spans without line spans (an uncorrelated event) draw one.
  # A parse's spans leave the frame to its line spans.
  @spec highlight_span_effects(EditorState.t(), pid()) :: [highlight_effect()]
  defp highlight_span_effects(%EditorState{workspace: %{buffers: %{active: pid}}}, pid),
    do: [{:request_semantic_tokens, pid}, {:prettify_symbols, pid}]

  defp highlight_span_effects(%EditorState{} = state, pid) do
    if buffer_visible_in_window?(state, pid), do: [{:request_semantic_tokens, pid}], else: []
  end

  # The frame a highlight change draws: for the active buffer, or one a window shows.
  @spec frame_effects(EditorState.t(), pid()) :: [highlight_effect()]
  defp frame_effects(%EditorState{workspace: %{buffers: %{active: pid}}}, pid), do: [:render]

  defp frame_effects(%EditorState{} = state, pid) do
    if buffer_visible_in_window?(state, pid), do: [:render], else: []
  end

  @spec handle_conceal_spans(EditorState.t(), pid(), [map()]) ::
          {EditorState.t(), [highlight_effect()]}
  defp handle_conceal_spans(
         %{parser: %{highlighting: %{highlights: highlights}}} = state,
         pid,
         _spans
       )
       when not is_map_key(highlights, pid),
       do: {state, []}

  # Conceals arrive after the spans that scheduled the last frame, so a shown buffer schedules another (#4314).
  defp handle_conceal_spans(state, pid, spans) do
    if buffer_visible_in_window?(state, pid),
      do: {state, [{:conceal_spans, pid, spans}, :render]},
      else: {state, [{:conceal_spans, pid, spans}]}
  end

  @spec handle_fold_ranges(
          EditorState.t(),
          pid(),
          [{non_neg_integer(), non_neg_integer()}],
          Minga.Buffer.ChangeLog.sequence() | :unversioned
        ) :: {EditorState.t(), [highlight_effect()]}
  # Fold ranges arrive after the parse's highlights, so the frame those highlights scheduled has no fold marks.
  # Every window that shows the buffer takes the ranges, and a frame is scheduled so the gutter draws them without
  # waiting for the next key (#4314). A buffer no window shows keeps nothing. Ranges a window ignores, because it
  # has already followed a newer change to the buffer, change nothing and need no frame.
  defp handle_fold_ranges(state, pid, ranges, sequence) do
    windows = state.workspace.windows
    ids = for {id, %Window{content: {:buffer, ^pid}}} <- windows.map, do: id
    fold_ranges = Enum.map(ranges, fn {first, last} -> FoldRange.new!(first, last) end)

    case Enum.reduce(ids, windows, &put_fold_ranges(&2, &1, fold_ranges, sequence)) do
      ^windows ->
        {state, []}

      updated ->
        state = %{
          state
          | workspace: MingaEditor.Session.State.set_windows(state.workspace, updated)
        }

        effects = [
          :render,
          {:log, :editor, :debug,
           "Fold ranges received: buffer=#{inspect(pid)}, count=#{Enum.count(ranges)}"}
        ]

        {state, effects}
    end
  end

  @spec put_fold_ranges(
          MingaEditor.State.Windows.t(),
          Window.id(),
          [FoldRange.t()],
          Minga.Buffer.ChangeLog.sequence() | :unversioned
        ) :: MingaEditor.State.Windows.t()
  defp put_fold_ranges(windows, id, ranges, :unversioned),
    do: MingaEditor.State.Windows.set_fold_ranges(windows, id, ranges)

  defp put_fold_ranges(windows, id, ranges, sequence),
    do: MingaEditor.State.Windows.set_fold_ranges(windows, id, ranges, sequence)

  @spec handle_textobject_positions(EditorState.t(), pid(), map()) ::
          {EditorState.t(), [highlight_effect()]}
  defp handle_textobject_positions(state, pid, positions)
       when pid == state.workspace.buffers.active do
    new_state =
      case MingaEditor.Session.State.active_window_struct(state.workspace) do
        nil ->
          state

        %Window{id: id} ->
          %{
            state
            | workspace:
                MingaEditor.Session.State.set_windows(
                  state.workspace,
                  MingaEditor.State.Windows.set_textobject_positions(
                    state.workspace.windows,
                    id,
                    positions
                  )
                )
          }
      end

    {new_state, []}
  end

  defp handle_textobject_positions(state, _pid, _positions), do: {state, []}

  @spec handle_document_symbols(EditorState.t(), pid(), [Minga.Language.Symbol.t()]) ::
          {EditorState.t(), [highlight_effect()]}
  defp handle_document_symbols(state, pid, symbols) do
    new_state =
      %{
        state
        | workspace:
            MingaEditor.Session.State.set_windows(
              state.workspace,
              MingaEditor.State.Windows.set_document_symbols_for_buffer(
                state.workspace.windows,
                pid,
                symbols
              )
            )
      }

    {new_state, []}
  end

  # The Buffer places the byte ranges against its own document in the same call, so the Editor never reads the
  # content: each span costs two line-index searches there instead of a split of the whole buffer here.
  @spec apply_conceal_spans(pid(), [map()]) :: :ok
  defp apply_conceal_spans(buf, spans) when is_pid(buf) do
    Buffer.batch_decorations_by_byte(buf, fn decs, position_at ->
      decs
      |> Decorations.remove_conceal_group(:ts_conceal)
      |> add_conceal_spans(spans, position_at)
    end)
  end

  @spec add_conceal_spans(Decorations.t(), [map()], Buffer.Process.byte_position_resolver()) ::
          Decorations.t()
  defp add_conceal_spans(decs, spans, position_at) do
    Enum.reduce(spans, decs, fn span, acc ->
      {start_line, start_col} = position_at.(span.start_byte)
      {end_line, end_col} = position_at.(span.end_byte)
      replacement = if span.replacement == "", do: nil, else: span.replacement

      {_id, new_decs} =
        Decorations.add_conceal(acc, {start_line, start_col}, {end_line, end_col},
          replacement: replacement,
          replacement_style: %Face{name: "_"},
          group: :ts_conceal,
          priority: 5
        )

      new_decs
    end)
  end

  @spec handle_parser_restarted(EditorState.t()) :: {EditorState.t(), [highlight_effect()]}
  defp handle_parser_restarted(state) do
    reset_highlights =
      Map.new(state.parser.highlighting.highlights, fn {pid, buffer_highlight} ->
        reset =
          buffer_highlight
          |> Map.put(:version, 0)
          |> Highlight.reset_parser_version()

        {pid, reset}
      end)

    highlighting = Highlighting.set_highlights(state.parser.highlighting, reset_highlights)

    # The new parser reports a buffer's injected regions again when it has any, and an empty list only after it
    # reported some. Regions kept from the old parser would never be cleared for a buffer that now has none.
    parser =
      state.parser
      |> ParserState.accept_highlighting(highlighting)
      |> ParserState.accept_injection_ranges(%{})

    state = %{
      state
      | parser: ParserState.report_status(parser, :available)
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
  defp parser_eviction_protected_pids(state) do
    state
    |> visible_window_buffers()
    |> Enum.filter(&is_pid/1)
    |> Enum.uniq()
  end

  @spec visible_window_buffers(EditorState.t()) :: [pid()]
  defp visible_window_buffers(state) do
    state.workspace.windows.map
    |> Map.values()
    |> Enum.flat_map(fn
      %{content: {:buffer, buffer}} -> [buffer]
      _semantic_window -> []
    end)
  end

  # Returns true if the given buffer PID is visible in any window.
  @spec buffer_visible_in_window?(EditorState.t(), pid()) :: boolean()
  defp buffer_visible_in_window?(state, buf_pid) do
    Enum.any?(state.workspace.windows.map, fn
      {_id, %{content: {:buffer, ^buf_pid}}} -> true
      _entry -> false
    end)
  end
end
