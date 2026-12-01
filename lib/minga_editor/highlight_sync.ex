defmodule MingaEditor.HighlightSync do
  @moduledoc """
  Synchronizes syntax highlighting between the editor and the tree-sitter parser process.

  Registers buffers with the parser and keeps the Editor's presentation copy of each buffer's syntax. The buffer process owns the syntax; the copy follows its edits and adopts what the buffer publishes (`MingaEditor.UI.Highlight.adopt/3`).

  The copy holds the parser's fold ranges for its buffer, so every window that shows the buffer folds by them at once, a window that starts showing it included. Every reader takes a window's fold ranges from `fold_ranges/2`, which combines them with the window's extension ranges (`MingaEditor.Window.fold_ranges/2`), and `put_highlight/3` fits each showing window's closed folds to the ranges when they change: a completed parse's ranges keep the folds they name, and withdrawn ranges only suspend them until the next completed parse.
  """

  alias Minga.Buffer
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.PrettifySymbolsEffect
  alias MingaEditor.Window
  alias MingaEditor.GuiSearchWorkflow
  alias MingaEditor.State.Highlighting
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.Manager, as: ParserManager
  alias MingaEditor.SemanticTokenSync
  alias MingaEditor.UI.Highlight
  alias Minga.Language.Grammar

  @doc """
  Registers the active buffer with the parser for a file event and installs a fresh, empty highlight for it.

  Call this only on a file event: the buffer was opened, its file type or path changed, its help content was replaced, or its queries were reloaded (`:reload_highlights`). The parser manager starts the buffer's parser state over on every registration and schedules the full parse that fills the fresh highlight. Activation, a frontend connecting and a restore use `request_buffer_ensure/2` and `ensure_shown_buffers/1`, and motions never register.

  A file type without a grammar unregisters the buffer, which retires what its parses produced (injected regions, fold ranges and conceals), so a plain-text buffer costs the parser nothing. Switching back to a language with a grammar is then a new registration.
  """
  @spec setup_for_buffer(EditorState.t()) :: EditorState.t()
  def setup_for_buffer(%EditorState{workspace: %{buffers: %{active: nil}}} = state), do: state

  def setup_for_buffer(%EditorState{workspace: %{buffers: %{active: buffer}}} = state) do
    case Grammar.language_for_filetype(Buffer.filetype(buffer)) do
      {:ok, language} ->
        # Zig compiles embedded queries on first set_language, then reuses them.
        register_presentation(state, buffer, language, nil, announce: true)

      :unsupported ->
        without_syntax(state, buffer)
    end
  end

  @doc """
  Makes sure the parser knows every buffer a window shows, and the active buffer, registering only those with no highlight yet.

  Call this when a frontend connects and after a restore rebuilds the windows. A buffer that already has a highlight keeps it, colors and all; only its activity is refreshed. A restarted Editor has no highlights, so each buffer it shows is registered again here and parsed again.
  """
  @spec ensure_shown_buffers(EditorState.t()) :: EditorState.t()
  def ensure_shown_buffers(%EditorState{} = state) do
    state
    |> shown_buffers()
    |> Enum.reduce(state, &request_buffer_ensure(&2, &1))
  end

  @doc "Returns the buffers on screen: the active buffer and every buffer a window shows, each once."
  @spec shown_buffers(EditorState.t()) :: [pid()]
  def shown_buffers(%EditorState{} = state) do
    shown =
      for {_id, %Window{content: {:buffer, buffer}}} <- state.workspace.windows.map,
          do: buffer

    [state.workspace.buffers.active | shown]
    |> Enum.filter(&is_pid/1)
    |> Enum.uniq()
  end

  @doc """
  Tells the parser pool which buffers are on screen, so it parses them first, when they differ from the last set sent.

  Call this after the Editor handles an event; sending is a cast, and an unchanged set sends nothing.
  """
  @spec sync_visible(EditorState.t()) :: EditorState.t()
  def sync_visible(%EditorState{} = state) do
    shown = state |> shown_buffers() |> MapSet.new()

    if MingaEditor.State.Parser.visible_changed?(state.parser, shown) do
      :ok = ParserManager.set_visible(MapSet.to_list(shown), state.parser.parser_manager)
      %{state | parser: MingaEditor.State.Parser.record_visible_sent(state.parser, shown)}
    else
      state
    end
  end

  @doc """
  Makes sure the parser knows `buffer`, registering it only when it has no highlight yet.

  Call this when a buffer becomes active or is shown. A headless Editor registers at once. Otherwise the registration is deferred with an `{:ensure_highlight, buffer}` message so the first paint is not blocked, and `ensure_buffer/2` checks again when it runs: two queued ensures of one buffer register it once.
  """
  @spec request_buffer_ensure(EditorState.t(), pid()) :: EditorState.t()
  def request_buffer_ensure(%EditorState{} = state, buffer) when is_pid(buffer) do
    cond do
      Map.has_key?(state.parser.highlighting.highlights, buffer) -> touch_buffer(state, buffer)
      state.frontend.backend == :headless -> ensure_buffer(state, buffer)
      true -> defer_ensure(state, buffer)
    end
  end

  @doc """
  Registers `buffer` unless it already has a highlight or is no longer a live buffer; the handler of `{:ensure_highlight, buffer}`.

  The active buffer goes through `setup_for_buffer/1`, which names its language in *Messages*; any other buffer through `setup_for_buffer_pid/3`.
  """
  @spec ensure_buffer(EditorState.t(), pid()) :: EditorState.t()
  def ensure_buffer(%EditorState{} = state, buffer) when is_pid(buffer) do
    cond do
      Map.has_key?(state.parser.highlighting.highlights, buffer) -> touch_buffer(state, buffer)
      not active_buffer_process?(buffer) -> state
      buffer == state.workspace.buffers.active -> setup_for_buffer(state)
      true -> setup_for_buffer_pid(state, buffer)
    end
  end

  @spec defer_ensure(EditorState.t(), pid()) :: EditorState.t()
  defp defer_ensure(state, buffer) do
    send(self(), {:ensure_highlight, buffer})
    state
  end

  @spec touch_buffer(EditorState.t(), pid()) :: EditorState.t()
  defp touch_buffer(state, buffer) do
    ParserManager.touch_buffer(buffer, state.parser.parser_manager)
    state
  end

  @typedoc "Options for `setup_for_buffer_pid/3`."
  @type setup_opt :: {:syntax, MingaEditor.UI.Theme.syntax()}

  @doc """
  Sets up highlighting for a specific buffer PID that may not be the active buffer.

  Used for non-active buffers that need tree-sitter parsing even when they are not focused. Registers the buffer and inert language configuration with the parser manager, which schedules the initial parse, then initializes editor-owned presentation state.

  ## Options

    * `:syntax` — custom syntax theme map to use instead of the global theme's syntax.
  """
  @spec setup_for_buffer_pid(EditorState.t(), pid(), [setup_opt()]) :: EditorState.t()
  def setup_for_buffer_pid(state, buf_pid, opts \\ [])

  def setup_for_buffer_pid(%EditorState{} = state, buf_pid, opts) when is_pid(buf_pid) do
    filetype = Buffer.filetype(buf_pid)

    case Grammar.language_for_filetype(filetype) do
      {:ok, language} ->
        register_presentation(state, buf_pid, language, Keyword.get(opts, :syntax), [])

      :unsupported ->
        state
    end
  end

  @doc """
  Ensures parser presentation for a newly active buffer after an owner transition.

  The transition can also show buffers that were hidden, in the active window or another one, for example on a tab switch. Each of them asks for the semantic tokens of the text its language server holds, if it kept a synced state it has not requested (`MingaEditor.SemanticTokenSync.buffers_shown/1`). A window a tab switch restores kept its closed folds while it was hidden; those that no fold range of its buffer matches any more open (`retain_shown_folds/1`).
  """
  @spec ensure_active_buffer_presentation(EditorState.t(), pid() | nil) :: EditorState.t()
  def ensure_active_buffer_presentation(%EditorState{} = state, old_buffer) do
    state
    |> reconcile_shown_folds()
    |> ensure_presentation(old_buffer)
    |> SemanticTokenSync.buffers_shown()
  end

  # A hidden window follows no change of its buffer's fold ranges, so the closed folds of the windows on screen are
  # fitted to their buffer's copy (`MingaEditor.Window.reconcile_folds/3`). A buffer with no copy (one evicted while
  # hidden) keeps them until its next registration's first parse publishes its ranges.
  @spec reconcile_shown_folds(EditorState.t()) :: EditorState.t()
  defp reconcile_shown_folds(%EditorState{} = state) do
    windows = state.workspace.windows

    retained =
      for {id, %Window{content: {:buffer, buffer}} = window} <- windows.map,
          {:ok, highlight} <- [fetch_highlight(state, buffer)],
          {ranges, settled?} = fold_state(highlight),
          next = Window.reconcile_folds(window, ranges, settled?),
          next != window,
          into: %{},
          do: {id, next}

    if retained == %{},
      do: state,
      else: %{
        state
        | workspace:
            MingaEditor.Session.State.set_windows(
              state.workspace,
              Windows.set_map(windows, Map.merge(windows.map, retained))
            )
      }
  end

  @spec ensure_presentation(EditorState.t(), pid() | nil) :: EditorState.t()
  defp ensure_presentation(
         %EditorState{workspace: %{buffers: %{active: active_buffer}}} = state,
         old_buffer
       )
       when is_pid(active_buffer) and active_buffer != old_buffer do
    state =
      if active_buffer_process?(active_buffer) do
        request_buffer_ensure(state, active_buffer)
      else
        state
      end

    GuiSearchWorkflow.active_buffer_changed(state)
  end

  defp ensure_presentation(
         %EditorState{workspace: %{buffers: %{active: active_buffer}}} = state,
         old_buffer
       )
       when active_buffer != old_buffer,
       do: GuiSearchWorkflow.active_buffer_changed(state)

  defp ensure_presentation(%EditorState{} = state, _old_buffer), do: state

  @spec active_buffer_process?(pid()) :: boolean()
  defp active_buffer_process?(pid) when is_pid(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} ->
        Keyword.get(dictionary, :"$initial_call") == {Minga.Buffer.Process, :init, 1}

      nil ->
        false
    end
  end

  @doc """
  Requests a full reparse of a specific buffer PID.

  Used after bulk content changes to non-active buffers. The parser manager requests an atomic full snapshot and schedules it through the parse pump.
  """
  @spec request_reparse_buffer(EditorState.t(), pid()) :: EditorState.t()
  def request_reparse_buffer(%EditorState{} = state, buf_pid) when is_pid(buf_pid) do
    ParserManager.request_parse(buf_pid, state.parser.parser_manager)
    state
  end

  # `announce: true` names the language in *Messages*, once per registration that happens.
  @spec register_presentation(
          EditorState.t(),
          pid(),
          String.t(),
          MingaEditor.UI.Theme.syntax() | nil,
          [{:announce, boolean()}]
        ) :: EditorState.t()
  defp register_presentation(state, buf_pid, language, custom_syntax, opts) do
    config = buffer_config(language)

    try do
      _buffer_id =
        ParserManager.register_buffer(buf_pid, config,
          server: state.parser.parser_manager,
          label: parser_label(buf_pid)
        )

      if Keyword.get(opts, :announce, false),
        do: Minga.Log.info(:editor, "Syntax: #{language} (tree-sitter)")

      put_buffer_presentation(state, buf_pid, custom_syntax)
    catch
      :exit, reason ->
        Minga.Log.warning(:port, "Parser registration unavailable: #{inspect(reason)}")
        state
    end
  end

  # The parser manager names the buffer with this when the parser dies on it.
  @spec parser_label(pid()) :: String.t()
  defp parser_label(buf_pid), do: Buffer.file_path(buf_pid) || Buffer.display_name(buf_pid)

  @spec buffer_config(String.t()) :: BufferConfig.t()
  defp buffer_config(language) do
    case Grammar.user_query_dir(language) do
      nil -> %BufferConfig{language: language}
      dir -> buffer_config(language, dir)
    end
  end

  @spec buffer_config(String.t(), String.t()) :: BufferConfig.t()
  defp buffer_config(language, query_dir) do
    %BufferConfig{
      language: language,
      highlight_query: read_query_text(query_dir, "highlights.scm"),
      injection_query: read_query_text(query_dir, "injections.scm"),
      fold_query: read_query_text(query_dir, "folds.scm"),
      textobject_query: read_query_text(query_dir, "textobjects.scm"),
      tags_query: read_query_text(query_dir, "tags.scm")
    }
  end

  # The new registration's copy is empty until the buffer publishes the syntax of its first parse, so the closed folds
  # of the old one open.
  @spec put_buffer_presentation(EditorState.t(), pid(), MingaEditor.UI.Theme.syntax() | nil) ::
          EditorState.t()
  defp put_buffer_presentation(state, buf_pid, custom_syntax) do
    highlight =
      case custom_syntax do
        nil -> Highlight.from_theme(state.appearance.theme)
        syntax -> Highlight.new(syntax)
      end

    state = put_highlight(state, buf_pid, highlight)

    case custom_syntax do
      nil ->
        state

      syntax ->
        %{
          state
          | parser:
              MingaEditor.State.Parser.accept_highlighting(
                state.parser,
                Highlighting.set_syntax_overrides(
                  state.parser.highlighting,
                  Map.put(state.parser.highlighting.syntax_overrides, buf_pid, syntax)
                )
              )
        }
    end
  end

  # A buffer that had a highlight loses its fold ranges, and with them its closed folds, here. Unregistered, the buffer
  # drops its own syntax, injected regions and conceals. The plain highlight has no span, so scheduling prettification
  # clears its prettify conceals too. Face overrides belong to the buffer, not to its parses, so they stay.
  @spec without_syntax(EditorState.t(), pid()) :: EditorState.t()
  defp without_syntax(state, buffer) do
    had_presentation? = Map.has_key?(state.parser.highlighting.highlights, buffer)

    :ok = ParserManager.unregister_buffer(buffer, state.parser.parser_manager)
    state = put_highlight(state, buffer, Highlight.from_theme(state.appearance.theme))

    if had_presentation?, do: PrettifySymbolsEffect.schedule(state, buffer), else: state
  end

  @doc """
  Unregisters a closed buffer from the parser manager and removes its editor-owned presentation state.
  """
  @spec close_buffer(EditorState.t(), pid()) :: EditorState.t()
  def close_buffer(%EditorState{} = state, buffer_pid) do
    :ok = ParserManager.unregister_buffer(buffer_pid, state.parser.parser_manager)

    %{state | parser: MingaEditor.State.Parser.retire_buffer(state.parser, buffer_pid)}
  end

  @spec read_query_text(String.t(), String.t()) :: String.t() | nil
  defp read_query_text(dir, filename) do
    case File.read(Path.join(dir, filename)) do
      {:ok, query_text} -> query_text
      {:error, _reason} -> nil
    end
  end

  @doc """
  Sends a parse_buffer command for the current buffer content.

  Call this after content changes (insert, delete, paste, etc.).
  """
  @spec request_reparse(EditorState.t()) :: EditorState.t()
  def request_reparse(%EditorState{workspace: %{buffers: %{active: nil}}} = state), do: state

  def request_reparse(%EditorState{} = state) when state.workspace.buffers.active != nil do
    ParserManager.request_parse(state.workspace.buffers.active, state.parser.parser_manager)
    state
  end

  # ── LRU eviction ──────────────────────────────────────────────────────────────

  # How often the eviction sweep runs (60 seconds).
  @eviction_check_interval_ms 60_000

  @doc """
  Returns the eviction check interval in milliseconds.
  Used by the Editor to schedule periodic `Process.send_after`.
  """
  @spec eviction_check_interval_ms() :: non_neg_integer()
  def eviction_check_interval_ms, do: @eviction_check_interval_ms

  @doc """
  Touches the last_active_at timestamp for the active buffer.
  Call on every parse, edit, or buffer focus.
  """
  @spec touch_active(EditorState.t()) :: EditorState.t()
  def touch_active(%EditorState{workspace: %{buffers: %{active: nil}}} = state), do: state

  def touch_active(%EditorState{} = state) do
    ParserManager.touch_buffer(state.workspace.buffers.active, state.parser.parser_manager)
    state
  end

  @doc """
  Evicts inactive buffer trees from the Zig parser.

  Buffers whose last_active_at exceeds the TTL are evicted by sending
  close_buffer to the parser (frees tree + source on the Zig side).
  Parser registration is removed; activating the buffer again registers it and requests a fresh full parse.

  The active buffer and any PIDs in `protected_pids` are never evicted.
  """
  @typedoc "Options for `evict_inactive/2`."
  @type evict_opt :: {:protected_pids, [pid()]} | {:ttl_ms, non_neg_integer()}

  @spec evict_inactive(EditorState.t(), [evict_opt()]) :: EditorState.t()
  def evict_inactive(%EditorState{} = state, opts \\ []) do
    ttl_ms = Keyword.get(opts, :ttl_ms, 300_000)
    protected_pids = Keyword.get(opts, :protected_pids, [])
    active = state.workspace.buffers.active
    protected = [active | protected_pids] |> Enum.reject(&is_nil/1) |> Enum.uniq()

    case ParserManager.evict_inactive(protected, ttl_ms, state.parser.parser_manager) do
      {:ok, []} ->
        state

      {:ok, pids} ->
        Minga.Log.debug(
          :editor,
          "Parser LRU: evicted #{Enum.count(pids)} inactive buffer tree(s)"
        )

        Enum.reduce(pids, state, &remove_evicted_presentation(&2, &1))

      {:error, :unavailable} ->
        state
    end
  end

  # Only a buffer no window shows is evicted, and its copy goes with its fold ranges, so no window is pruned here. A
  # window that shows the buffer again keeps its closed folds until the new registration's first parse publishes its
  # ranges, and then keeps those that still match (`put_highlight/3`).
  @spec remove_evicted_presentation(EditorState.t(), pid()) :: EditorState.t()
  defp remove_evicted_presentation(state, buffer_pid) do
    %{state | parser: MingaEditor.State.Parser.retire_buffer(state.parser, buffer_pid)}
  end

  # ── Per-buffer highlight helpers ─────────────────────────────────────────────

  @doc "Returns the highlight data for the active buffer."
  @spec get_active_highlight(EditorState.t()) :: Highlight.t()
  def get_active_highlight(%EditorState{workspace: %{buffers: %{active: nil}}}),
    do: Highlight.new()

  def get_active_highlight(%EditorState{
        parser: %{highlighting: highlighting},
        workspace: %{buffers: %{active: buf}}
      }) do
    Map.get_lazy(highlighting.highlights, buf, &Highlight.new/0)
  end

  @doc "Returns the highlight data for a specific buffer PID."
  @spec get_highlight(EditorState.t(), pid()) :: Highlight.t()
  def get_highlight(%EditorState{parser: %{highlighting: highlighting}}, buf_pid) do
    Map.get_lazy(highlighting.highlights, buf_pid, &Highlight.new/0)
  end

  @doc "Fetches an installed highlight without constructing a default."
  @spec fetch_highlight(EditorState.t(), pid()) :: {:ok, Highlight.t()} | :error
  def fetch_highlight(%EditorState{parser: %{highlighting: highlighting}}, buf_pid) do
    Map.fetch(highlighting.highlights, buf_pid)
  end

  @doc """
  Stores the Editor's copy of a buffer's syntax.

  A new copy that replaces one (a new registration, syntax turned off) continues from the buffer change the old one last heard, so its first parse's fold ranges are carried to the change the windows' closed folds have followed (`Minga.Buffer.Syntax.continue_from/2`).

  When its parser fold ranges, or whether a completed parse settled them, differ from the copy it replaces, the closed folds of every window showing the buffer are fitted to the new ranges (`MingaEditor.State.Windows.reconcile_folds/4`): a completed parse's ranges close the folds they name and open the rest, and withdrawn ranges (a new registration, a parser restart, syntax off) only suspend the closed folds until the next completed parse.
  """
  @spec put_highlight(EditorState.t(), pid(), Highlight.t()) :: EditorState.t()
  def put_highlight(%EditorState{} = state, buf_pid, hl_data) do
    {hl_data, previous} =
      case fetch_highlight(state, buf_pid) do
        {:ok, highlight} -> {Highlight.continue_from(hl_data, highlight), fold_state(highlight)}
        :error -> {hl_data, {[], false}}
      end

    state = %{
      state
      | parser:
          MingaEditor.State.Parser.accept_highlighting(
            state.parser,
            MingaEditor.State.Highlighting.put_highlight(
              state.parser.highlighting,
              buf_pid,
              hl_data
            )
          )
    }

    case fold_state(hl_data) do
      ^previous -> state
      {ranges, settled?} -> reconcile_folds(state, buf_pid, ranges, settled?)
    end
  end

  # The parser's fold ranges of a copy, and whether a completed parse settled them.
  @spec fold_state(Highlight.t()) :: {[FoldRange.t()], boolean()}
  defp fold_state(highlight),
    do: {Highlight.fold_ranges(highlight), Highlight.folds_settled?(highlight)}

  @spec reconcile_folds(EditorState.t(), pid(), [FoldRange.t()], boolean()) :: EditorState.t()
  defp reconcile_folds(state, buf_pid, ranges, settled?) do
    windows = Windows.reconcile_folds(state.workspace.windows, buf_pid, ranges, settled?)
    %{state | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)}
  end

  @doc """
  Returns the ranges `window` can fold by: the fold ranges an extension gave it and the parser's fold ranges of the buffer it shows, from the Editor's copy of its syntax.

  Every reader of a window's fold ranges takes them from here: the fold commands, mouse hit testing and the frame intent the renderer draws.
  """
  @spec fold_ranges(EditorState.t(), Window.t()) :: [FoldRange.t()]
  def fold_ranges(%EditorState{} = state, %Window{} = window),
    do: Window.fold_ranges(window, parser_fold_ranges(state, window))

  @doc """
  Returns the parser's fold ranges of a buffer, or of the buffer a window shows, from the Editor's copy of its syntax. A buffer without a copy, and a window that shows no buffer, have none.
  """
  @spec parser_fold_ranges(EditorState.t(), pid() | Window.t()) :: [FoldRange.t()]
  def parser_fold_ranges(%EditorState{} = state, %Window{content: {:buffer, buffer}})
      when is_pid(buffer),
      do: parser_fold_ranges(state, buffer)

  def parser_fold_ranges(%EditorState{}, %Window{}), do: []

  def parser_fold_ranges(%EditorState{} = state, buffer) when is_pid(buffer) do
    case fetch_highlight(state, buffer) do
      {:ok, highlight} -> Highlight.fold_ranges(highlight)
      :error -> []
    end
  end
end
