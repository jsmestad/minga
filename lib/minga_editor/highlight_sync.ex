defmodule MingaEditor.HighlightSync do
  @moduledoc """
  Synchronizes syntax highlighting between the editor and the tree-sitter parser process.

  Handles sending language/query/parse commands to the parser and processing
  highlight response events back into editor state.
  """

  alias Minga.Buffer
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.GuiSearchWorkflow
  alias MingaEditor.State.Highlighting
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.Manager, as: ParserManager
  alias MingaEditor.SemanticTokenSync
  alias MingaEditor.UI.Highlight
  alias Minga.Language.Grammar

  @doc """
  Sets up highlighting for the current buffer.

  Detects the filetype, sends set_language + set_highlight_query + parse_buffer
  to the Zig port. Call this when a buffer is opened or switched to.
  """
  @spec setup_for_buffer(EditorState.t()) :: EditorState.t()
  def setup_for_buffer(%EditorState{workspace: %{buffers: %{active: nil}}} = state), do: state

  def setup_for_buffer(%EditorState{} = state) do
    filetype = Buffer.filetype(state.workspace.buffers.active)

    case Grammar.language_for_filetype(filetype) do
      {:ok, language} ->
        # Zig compiles embedded queries on first set_language, then reuses them.
        Minga.Log.info(:editor, "Syntax: #{language} (tree-sitter)")
        send_parse_only(state, language)

      :unsupported ->
        put_active_highlight(state, Highlight.from_theme(state.appearance.theme))
    end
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
        send_parse_for_pid(state, buf_pid, language, opts)

      :unsupported ->
        state
    end
  end

  @doc """
  Ensures parser presentation for a newly active buffer after an owner transition.

  The transition can also show buffers that were hidden, in the active window or another one, for example on a tab switch. Each of them asks for the semantic tokens of the text its language server holds, if it kept a synced state it has not requested (`MingaEditor.SemanticTokenSync.buffers_shown/1`).
  """
  @spec ensure_active_buffer_presentation(EditorState.t(), pid() | nil) :: EditorState.t()
  def ensure_active_buffer_presentation(%EditorState{} = state, old_buffer) do
    state
    |> ensure_presentation(old_buffer)
    |> SemanticTokenSync.buffers_shown()
  end

  @spec ensure_presentation(EditorState.t(), pid() | nil) :: EditorState.t()
  defp ensure_presentation(
         %EditorState{workspace: %{buffers: %{active: active_buffer}}} = state,
         old_buffer
       )
       when is_pid(active_buffer) and active_buffer != old_buffer do
    state =
      if active_buffer_process?(active_buffer) do
        ensure_active_buffer_setup(state, active_buffer)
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

  @spec ensure_active_buffer_setup(EditorState.t(), pid()) :: EditorState.t()
  defp ensure_active_buffer_setup(%EditorState{} = state, active_buffer) do
    if Map.has_key?(state.parser.highlighting.highlights, active_buffer) do
      touch_active(state)
    else
      setup_active_buffer_presentation(state)
    end
  end

  @spec active_buffer_process?(pid()) :: boolean()
  defp active_buffer_process?(pid) when is_pid(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} ->
        Keyword.get(dictionary, :"$initial_call") == {Minga.Buffer.Process, :init, 1}

      nil ->
        false
    end
  end

  @spec setup_active_buffer_presentation(EditorState.t()) :: EditorState.t()
  defp setup_active_buffer_presentation(%EditorState{frontend: %{backend: :headless}} = state),
    do: setup_for_buffer(state)

  defp setup_active_buffer_presentation(%EditorState{} = state) do
    send(self(), :setup_highlight)
    state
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

  @spec send_parse_for_pid(EditorState.t(), pid(), String.t(), [setup_opt()]) :: EditorState.t()
  defp send_parse_for_pid(state, buf_pid, language, opts) do
    config = buffer_config(language)

    try do
      correlation =
        ParserManager.register_buffer_correlated(buf_pid, config,
          server: state.parser.parser_manager,
          label: parser_label(buf_pid)
        )

      put_buffer_presentation(state, buf_pid, Keyword.get(opts, :syntax), correlation)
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

  @spec put_buffer_presentation(
          EditorState.t(),
          pid(),
          MingaEditor.UI.Theme.syntax() | nil,
          Minga.Parser.EventCorrelation.t()
        ) :: EditorState.t()
  defp put_buffer_presentation(state, buf_pid, custom_syntax, correlation) do
    highlight =
      case custom_syntax do
        nil -> Highlight.from_theme(state.appearance.theme)
        syntax -> Highlight.new(syntax)
      end
      |> Highlight.correlate(correlation)

    state =
      state
      |> forget_replaced_registration(buf_pid, correlation)
      |> put_highlight(buf_pid, highlight)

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

  # A buffer registered again with the same configuration keeps its generation and its reported regions. A new
  # generation means the parser sees a new buffer, so the regions of the old one no longer describe it.
  @spec forget_replaced_registration(EditorState.t(), pid(), Minga.Parser.EventCorrelation.t()) ::
          EditorState.t()
  defp forget_replaced_registration(state, buf_pid, correlation) do
    case Map.get(state.parser.highlighting.highlights, buf_pid) do
      %Highlight{parser_correlation: %{generation: generation}}
      when generation == correlation.generation ->
        state

      _replaced_or_new ->
        %{state | parser: MingaEditor.State.Parser.forget_injection_ranges(state.parser, buf_pid)}
    end
  end

  @spec send_parse_only(EditorState.t(), String.t()) :: EditorState.t()
  defp send_parse_only(state, language) do
    send_parse_for_pid(state, state.workspace.buffers.active, language, [])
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

  @doc "Stores highlight data for the active buffer."
  @spec put_active_highlight(EditorState.t(), Highlight.t()) :: EditorState.t()
  def put_active_highlight(%EditorState{workspace: %{buffers: %{active: nil}}} = state, _hl_data),
    do: state

  def put_active_highlight(
        %EditorState{workspace: %{buffers: %{active: buf}}} = state,
        hl_data
      ) do
    %{
      state
      | parser:
          MingaEditor.State.Parser.accept_highlighting(
            state.parser,
            MingaEditor.State.Highlighting.put_highlight(
              state.parser.highlighting,
              buf,
              hl_data
            )
          )
    }
  end

  @doc "Stores highlight data for a specific buffer PID."
  @spec put_highlight(EditorState.t(), pid(), Highlight.t()) :: EditorState.t()
  def put_highlight(%EditorState{} = state, buf_pid, hl_data) do
    %{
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
  end
end
