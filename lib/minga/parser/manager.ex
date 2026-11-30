defmodule Minga.Parser.Manager do
  @moduledoc """
  GenServer that manages the tree-sitter parser Port process.

  Spawns the `minga-parser` binary as an Erlang Port with `{:packet, 4}`
  framing. Incoming highlight responses from the parser are decoded and
  forwarded to subscribers. Outgoing highlight commands are encoded and
  sent to the Port.

  This is the parsing counterpart to the frontend manager (which handles rendering). Separating parsing from rendering means every frontend gets syntax highlighting for free, and a parser crash does not kill the renderer.

  The manager owns editor-buffer parser identity, parse admission, and
  sequence-fenced requests in one `Minga.Parser.ParseSync` value.

  ## Crash Recovery

  Every write to the parser is recorded in `Minga.Parser.InFlight` with the work it belongs to, so when the parser exits, its Port fails, or it stops answering, the manager knows exactly what the parser was doing: a buffer's parse, a request for a buffer, a snippet highlight, a setup command, or nothing.

  A parser that stops answering is detected by the stall timer of the unit at the head of that record (10 seconds by default). Its OS process is killed, not only its Port closed, because a parser stuck in grammar code never reads its closed stdin.

  A failure on one buffer's parse quarantines that buffer (`Minga.Parser.BufferRegistration`): it shows no highlights, the `*Messages*` buffer names it, and it is parsed again on its next edit. A failure on a request for a buffer keeps its highlighting and refuses its requests. A failure on a snippet remembers the snippet so it is not highlighted again. Grammar loads and dynamic-grammar configuration are sent again to every restarted parser before buffers are parsed, without announcing the grammars again. Neither counts toward the restart limit. Every other failure does: after five within 30 seconds the manager stops retrying, notifies subscribers that highlighting is disabled, and says to run `:parser-restart`.

  ## Time budgets

  Every parse, request and snippet highlight is sent with a time budget (`Minga.Parser.Budgets`). The parser stops work that runs past it and answers `budget_exceeded`; it stays alive, so nothing restarts and no other buffer loses its tree. A stopped parse quarantines its buffer exactly as a parse death does, strikes included, minus the restart. A stopped request is answered `nil`, and several in a row refuse the buffer's requests. A stopped snippet is remembered like a snippet the parser died on. The stall timer stays the backstop for work no budget can stop: an external scanner, a grammar initializer.

  The manager restarts the Port with exponential backoff (100ms, 200ms, 400ms, ..., capped at 5s). After a successful restart it replays `set_language` + `parse_buffer` for every registered buffer that is not quarantined.

  The manager traps exits, so a Port that fails with an exit signal (a write to a parser that has just died) is handled as a parser failure instead of killing the manager and its quarantine state, and so `terminate/2` kills a parser that still has work in flight when the editor shuts down.

  Subscribers register via `subscribe/1` and receive messages as:

      {:minga_highlight, event}

  where `event` is one of the highlight response types from
  `Minga.Parser.Protocol`.
  """

  use GenServer

  alias Minga.Buffer.SyncSnapshot
  alias Minga.Events
  alias Minga.Language.Registry, as: LanguageRegistry
  alias Minga.Parser.Budgets
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.BufferRegistration
  alias Minga.Parser.BufferRegistry
  alias Minga.Parser.BufferLifecycle
  alias Minga.Parser.EventCorrelation
  alias Minga.Parser.EventRouter
  alias Minga.Parser.InFlight
  alias Minga.Parser.OsProcess
  alias Minga.Parser.ParseSync
  alias Minga.Parser.PortLifecycle
  alias Minga.Parser.PortState
  alias Minga.Parser.Protocol
  alias Minga.Parser.RequestHandler
  alias Minga.Parser.RequestState
  alias Minga.Parser.SnippetState
  alias Minga.Parser.StructuralNavResult

  require Protocol

  # ── Restart constants ──

  @default_highlight_timeout_ms 50
  @default_indent_request_timeout_ms 2_000
  @default_textobject_request_timeout_ms 2_000
  @default_match_item_request_timeout_ms 2_000
  @default_structural_nav_request_timeout_ms 2_000
  @request_client_timeout_slack_ms 50

  @typedoc """
  Options for starting the parser manager.

    * `:os_process`: how a stalled parser's OS process is killed, `{module, context}` implementing `Minga.Parser.OsProcess`.
    * `:stall_timeout_ms`: how long one unit of parser work may run before the parser counts as stalled.
    * `:parse_budget_ms`, `:request_budget_ms`, `:snippet_budget_ms`: the time budgets of `Minga.Parser.Budgets`.
  """
  @type start_opt ::
          {:name, GenServer.name()}
          | {:parser_path, String.t()}
          | {:events_registry, Events.registry()}
          | {:os_process, OsProcess.t()}
          | {:stall_timeout_ms, pos_integer()}
          | Budgets.opt()

  @typedoc "How the parser failed."
  @type failure ::
          {:exit, non_neg_integer()} | {:port_exit, term()} | :stalled

  @typedoc "Synchronous syntax highlight result for a small source snippet: its capture names and per-line records."
  @type highlight_source_result :: Minga.Parser.SnippetState.result()

  @typedoc "Structural navigation result returned by the parser."
  @type structural_nav_result :: StructuralNavResult.t()

  defstruct port: nil,
            work: %ParseSync{},
            snippets: nil,
            subscribers: %{},
            events_registry: Events.default_registry(),
            os_process: {OsProcess.System, nil},
            setup: []

  @type t :: %__MODULE__{
          port: PortState.t(),
          work: ParseSync.t(),
          snippets: SnippetState.t(),
          subscribers: %{pid() => reference()},
          events_registry: Events.registry(),
          os_process: OsProcess.t(),
          setup: [{setup_key(), [binary()]}]
        }

  @typedoc "Names parser setup that every parser process needs: a loaded grammar, or the dynamic-grammar defaults."
  @type setup_key :: {:grammar, String.t()} | :dynamic_grammar

  # ── Client API ──

  @doc "Starts the parser manager."
  @spec start_link([start_opt()]) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Sends a list of encoded highlight command binaries to the parser."
  @spec send_commands(GenServer.server(), [binary()]) :: :ok
  def send_commands(server \\ __MODULE__, commands) when is_list(commands) do
    GenServer.cast(server, {:send_commands, commands})
  end

  @doc "Forces a callback-free full parse request for a registered buffer."
  @spec request_parse(pid(), GenServer.server()) :: :ok
  def request_parse(buffer_pid, server \\ __MODULE__) when is_pid(buffer_pid) do
    GenServer.cast(server, {:request_parse, buffer_pid})
  end

  @doc "Subscribes the calling process to receive highlight events."
  @spec subscribe(GenServer.server()) :: :ok
  def subscribe(server \\ __MODULE__) do
    GenServer.call(server, {:subscribe, self()})
  end

  @doc """
  Loads a tree-sitter grammar from a shared library into the parser.

  Sends the `load_grammar` protocol message and returns immediately.
  The parser responds asynchronously with a `grammar_loaded` event
  that is broadcast to subscribers.

  The manager remembers the load and sends it again to every restarted parser, before any buffer is parsed, so buffers on the grammar keep highlighting across restarts. A load that kills the parser is forgotten.
  """
  @spec load_grammar(String.t(), String.t(), GenServer.server()) :: :ok
  def load_grammar(name, lib_path, server \\ __MODULE__)
      when is_binary(name) and is_binary(lib_path) do
    commands = [Protocol.encode_load_grammar(name, lib_path)]
    GenServer.cast(server, {:send_setup, {:grammar, name}, commands})
  end

  @doc """
  Requests a tree-sitter indent level synchronously.

  Sends a `request_indent` command to the Zig parser and blocks until the
  result arrives. Keystroke-path callers can pass a short timeout; callers fall back to copy-indent if the parser is slow or unavailable.

  Returns a non-negative indent level, or `nil` if the parser is unavailable.
  """
  @spec request_indent(pid(), non_neg_integer()) :: integer() | nil
  @spec request_indent(pid(), non_neg_integer(), GenServer.server()) :: integer() | nil
  @spec request_indent(pid(), non_neg_integer(), GenServer.server(), pos_integer()) ::
          integer() | nil
  def request_indent(buffer_pid, line), do: request_indent(buffer_pid, line, __MODULE__)

  def request_indent(buffer_pid, line, server) do
    request_indent(buffer_pid, line, server, @default_indent_request_timeout_ms)
  end

  def request_indent(buffer_pid, line, server, timeout_ms)
      when is_pid(buffer_pid) and is_integer(line) and line >= 0 and is_integer(timeout_ms) and
             timeout_ms > 0 do
    GenServer.call(
      server,
      {:request_indent, buffer_pid, line, timeout_ms},
      timeout_ms + @request_client_timeout_slack_ms
    )
  catch
    :exit, _ -> nil
  end

  def request_indent(_buffer_pid, _line, _server, _timeout_ms), do: nil

  @doc """
  Requests a tree-sitter text object range synchronously.

  Sends a `request_textobject` command to the Zig parser and blocks until
  the result arrives or the request times out.

  Returns `{start_row, start_col, end_row, end_col}` or `nil` if no match.
  """
  @spec request_textobject(
          pid(),
          non_neg_integer(),
          non_neg_integer(),
          String.t(),
          GenServer.server()
        ) ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()} | nil
  def request_textobject(buffer_pid, row, col, capture_name, server \\ __MODULE__)
      when is_pid(buffer_pid) and is_integer(row) and is_integer(col) and is_binary(capture_name) do
    GenServer.call(
      server,
      {:request_textobject, buffer_pid, row, col, capture_name,
       @default_textobject_request_timeout_ms},
      @default_textobject_request_timeout_ms + @request_client_timeout_slack_ms
    )
  catch
    :exit, _ -> nil
  end

  @doc """
  Requests the start of the next or previous text object of one kind synchronously.

  Like `request_textobject/5`, the request reaches the parser only after the parse that includes every buffer change made before the call, so a motion pressed right after typing sees the edited tree. It then blocks until the answer arrives or the request times out.

  `count` picks the `count`-th target strictly after (`:next`) or before (`:prev`) the position, or the farthest one when fewer exist.

  Returns `{row, col}`, or `nil` when there is no target, the parser is unavailable, or the request times out.
  """
  @spec request_textobject_target(
          pid(),
          non_neg_integer(),
          non_neg_integer(),
          Protocol.textobject_kind(),
          Protocol.textobject_direction(),
          pos_integer(),
          GenServer.server()
        ) :: {non_neg_integer(), non_neg_integer()} | nil
  def request_textobject_target(
        buffer_pid,
        row,
        col,
        kind,
        direction,
        count,
        server \\ __MODULE__
      )
      when is_pid(buffer_pid) and is_integer(row) and row >= 0 and is_integer(col) and col >= 0 and
             Protocol.is_textobject_kind(kind) and direction in [:next, :prev] and
             Protocol.is_textobject_count(count) do
    GenServer.call(
      server,
      {:request_textobject_target, buffer_pid, row, col, kind, direction, count,
       @default_textobject_request_timeout_ms},
      @default_textobject_request_timeout_ms + @request_client_timeout_slack_ms
    )
  catch
    :exit, _ -> nil
  end

  @doc """
  Requests the buffer's tree-sitter document symbols synchronously.

  Fenced like `request_textobject_target/7`: the answer comes from a tree that includes every buffer change made before the call.

  Returns the symbols sorted by position, or `[]` when the language has none, the parser is unavailable, or the request times out.
  """
  @spec request_document_symbols(pid(), GenServer.server()) :: [Minga.Language.Symbol.t()]
  def request_document_symbols(buffer_pid, server \\ __MODULE__) when is_pid(buffer_pid) do
    request = {:request_document_symbols, buffer_pid, @default_textobject_request_timeout_ms}

    case GenServer.call(
           server,
           request,
           @default_textobject_request_timeout_ms + @request_client_timeout_slack_ms
         ) do
      symbols when is_list(symbols) -> symbols
      nil -> []
    end
  catch
    :exit, _ -> []
  end

  @doc """
  Requests the structural match item at the given buffer position synchronously.

  Returns `{row, col}` for the matched delimiter/keyword/tag/quote, or `nil` if no tree-sitter match is available.
  """
  @spec request_match_item(pid(), non_neg_integer(), non_neg_integer(), GenServer.server()) ::
          {non_neg_integer(), non_neg_integer()} | nil
  def request_match_item(buffer_pid, row, col, server \\ __MODULE__)
      when is_pid(buffer_pid) and is_integer(row) and is_integer(col) do
    GenServer.call(
      server,
      {:request_match_item, buffer_pid, row, col, @default_match_item_request_timeout_ms},
      @default_match_item_request_timeout_ms + @request_client_timeout_slack_ms
    )
  catch
    :exit, _ -> nil
  end

  @doc """
  Requests structural AST navigation synchronously.

  Action values are `0` for parent, `1` for first child, `2` for next sibling, and `3` for previous sibling. `16 + n` names the n-th meaningful named ancestor of the deepest named node at the point; see `request_syntax_ancestor/5`.

  Returns `%Minga.Parser.StructuralNavResult{}` for the target node, or `nil` if no target exists or the parser is unavailable.
  """
  @spec request_structural_nav(
          pid(),
          non_neg_integer(),
          non_neg_integer(),
          Protocol.structural_nav_action(),
          GenServer.server()
        ) :: structural_nav_result() | nil
  def request_structural_nav(buffer_pid, row, col, action, server \\ __MODULE__)
      when is_pid(buffer_pid) and is_integer(row) and is_integer(col) and is_integer(action) and
             (action in 0..3 or action in 16..255) do
    GenServer.call(
      server,
      {:request_structural_nav, buffer_pid, row, col, action,
       @default_structural_nav_request_timeout_ms},
      @default_structural_nav_request_timeout_ms + @request_client_timeout_slack_ms
    )
  catch
    :exit, _ -> nil
  end

  @doc """
  Returns the syntax node `depth` levels out from the deepest named node at a point.

  Depth `0` is the node itself and depth `n` its n-th meaningful named parent. Returns `nil` past the outermost node below the root, or when the parser is unavailable. Smart selection walks the depths outward when no language server serves the buffer.
  """
  @spec request_syntax_ancestor(
          pid(),
          non_neg_integer(),
          non_neg_integer(),
          0..239,
          GenServer.server()
        ) :: structural_nav_result() | nil
  def request_syntax_ancestor(buffer_pid, row, col, depth, server \\ __MODULE__)
      when is_integer(depth) and depth >= 0 and depth <= 239,
      do: request_structural_nav(buffer_pid, row, col, Protocol.ancestor_action(depth), server)

  @doc "Configures the parser's default dynamic-grammar language and queries; restarted parsers are configured again."
  @spec configure_dynamic_grammar(
          String.t(),
          String.t() | nil,
          String.t() | nil,
          GenServer.server()
        ) :: :ok
  def configure_dynamic_grammar(
        language,
        highlight_query,
        injection_query,
        server \\ __MODULE__
      )
      when is_binary(language) do
    commands =
      [Protocol.encode_set_language(0, language)]
      |> append_query(highlight_query, &Protocol.encode_set_highlight_query(0, &1))
      |> append_query(injection_query, &Protocol.encode_set_injection_query(0, &1))

    GenServer.cast(server, {:send_setup, :dynamic_grammar, commands})
  end

  @typedoc """
  Options for `register_buffer/3`.

    * `:label`: the name messages use for the buffer, such as its file path. It is not part of the registration's identity.
  """
  @type register_opt :: {:server, GenServer.server()} | {:label, String.t() | nil}

  @doc """
  Registers a buffer through `register_buffer_correlated/3` and returns its parser buffer ID.

  A convenience for callers that need the ID rather than the correlation; it registers exactly as `register_buffer_correlated/3` does.
  """
  @spec register_buffer(pid(), BufferConfig.t(), [register_opt()]) :: pos_integer()
  def register_buffer(buffer_pid, %BufferConfig{} = config, opts \\ []) when is_pid(buffer_pid) do
    _correlation = register_buffer_correlated(buffer_pid, config, opts)
    GenServer.call(Keyword.get(opts, :server, __MODULE__), {:buffer_id, buffer_pid})
  end

  @doc """
  Registers a buffer and returns editor-facing event correlation metadata.

  Register on file events only: opening a buffer, changing its file type or path, or reloading its queries. Every registration, including one with the configuration the buffer already has, starts the buffer's parser state over and schedules a full parse whose results the returned correlation accepts. A quarantined buffer stays quarantined and is sent `{:syntax_unavailable, buffer, generation}` again.
  """
  @spec register_buffer_correlated(pid(), BufferConfig.t(), [register_opt()]) ::
          EventCorrelation.t()
  def register_buffer_correlated(buffer_pid, %BufferConfig{} = config, opts \\ [])
      when is_pid(buffer_pid) do
    server = Keyword.get(opts, :server, __MODULE__)
    label = Keyword.get(opts, :label)
    GenServer.call(server, {:register_buffer_correlated, buffer_pid, config, label})
  end

  @doc "Returns the parser buffer ID for an editor buffer, or `nil` when unregistered."
  @spec buffer_id(pid(), GenServer.server()) :: pos_integer() | nil
  def buffer_id(buffer_pid, server \\ __MODULE__) when is_pid(buffer_pid) do
    GenServer.call(server, {:buffer_id, buffer_pid})
  catch
    :exit, reason -> log_unavailable(:buffer_id, reason, nil)
  end

  @doc "Resolves a parser buffer ID to its live editor buffer PID."
  @spec resolve_buffer(non_neg_integer(), GenServer.server()) :: pid() | nil
  def resolve_buffer(buffer_id, server \\ __MODULE__) when is_integer(buffer_id) do
    GenServer.call(server, {:resolve_buffer, buffer_id})
  catch
    :exit, reason -> log_unavailable(:resolve_buffer, reason, nil)
  end

  @doc "Refreshes the parser activity timestamp for a registered buffer."
  @spec touch_buffer(pid(), GenServer.server()) :: :ok
  def touch_buffer(buffer_pid, server \\ __MODULE__) when is_pid(buffer_pid) do
    GenServer.cast(server, {:touch_buffer, buffer_pid})
  end

  @doc """
  Unregisters an editor buffer and closes its parser tree when one exists.

  The operation is idempotent: metadata and activity are removed even when the buffer has no parser ID.
  """
  @spec unregister_buffer(pid(), GenServer.server()) :: :ok
  def unregister_buffer(buffer_pid, server \\ __MODULE__) when is_pid(buffer_pid) do
    GenServer.call(server, {:unregister_buffer, buffer_pid})
  catch
    :exit, reason -> log_unavailable(:unregister_buffer, reason, :ok)
  end

  @doc "Evicts stale parser trees except for explicitly protected buffers and returns an explicit availability result."
  @spec evict_inactive([pid()], non_neg_integer(), GenServer.server()) ::
          {:ok, [pid()]} | {:error, :unavailable}
  def evict_inactive(protected_pids, ttl_ms, server \\ __MODULE__)
      when is_list(protected_pids) and is_integer(ttl_ms) and ttl_ms >= 0 do
    {:ok, GenServer.call(server, {:evict_inactive, protected_pids, ttl_ms})}
  catch
    :exit, reason -> log_unavailable(:evict_inactive, reason, {:error, :unavailable})
  end

  @doc """
  Manually restarts the parser Port and re-syncs all tracked buffers.

  Resets the give-up state so retries are possible again. Returns `:ok`
  if the Port was successfully started, `{:error, reason}` otherwise.
  """
  @spec restart(GenServer.server()) :: :ok | {:error, :binary_not_found}
  def restart(server \\ __MODULE__) do
    GenServer.call(server, :restart)
  end

  @doc """
  Returns whether the parser is currently available (Port is open).
  """
  @spec available?(GenServer.server()) :: boolean()
  def available?(server \\ __MODULE__) do
    GenServer.call(server, :available?)
  catch
    :exit, _ -> false
  end

  @doc """
  Syntax-highlights a small source snippet synchronously.

  This is intended for UI snippets such as hover popup code blocks. It uses a fresh internal buffer ID, applies the language's highlight query, parses the source, and waits up to `:timeout` milliseconds for the highlight names and the per-line records (`highlight_line_spans`). Unsupported languages, parser unavailability, and timeouts are explicit non-raising fallback results.
  """
  @spec highlight_source(String.t(), String.t(), keyword()) :: highlight_source_result()
  def highlight_source(language, source, opts \\ [])
      when is_binary(language) and is_binary(source) and is_list(opts) do
    server = Keyword.get(opts, :server, __MODULE__)

    # Resolve short/alternate fence labels (e.g. "js", "c++", "py3") to the
    # canonical grammar name we ship before reading the query or parsing.
    grammar = LanguageRegistry.canonical_grammar(language)

    timeout =
      normalize_highlight_timeout(Keyword.get(opts, :timeout, @default_highlight_timeout_ms))

    GenServer.call(server, {:highlight_source, grammar, source, timeout}, timeout + 100)
  catch
    :exit, {:timeout, _call} ->
      :timeout

    :exit, {:noproc, _call} ->
      :unavailable

    :exit, reason ->
      Minga.Log.warning(:port, "Parser: snippet highlight request failed: #{inspect(reason)}")
      :unavailable
  end

  @spec normalize_highlight_timeout(term()) :: non_neg_integer()
  defp normalize_highlight_timeout(timeout) when is_integer(timeout) and timeout >= 0, do: timeout
  defp normalize_highlight_timeout(_timeout), do: @default_highlight_timeout_ms

  # ── Server Callbacks ──

  @impl true
  @spec init(keyword()) :: {:ok, t()}
  def init(opts) do
    Minga.Telemetry.StartupTimer.mark(:parser_port_spawn)
    Process.flag(:trap_exit, true)
    parser_path = Keyword.get(opts, :parser_path, default_parser_path())
    events_registry = Keyword.get(opts, :events_registry, Events.default_registry())
    :ok = Events.subscribe(:buffer_changed, events_registry)

    state = %__MODULE__{
      port: PortState.new(parser_path),
      work: ParseSync.new(Keyword.get(opts, :stall_timeout_ms, 10_000), Budgets.new(opts)),
      snippets: SnippetState.new(),
      events_registry: events_registry,
      os_process: Keyword.get_lazy(opts, :os_process, &OsProcess.configured/0)
    }

    state = install_port_start(state, PortLifecycle.start(parser_path))
    Minga.Telemetry.StartupTimer.mark(:parser_port_ready)
    {:ok, state}
  end

  @impl true
  def handle_call({:subscribe, pid}, _from, state) do
    subscribers = monitor_subscriber(state.subscribers, pid)
    {:reply, :ok, %{state | subscribers: subscribers}}
  end

  def handle_call({:request_indent, buffer, line, timeout}, from, state) do
    enqueue_request(state, buffer, from, timeout, fn id, request_id ->
      Protocol.encode_request_indent(id, request_id, line)
    end)
  end

  def handle_call({:request_textobject, buffer, row, col, capture, timeout}, from, state) do
    enqueue_request(state, buffer, from, timeout, fn id, request_id ->
      Protocol.encode_request_textobject(id, request_id, row, col, capture)
    end)
  end

  def handle_call(
        {:request_textobject_target, buffer, row, col, kind, direction, count, timeout},
        from,
        state
      ) do
    enqueue_request(state, buffer, from, timeout, fn id, request_id ->
      Protocol.encode_request_textobject_target(id, request_id, row, col, kind, direction, count)
    end)
  end

  def handle_call({:request_document_symbols, buffer, timeout}, from, state) do
    enqueue_request(state, buffer, from, timeout, fn id, request_id ->
      Protocol.encode_request_document_symbols(id, request_id)
    end)
  end

  def handle_call({:request_match_item, buffer, row, col, timeout}, from, state) do
    enqueue_request(state, buffer, from, timeout, fn id, request_id ->
      Protocol.encode_request_match_item(id, request_id, row, col)
    end)
  end

  def handle_call({:request_structural_nav, buffer, row, col, action, timeout}, from, state) do
    enqueue_request(state, buffer, from, timeout, fn id, request_id ->
      Protocol.encode_request_structural_nav(id, request_id, row, col, action)
    end)
  end

  def handle_call(
        {:highlight_source, _language, _source, _timeout},
        _from,
        %{port: %{handle: nil}} = state
      ),
      do: {:reply, :unavailable, state}

  def handle_call({:highlight_source, language, source, timeout}, from, state) do
    case EventRouter.start_highlight(
           language,
           source,
           timeout,
           from,
           state.port.handle,
           state.snippets,
           state.work
         ) do
      {:noreply, snippets, work} ->
        {:noreply, %{state | snippets: snippets, work: work}}

      {:reply, result, snippets, work} ->
        {:reply, result, %{state | snippets: snippets, work: work}}
    end
  end

  def handle_call(:restart, _from, state), do: handle_manual_restart(state)

  def handle_call(:available?, _from, state),
    do: {:reply, state.port.handle != nil and state.port.ready?, state}

  # The reply is the correlation of the reset registration, which the caller's fresh presentation waits on. A
  # quarantined buffer is not parsed, so it is told again that it has no highlights. The caller installs its fresh
  # presentation before it reads that signal: it is blocked in this call while the signal is sent.
  def handle_call({:register_buffer_correlated, buffer, config, label}, _from, state) do
    {_buffer_id, work} =
      BufferLifecycle.register(state.work, state.port.handle, buffer, config, label)

    {:ok, registration} = BufferRegistry.fetch(work.buffers, buffer)

    if BufferRegistration.quarantined?(registration),
      do: show_unhighlighted(state, buffer, registration)

    work = ParseSync.pump(work, state.port.handle, buffer)
    {:reply, BufferRegistration.completed_correlation(registration), %{state | work: work}}
  end

  def handle_call({:buffer_id, buffer}, _from, state),
    do: {:reply, BufferRegistry.buffer_id(state.work.buffers, buffer), state}

  def handle_call({:resolve_buffer, buffer_id}, _from, state),
    do: {:reply, BufferRegistry.resolve(state.work.buffers, buffer_id), state}

  def handle_call({:unregister_buffer, buffer}, _from, state),
    do: {:reply, :ok, unregister_buffer_state(state, buffer)}

  def handle_call({:evict_inactive, protected, ttl_ms}, _from, state) do
    {evicted, work} =
      BufferLifecycle.evict_inactive(state.work, state.port.handle, protected, ttl_ms)

    {:reply, evicted, %{state | work: work}}
  end

  @impl true
  def handle_cast({:send_commands, _commands}, %{port: %{handle: nil}} = state),
    do: {:noreply, state}

  def handle_cast({:send_commands, commands}, state) do
    case PortLifecycle.write_unit(state.port.handle, state.work.in_flight, :command, commands) do
      {:ok, in_flight} ->
        {:noreply, %{state | work: ParseSync.put_in_flight(state.work, in_flight)}}

      :closed ->
        Minga.Log.warning(:port, "Parser: command write found the Port closed; awaiting its exit")
        {:noreply, state}
    end
  end

  def handle_cast({:send_setup, key, commands}, state) do
    state = %{state | setup: List.keystore(state.setup, key, 0, {key, commands})}
    {:noreply, write_setup(state, key, commands)}
  end

  def handle_cast({:request_parse, buffer}, state) do
    work = ParseSync.force_parse(state.work, state.port.handle, buffer)
    {:noreply, %{state | work: work}}
  end

  def handle_cast({:touch_buffer, buffer}, state) do
    buffers = BufferLifecycle.touch(state.work.buffers, buffer)
    {:noreply, %{state | work: ParseSync.put_buffers(state.work, buffers)}}
  end

  @impl true
  def handle_info(
        {:minga_event, :buffer_changed,
         %Events.BufferChangedEvent{buffer: buffer, sequence: sequence}},
        state
      ) do
    work = ParseSync.mark_dirty(state.work, state.port.handle, buffer, sequence)
    {:noreply, %{state | work: work}}
  end

  def handle_info({:buffer_sync_snapshot, %SyncSnapshot{} = snapshot}, state) do
    case ParseSync.handle_snapshot(state.work, state.port.handle, snapshot) do
      {:port_write_failed, work} ->
        {:noreply, %{state | work: work}}

      %ParseSync{} = work ->
        {:noreply, %{state | work: work}}
    end
  end

  def handle_info({port, {:data, data}}, %{port: %{handle: port}} = state) do
    case EventRouter.route(data, port, state.work, state.snippets, state.subscribers) do
      {work, snippets} ->
        {:noreply, %{state | work: work, snippets: snippets}}

      {:held, {buffer, registration, cause}, work, snippets} ->
        state = %{state | work: work, snippets: snippets}
        announce_contained(state, buffer, registration, cause)
        {:noreply, state}
    end
  end

  def handle_info({port, {:exit_status, status}}, %{port: %{handle: port}} = state),
    do: {:noreply, handle_parser_failure(state, {:exit, status})}

  # A write to a parser that has just died fails the Port with an exit signal and no exit status.
  # A write that finds the Port closed attributes nothing.
  # The Port's exit status or exit signal is still in the mailbox, behind every answer the Port delivered.
  # Only that message knows what was still unanswered.
  def handle_info({:EXIT, port, reason}, %{port: %{handle: port}} = state) when is_port(port),
    do: {:noreply, handle_parser_failure(state, {:port_exit, reason})}

  # Trapping exits must not hide the death of a linked process, such as the events registry partition that holds
  # the `:buffer_changed` subscription. The manager stops with that reason so its supervisor starts it afresh.
  def handle_info({:EXIT, pid, reason}, state) when is_pid(pid), do: {:stop, reason, state}

  def handle_info({:parser_stalled, barrier_id}, state) do
    if InFlight.stalled?(state.work.in_flight, barrier_id),
      do: {:noreply, handle_parser_failure(state, :stalled)},
      else: {:noreply, state}
  end

  def handle_info(:restart_parser, state), do: handle_scheduled_restart(state)

  def handle_info({:highlight_source_timeout, buffer_id}, state) do
    {snippets, work} =
      EventRouter.timeout_highlight(buffer_id, state.port.handle, state.snippets, state.work)

    {:noreply, %{state | snippets: snippets, work: work}}
  end

  def handle_info({:request_timeout, request_id}, state) do
    {:noreply, requests} = RequestHandler.reply(state.work.requests, request_id, nil)
    {:noreply, %{state | work: ParseSync.put_requests(state.work, requests)}}
  end

  def handle_info({:buffer_request_timeout, token}, state) do
    requests = RequestHandler.timeout(state.work.requests, token)
    {:noreply, %{state | work: ParseSync.put_requests(state.work, requests)}}
  end

  def handle_info({:parse_admission_timeout, buffer, token}, state),
    do: handle_parse_timeout(ParseSync.handle_timeout(state.work, buffer, token), buffer, state)

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    state = handle_buffer_down(state, pid, ref)
    {:noreply, %{state | subscribers: remove_down_subscriber(state.subscribers, pid, ref)}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  @spec terminate(term(), t()) :: :ok
  def terminate(_reason, state) do
    PortLifecycle.stop(
      state.port.handle,
      state.port.os_pid,
      state.work.in_flight,
      state.os_process
    )
  end

  @spec enqueue_request(
          t(),
          pid(),
          GenServer.from(),
          pos_integer(),
          RequestState.command_builder()
        ) ::
          {:noreply, t()} | {:reply, nil, t()}
  defp enqueue_request(state, buffer, from, timeout, builder) do
    case RequestHandler.enqueue(
           state.port.handle,
           state.work.buffers,
           state.work.requests,
           buffer,
           from,
           timeout,
           builder
         ) do
      {:noreply, requests} ->
        {:noreply, %{state | work: ParseSync.put_requests(state.work, requests)}}

      {:reply, nil, requests} ->
        {:reply, nil, %{state | work: ParseSync.put_requests(state.work, requests)}}
    end
  end

  @spec unregister_buffer_state(t(), pid()) :: t()
  defp unregister_buffer_state(state, buffer) do
    work = BufferLifecycle.unregister(state.work, state.port.handle, buffer)
    %{state | work: work}
  end

  @spec handle_buffer_down(t(), pid(), reference()) :: t()
  defp handle_buffer_down(state, pid, ref) do
    case BufferLifecycle.handle_down(state.work, state.port.handle, pid, ref) do
      :ignored -> state
      work -> %{state | work: work}
    end
  end

  @spec handle_manual_restart(t()) :: {:reply, :ok | {:error, :binary_not_found}, t()}
  defp handle_manual_restart(state) do
    port_state = PortState.reset_restart_policy(state.port)

    :ok =
      PortLifecycle.stop(
        port_state.handle,
        port_state.os_pid,
        state.work.in_flight,
        state.os_process
      )

    state = fail_pending(state)
    work = state.work |> ParseSync.port_lost() |> ParseSync.release_holds()
    state = %{state | work: work}

    case PortLifecycle.manual_restart(nil, port_state.parser_path) do
      {:restarted, handle, os_pid} ->
        state = %{state | port: PortState.restarted(port_state, handle, os_pid)}
        {:reply, :ok, finish_restart(state)}

      :unavailable ->
        {:reply, {:error, :binary_not_found}, %{state | port: PortState.closed(port_state)}}
    end
  end

  @spec handle_scheduled_restart(t()) :: {:noreply, t()}
  defp handle_scheduled_restart(state) do
    case PortLifecycle.attempt_restart(
           state.port.gave_up?,
           state.port.handle,
           state.port.parser_path
         ) do
      {:restarted, handle, os_pid} ->
        state = %{state | port: PortState.restarted(state.port, handle, os_pid)}
        {:noreply, finish_restart(state)}

      :unavailable ->
        {:noreply, schedule_restart(state)}

      :unchanged ->
        {:noreply, state}
    end
  end

  # Every other buffer is parsed again.
  # A quarantined buffer is told it has no highlights after the editor learns of the restart.
  # The editor then drops its old colors instead of keeping them frozen on a buffer nothing reparses.
  @spec finish_restart(t()) :: t()
  defp finish_restart(state) do
    state =
      Enum.reduce(state.setup, state, fn {key, commands}, state ->
        write_setup(state, {:replay, key}, commands)
      end)

    state = %{state | work: ParseSync.restart_pumps(state.work, state.port.handle)}
    broadcast(state.subscribers, {:minga_highlight, :parser_restarted})

    state.work.buffers
    |> BufferRegistry.quarantined()
    |> Enum.each(fn {buffer, registration} -> show_unhighlighted(state, buffer, registration) end)

    state
  end

  # Not a parse result: an empty result is compared with the editor's line store by change sequence, and the editor
  # can have applied edits this manager has not seen yet, which would drop it. This signal clears unconditionally for
  # the registration's generation, and the next real result follows the usual rules.
  @spec show_unhighlighted(t(), pid(), BufferRegistration.t()) :: :ok
  defp show_unhighlighted(state, buffer, registration) do
    broadcast(
      state.subscribers,
      {:minga_highlight, {:syntax_unavailable, buffer, registration.generation}}
    )
  end

  # The unit at the head of the in-flight record is exactly the work the parser was doing when it failed.
  @spec handle_parser_failure(t(), failure()) :: t()
  defp handle_parser_failure(state, failure) do
    log_failure(failure)
    culprit = InFlight.head(state.work.in_flight)

    if failure == :stalled,
      do: PortLifecycle.kill(state.port.handle, state.port.os_pid, state.os_process)

    state = fail_pending(state)
    :ok = PortLifecycle.close(state.port.handle)
    state = %{state | work: ParseSync.port_lost(state.work), port: PortState.closed(state.port)}

    if crash?(failure), do: broadcast(state.subscribers, {:minga_highlight, :parser_crashed})

    contain(state, culprit, failure)
  end

  @spec contain(t(), {InFlight.barrier_id(), InFlight.owner()} | :idle, failure()) :: t()
  defp contain(state, :idle, _failure), do: schedule_restart(state)
  defp contain(state, {_barrier_id, :command}, _failure), do: schedule_restart(state)

  # Setup that kills the parser is not sent to the next one, or every restart would die on it. A replay is setup too.
  defp contain(state, {barrier_id, {:replay, key}}, failure),
    do: contain(state, {barrier_id, {:setup, key}}, failure)

  defp contain(state, {_barrier_id, {:setup, key}}, failure) do
    text =
      "Parser #{failure_verb(failure)} while #{setup_activity(key)}; it is not sent to the parser again."

    Minga.Log.error(:port, text)

    Events.broadcast(
      :log_message,
      %Events.LogMessageEvent{text: text, level: :warning},
      state.events_registry
    )

    schedule_restart(%{state | setup: List.keydelete(state.setup, key, 0)})
  end

  # The parser reported this unit's work stopped by its budget, and its buffer or snippet was held for it then. Only
  # the barrier answer was outstanding, so the failure is not charged to that work again: one stop, one strike.
  defp contain(state, {_barrier_id, {:reported, owner}}, failure) do
    Minga.Log.warning(
      :port,
      "Parser #{failure_verb(failure)} after stopping #{inspect(owner)} for its time budget; restarting"
    )

    schedule_contained_restart(state)
  end

  defp contain(state, {_barrier_id, {:snippet, {language, _hash} = key}}, failure) do
    Minga.Log.warning(
      :port,
      "Parser #{failure_verb(failure)} while highlighting a #{language} snippet; it stays unhighlighted"
    )

    state = %{state | snippets: SnippetState.strike(state.snippets, key)}
    schedule_contained_restart(state)
  end

  defp contain(state, {_barrier_id, owner}, failure) do
    case ParseSync.hold(state.work, owner) do
      {:held, buffer, registration, work} ->
        announce_hold(state, buffer, registration, owner, failure)
        schedule_contained_restart(%{state | work: work})

      :not_registered ->
        schedule_contained_restart(state)
    end
  end

  @spec announce_hold(t(), pid(), BufferRegistration.t(), InFlight.owner(), failure()) :: :ok
  defp announce_hold(state, buffer, registration, owner, failure) do
    name = registration.label || "a buffer"

    Minga.Log.warning(
      :port,
      "Parser: holding #{inspect(buffer)} (#{name}) after #{inspect(failure)} on #{inspect(owner)}, " <>
        "strike #{registration.strikes}"
    )

    Events.broadcast(
      :log_message,
      %Events.LogMessageEvent{
        text: hold_message(owner, registration, name, failure),
        level: :warning
      },
      state.events_registry
    )
  end

  @spec hold_message(InFlight.owner(), BufferRegistration.t(), String.t(), failure()) ::
          String.t()
  defp hold_message({:request, _buffer, _generation, _sequence}, _registration, name, failure) do
    "Parser #{failure_verb(failure)} while answering a request for #{name}. " <>
      "Its highlighting is kept, but indent, text objects and structural motions for this file are off " <>
      "until you reopen it or run :parser-restart."
  end

  defp hold_message(
         _parse,
         %BufferRegistration{phase: {:quarantined, :until_restart}},
         name,
         failure
       ) do
    "Parser #{failure_verb(failure)} #{BufferRegistration.max_strikes()} times in a row on #{name}. " <>
      "Highlighting stays off for this file until you reopen it or run :parser-restart."
  end

  defp hold_message(_parse, _registration, name, failure) do
    "Parser #{failure_verb(failure)} while parsing #{name}. " <>
      "Highlighting is off for this file until its next edit; other files keep theirs."
  end

  # A hold the parser survived: its work ran past the budget, or ended without finishing. Nothing restarts, so a
  # quarantined buffer is told at once that it has no highlights.
  @spec announce_contained(t(), pid(), BufferRegistration.t(), ParseSync.contained_cause()) :: :ok
  defp announce_contained(state, buffer, registration, cause) do
    name = registration.label || "a buffer"

    Minga.Log.warning(
      :port,
      "Parser: holding #{inspect(buffer)} (#{name}) after #{cause}, strike #{registration.strikes}"
    )

    Events.broadcast(
      :log_message,
      %Events.LogMessageEvent{
        text: contained_message(cause, registration, name, state.work.budgets),
        level: :warning
      },
      state.events_registry
    )

    if BufferRegistration.quarantined?(registration),
      do: show_unhighlighted(state, buffer, registration),
      else: :ok
  end

  @spec contained_message(
          ParseSync.contained_cause(),
          BufferRegistration.t(),
          String.t(),
          Budgets.t()
        ) :: String.t()
  defp contained_message(
         :over_budget,
         %BufferRegistration{phase: {:quarantined, :until_restart}},
         name,
         budgets
       ) do
    "Parser could not finish #{name} #{BufferRegistration.max_strikes()} times in a row; " <>
      "the last parse took longer than #{Budgets.describe(budgets.parse_ms)}, " <>
      "so highlighting stays off for this file. To highlight files this large, raise the parse budget: " <>
      "config :minga, parser_budgets: [parse_budget_ms: #{budgets.parse_ms * 3}]"
  end

  defp contained_message(:over_budget, _registration, name, budgets) do
    "Parser took longer than #{Budgets.describe(budgets.parse_ms)} to parse #{name} and stopped. " <>
      "Highlighting is off for this file until its next edit; other files keep theirs."
  end

  defp contained_message(:incomplete, _registration, name, _budgets) do
    "Parser ended #{BufferRegistration.max_abandons()} parses of #{name} in a row without finishing them. " <>
      "Highlighting is off for this file until its next edit; other files keep theirs."
  end

  defp contained_message(:slow_requests, _registration, name, budgets) do
    "Parser took longer than #{Budgets.describe(budgets.request_ms)} on " <>
      "#{BufferRegistration.max_slow_requests()} requests in a row for #{name}. " <>
      "Its highlighting is kept, but indent, text objects and structural motions for this file are off " <>
      "until you reopen it." <> request_budget_advice(budgets.request_ms)
  end

  # A request budget helps only up to the editor's wait for the answer, the request timeout.
  @spec request_budget_advice(Budgets.milliseconds()) :: String.t()
  defp request_budget_advice(request_ms)
       when request_ms < @default_textobject_request_timeout_ms do
    " To allow slower requests, raise the request budget, at most to the editor's " <>
      "#{Budgets.describe(@default_textobject_request_timeout_ms)} wait: " <>
      "config :minga, parser_budgets: [request_budget_ms: #{@default_textobject_request_timeout_ms}]"
  end

  defp request_budget_advice(_request_ms), do: ""

  @spec setup_activity(setup_key()) :: String.t()
  defp setup_activity({:grammar, name}), do: "loading the grammar #{name}"
  defp setup_activity(:dynamic_grammar), do: "configuring the dynamic grammar"

  # A write that finds the Port closed waits for the Port's exit message, which attributes the failure.
  @spec write_setup(t(), setup_key() | {:replay, setup_key()}, [binary()]) :: t()
  defp write_setup(state, {:replay, _key} = owner, commands),
    do: write_setup_unit(state, owner, commands)

  defp write_setup(state, key, commands), do: write_setup_unit(state, {:setup, key}, commands)

  @spec write_setup_unit(t(), InFlight.owner(), [binary()]) :: t()
  defp write_setup_unit(state, owner, commands) do
    case PortLifecycle.write_unit(
           state.port.handle,
           state.work.in_flight,
           owner,
           commands
         ) do
      {:ok, in_flight} -> %{state | work: ParseSync.put_in_flight(state.work, in_flight)}
      :closed -> state
    end
  end

  @spec failure_verb(failure()) :: String.t()
  defp failure_verb(:stalled), do: "stopped answering"
  defp failure_verb(_failure), do: "crashed"

  @spec crash?(failure()) :: boolean()
  defp crash?({:exit, 0}), do: false
  defp crash?(_failure), do: true

  @spec log_failure(failure()) :: :ok
  defp log_failure({:exit, 0}), do: Minga.Log.warning(:port, "Parser process exited unexpectedly")

  defp log_failure({:exit, status}),
    do: Minga.Log.error(:port, "Parser process crashed (exit status #{status})")

  defp log_failure({:port_exit, reason}),
    do: Minga.Log.error(:port, "Parser Port failed: #{inspect(reason)}")

  defp log_failure(:stalled),
    do: Minga.Log.error(:port, "Parser stopped answering; killing it and restarting")

  @spec fail_pending(t()) :: t()
  defp fail_pending(state) do
    {requests, snippets} = PortLifecycle.fail_pending(state.work.requests, state.snippets)
    %{state | work: ParseSync.put_requests(state.work, requests), snippets: snippets}
  end

  @spec schedule_contained_restart(t()) :: t()
  defp schedule_contained_restart(state) do
    state.port.gave_up?
    |> PortLifecycle.schedule_contained_restart(
      state.port.restart_timestamps,
      state.port.backoff_ms
    )
    |> install_schedule(state)
  end

  @spec schedule_restart(t()) :: t()
  defp schedule_restart(state) do
    state.port.gave_up?
    |> PortLifecycle.schedule_restart(
      state.port.restart_timestamps,
      state.port.backoff_ms,
      state.subscribers,
      state.events_registry
    )
    |> install_schedule(state)
  end

  @spec install_schedule(PortLifecycle.schedule_result(), t()) :: t()
  defp install_schedule(result, state) do
    case result do
      :unchanged ->
        state

      {:scheduled, timestamps, next_backoff} ->
        %{state | port: PortState.scheduled(state.port, timestamps, next_backoff)}

      {:gave_up, timestamps} ->
        %{state | port: PortState.gave_up(state.port, timestamps)}
    end
  end

  @spec install_port_start(t(), PortLifecycle.start_result()) :: t()
  defp install_port_start(state, {:ok, handle, os_pid}),
    do: %{state | port: PortState.opened(state.port, handle, os_pid)}

  defp install_port_start(state, :unavailable), do: state

  @spec handle_parse_timeout(ParseSync.timeout_result(), pid(), t()) :: {:noreply, t()}
  defp handle_parse_timeout(:ok, _buffer, state), do: {:noreply, state}

  defp handle_parse_timeout(:drop_buffer, buffer, state) do
    {:noreply, unregister_buffer_state(state, buffer)}
  end

  @spec append_query([binary()], String.t() | nil, (String.t() -> binary())) :: [binary()]
  defp append_query(commands, nil, _encoder), do: commands
  defp append_query(commands, query, encoder), do: List.insert_at(commands, -1, encoder.(query))

  @spec monitor_subscriber(%{pid() => reference()}, pid()) :: %{pid() => reference()}
  defp monitor_subscriber(subscribers, pid) do
    case Map.fetch(subscribers, pid) do
      {:ok, _ref} -> subscribers
      :error -> Map.put(subscribers, pid, Process.monitor(pid))
    end
  end

  @spec remove_down_subscriber(%{pid() => reference()}, pid(), reference()) :: %{
          pid() => reference()
        }
  defp remove_down_subscriber(subscribers, pid, ref) do
    case Map.get(subscribers, pid) do
      ^ref -> Map.delete(subscribers, pid)
      _other -> subscribers
    end
  end

  @spec broadcast(%{pid() => reference()}, term()) :: :ok
  defp broadcast(subscribers, message) do
    subscribers |> Map.keys() |> Enum.each(&send(&1, message))
  end

  @spec log_unavailable(atom(), term(), term()) :: term()
  defp log_unavailable(operation, reason, fallback) do
    Minga.Log.warning(:port, "Parser manager #{operation} unavailable: #{inspect(reason)}")
    fallback
  end

  @spec default_parser_path() :: String.t()
  defp default_parser_path do
    priv_path = Application.app_dir(:minga, "priv/minga-parser")

    if File.exists?(priv_path) do
      priv_path
    else
      Path.join([File.cwd!(), "zig", "zig-out", "bin", "minga-parser"])
    end
  end
end
