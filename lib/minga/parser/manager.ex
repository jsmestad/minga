defmodule Minga.Parser.Manager do
  @moduledoc """
  The entry point for tree-sitter parsing: a stateless facade over the workers of a `Minga.Parser.Pool`.

  Every function takes a `server`, the name of a pool (default `Minga.Parser.Manager`, the name the editor's pool runs under). A pid, or the name of a lone `Minga.Parser.Worker`, is served as a pool of one worker.

  ## Routing

  A call about one buffer goes to the worker `worker_for/2` picks, a hash of the buffer pid, so a buffer reaches the same worker for its whole life, across registrations, with no lookup table: registration, unregistration, activity, parse requests, every synchronous request and `buffer_id/2`. A snippet highlight goes to the worker its canonical grammar name hashes to.

  Calls about the parser as a whole go to every worker: `subscribe/1`, `load_grammar/3`, `configure_dynamic_grammar/4`, `set_visible/2`, `restart/1`, `available?/1` and `evict_inactive/3`. The synchronous ones ask every worker at once and wait for the answers together, against one deadline.

  ## Events

  Subscribers receive `{:minga_highlight, event}` from every worker, as described in `Minga.Parser.Worker`. Worker events that concern the program itself carry the worker's index: `{:parser_crashed, index, buffers}`, `{:parser_restarted, index, buffers}` and `{:parser_unavailable, index}`.
  """

  alias Minga.Language.Registry, as: LanguageRegistry
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.EventCorrelation
  alias Minga.Parser.Pool
  alias Minga.Parser.Protocol
  alias Minga.Parser.Worker

  @default_indent_request_timeout_ms 2_000
  @subscribe_timeout_ms 5_000
  @restart_timeout_ms 5_000
  # The Editor evicts and checks availability from its own process, so a busy worker must not hold it for long.
  @editor_fanout_timeout_ms 1_000

  @typedoc "Synchronous syntax highlight result for a small source snippet: its capture names and per-line records."
  @type highlight_source_result :: Worker.highlight_source_result()

  @typedoc "Structural navigation result returned by the parser."
  @type structural_nav_result :: Worker.structural_nav_result()

  @typedoc "Options for `register_buffer/3` and `register_buffer_correlated/3`."
  @type register_opt :: Worker.register_opt()

  # One worker's answer to a call sent to every worker.
  @typep fanout_answer :: {:reply, term()} | {:error, term()} | :timeout

  # ── Routing ──

  @doc """
  Returns the worker that serves `buffer_pid`: worker `:erlang.phash2(buffer_pid, n)` of the pool's `n` workers.

  The answer depends only on the pid and the pool size, so a buffer reaches the same worker for its whole life.
  """
  @spec worker_for(pid(), GenServer.server()) :: GenServer.server()
  def worker_for(buffer_pid, server \\ __MODULE__) when is_pid(buffer_pid) do
    workers = Pool.workers(server)
    elem(workers, :erlang.phash2(buffer_pid, tuple_size(workers)))
  end

  @spec worker_for_language(String.t(), GenServer.server()) :: GenServer.server()
  defp worker_for_language(grammar, server) do
    workers = Pool.workers(server)
    elem(workers, :erlang.phash2(grammar, tuple_size(workers)))
  end

  @spec all_workers(GenServer.server()) :: [GenServer.server()]
  defp all_workers(server), do: server |> Pool.workers() |> Tuple.to_list()

  # ── Calls about one buffer ──

  @doc "Forces a callback-free full parse request for a registered buffer."
  @spec request_parse(pid(), GenServer.server()) :: :ok
  def request_parse(buffer_pid, server \\ __MODULE__) when is_pid(buffer_pid),
    do: Worker.request_parse(buffer_pid, worker_for(buffer_pid, server))

  @doc """
  Requests a tree-sitter indent level synchronously.

  Sends a `request_indent` command to the buffer's parser and blocks until the result arrives. Keystroke-path callers can pass a short timeout; callers fall back to copy-indent if the parser is slow or unavailable.

  Returns a non-negative indent level, or `nil` if the parser is unavailable.
  """
  @spec request_indent(pid(), non_neg_integer()) :: integer() | nil
  @spec request_indent(pid(), non_neg_integer(), GenServer.server()) :: integer() | nil
  @spec request_indent(pid(), non_neg_integer(), GenServer.server(), pos_integer()) ::
          integer() | nil
  def request_indent(buffer_pid, line), do: request_indent(buffer_pid, line, __MODULE__)

  def request_indent(buffer_pid, line, server),
    do: request_indent(buffer_pid, line, server, @default_indent_request_timeout_ms)

  def request_indent(buffer_pid, line, server, timeout_ms) when is_pid(buffer_pid),
    do: Worker.request_indent(buffer_pid, line, worker_for(buffer_pid, server), timeout_ms)

  def request_indent(_buffer_pid, _line, _server, _timeout_ms), do: nil

  @doc """
  Requests a tree-sitter text object range synchronously.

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
      when is_pid(buffer_pid) do
    Worker.request_textobject(buffer_pid, row, col, capture_name, worker_for(buffer_pid, server))
  end

  @doc """
  Requests the start of the next or previous text object of one kind synchronously.

  The request reaches the parser only after the parse that includes every buffer change made before the call, so a motion pressed right after typing sees the edited tree. `count` picks the `count`-th target strictly after (`:next`) or before (`:prev`) the position, or the farthest one when fewer exist.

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
      when is_pid(buffer_pid) do
    worker = worker_for(buffer_pid, server)
    Worker.request_textobject_target(buffer_pid, row, col, kind, direction, count, worker)
  end

  @doc """
  Requests the buffer's tree-sitter document symbols synchronously.

  Returns the symbols sorted by position, or `[]` when the language has none, the parser is unavailable, or the request times out.
  """
  @spec request_document_symbols(pid(), GenServer.server()) :: [Minga.Language.Symbol.t()]
  def request_document_symbols(buffer_pid, server \\ __MODULE__) when is_pid(buffer_pid),
    do: Worker.request_document_symbols(buffer_pid, worker_for(buffer_pid, server))

  @doc """
  Requests the structural match item at the given buffer position synchronously.

  Returns `{row, col}` for the matched delimiter/keyword/tag/quote, or `nil` if no tree-sitter match is available.
  """
  @spec request_match_item(pid(), non_neg_integer(), non_neg_integer(), GenServer.server()) ::
          {non_neg_integer(), non_neg_integer()} | nil
  def request_match_item(buffer_pid, row, col, server \\ __MODULE__) when is_pid(buffer_pid),
    do: Worker.request_match_item(buffer_pid, row, col, worker_for(buffer_pid, server))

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
      when is_pid(buffer_pid) do
    Worker.request_structural_nav(buffer_pid, row, col, action, worker_for(buffer_pid, server))
  end

  @doc """
  Returns the syntax node `depth` levels out from the deepest named node at a point.

  Depth `0` is the node itself and depth `n` its n-th meaningful named parent. Returns `nil` past the outermost node below the root, or when the parser is unavailable.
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

  @doc """
  Registers a buffer through `register_buffer_correlated/3` and returns its parser buffer ID.

  A convenience for callers that need the ID rather than the correlation; it registers exactly as `register_buffer_correlated/3` does.
  """
  @spec register_buffer(pid(), BufferConfig.t(), [register_opt()]) :: pos_integer()
  def register_buffer(buffer_pid, %BufferConfig{} = config, opts \\ []) when is_pid(buffer_pid) do
    buffer_id = Worker.register_buffer(buffer_pid, config, route_opts(buffer_pid, opts))
    prepare_language(config.language, Keyword.get(opts, :server, __MODULE__))
    buffer_id
  end

  @doc """
  Registers a buffer and returns editor-facing event correlation metadata.

  Register on file events only: opening a buffer, changing its file type or path, or reloading its queries. Every registration, including one with the configuration the buffer already has, starts the buffer's parser state over and schedules a full parse whose results the returned correlation accepts. A registration turns syntax back on for a buffer the parser could not handle, so it is parsed again too.
  """
  @spec register_buffer_correlated(pid(), BufferConfig.t(), [register_opt()]) ::
          EventCorrelation.t()
  def register_buffer_correlated(buffer_pid, %BufferConfig{} = config, opts \\ [])
      when is_pid(buffer_pid) do
    correlation =
      Worker.register_buffer_correlated(buffer_pid, config, route_opts(buffer_pid, opts))

    prepare_language(config.language, Keyword.get(opts, :server, __MODULE__))
    correlation
  end

  @doc """
  Asks every worker to compile the color queries of `languages` ahead of their first buffers.

  Each worker sends `prepare_language` once per language and parser program, so a language one of its buffers already
  uses, or one prepared before, costs nothing.
  """
  @spec prepare_languages([String.t()], GenServer.server()) :: :ok
  def prepare_languages(languages, server \\ __MODULE__) when is_list(languages),
    do: Enum.each(languages, &prepare_language(&1, server))

  # A buffer reaches one worker, chosen by its pid, so the next buffer of the same language often reaches another. Every
  # worker compiles the language's color queries now, while idle, instead of in front of that buffer's first parse.
  # A worker that has the language already sends nothing.
  @spec prepare_language(String.t(), GenServer.server()) :: :ok
  defp prepare_language(language, server),
    do: server |> all_workers() |> Enum.each(&Worker.prepare_language(&1, language))

  @spec route_opts(pid(), [register_opt()]) :: [register_opt()]
  defp route_opts(buffer_pid, opts),
    do: Keyword.put(opts, :server, worker_for(buffer_pid, Keyword.get(opts, :server, __MODULE__)))

  @doc "Returns the parser buffer ID for an editor buffer, or `nil` when unregistered."
  @spec buffer_id(pid(), GenServer.server()) :: pos_integer() | nil
  def buffer_id(buffer_pid, server \\ __MODULE__) when is_pid(buffer_pid),
    do: Worker.buffer_id(buffer_pid, worker_for(buffer_pid, server))

  @doc "Refreshes the parser activity timestamp for a registered buffer."
  @spec touch_buffer(pid(), GenServer.server()) :: :ok
  def touch_buffer(buffer_pid, server \\ __MODULE__) when is_pid(buffer_pid),
    do: Worker.touch_buffer(buffer_pid, worker_for(buffer_pid, server))

  @doc """
  Unregisters an editor buffer and closes its parser tree when one exists.

  The operation is idempotent: metadata and activity are removed even when the buffer has no parser ID.
  """
  @spec unregister_buffer(pid(), GenServer.server()) :: :ok
  def unregister_buffer(buffer_pid, server \\ __MODULE__) when is_pid(buffer_pid),
    do: Worker.unregister_buffer(buffer_pid, worker_for(buffer_pid, server))

  @doc """
  Syntax-highlights a small source snippet synchronously, on the worker the snippet's canonical grammar name picks.

  It uses a fresh internal buffer ID, applies the language's highlight query, parses the source, and waits up to `:timeout` milliseconds for the highlight names and the per-line records. Unsupported languages, parser unavailability, and timeouts are explicit non-raising fallback results.
  """
  @spec highlight_source(String.t(), String.t(), keyword()) :: highlight_source_result()
  def highlight_source(language, source, opts \\ [])
      when is_binary(language) and is_binary(source) and is_list(opts) do
    {server, opts} = Keyword.pop(opts, :server, __MODULE__)
    worker = worker_for_language(LanguageRegistry.canonical_grammar(language), server)
    Worker.highlight_source(language, source, [server: worker] ++ opts)
  end

  # ── Calls about every worker ──

  @doc "Subscribes the calling process to the highlight events of every worker."
  @spec subscribe(GenServer.server()) :: :ok
  def subscribe(server \\ __MODULE__) do
    server
    |> call_all({:subscribe, self()}, @subscribe_timeout_ms)
    |> Enum.each(&reply!(&1, :subscribe, server))
  end

  @doc """
  Loads a tree-sitter grammar from a shared library into every parser.

  Returns immediately. Worker 0 broadcasts the parser's `grammar_loaded` answer to subscribers; the other workers load it without announcing it. Every worker sends the load again to a restarted parser, before any buffer is parsed. A load that kills a parser is forgotten by that worker.
  """
  @spec load_grammar(String.t(), String.t(), GenServer.server()) :: :ok
  def load_grammar(name, lib_path, server \\ __MODULE__)
      when is_binary(name) and is_binary(lib_path) do
    Enum.each(all_workers(server), &Worker.load_grammar(name, lib_path, &1))
  end

  @doc "Configures every parser's default dynamic-grammar language and queries; restarted parsers are configured again."
  @spec configure_dynamic_grammar(
          String.t(),
          String.t() | nil,
          String.t() | nil,
          GenServer.server()
        ) :: :ok
  def configure_dynamic_grammar(language, highlight_query, injection_query, server \\ __MODULE__)
      when is_binary(language) do
    server
    |> all_workers()
    |> Enum.each(
      &Worker.configure_dynamic_grammar(language, highlight_query, injection_query, &1)
    )
  end

  @doc "Sends a list of encoded highlight command binaries to every parser."
  @spec send_commands(GenServer.server(), [binary()]) :: :ok
  def send_commands(server \\ __MODULE__, commands) when is_list(commands) do
    Enum.each(all_workers(server), &Worker.send_commands(&1, commands))
  end

  @doc """
  Names the buffers some window shows; every worker parses them before buffers no window shows.

  Returns at once. The Editor sends the set only when it changes.
  """
  @spec set_visible([pid()], GenServer.server()) :: :ok
  def set_visible(buffer_pids, server \\ __MODULE__) when is_list(buffer_pids) do
    Enum.each(all_workers(server), &Worker.set_visible(buffer_pids, &1))
  end

  @doc """
  Evicts stale parser trees on every worker, except for explicitly protected buffers.

  Returns the buffers every answering worker evicted. A worker that does not answer within a second keeps its trees until the next sweep; only when no worker answers is the result `{:error, :unavailable}`.
  """
  @spec evict_inactive([pid()], non_neg_integer(), GenServer.server()) ::
          {:ok, [pid()]} | {:error, :unavailable}
  def evict_inactive(protected_pids, ttl_ms, server \\ __MODULE__)
      when is_list(protected_pids) and is_integer(ttl_ms) and ttl_ms >= 0 do
    answers =
      call_all(server, {:evict_inactive, protected_pids, ttl_ms}, @editor_fanout_timeout_ms)

    evicted = for {:reply, pids} <- answers, do: pids

    if evicted == [] and answers != [] do
      log_unavailable(:evict_inactive, answers)
      {:error, :unavailable}
    else
      if length(evicted) < length(answers), do: log_unavailable(:evict_inactive, answers)
      {:ok, Enum.concat(evicted)}
    end
  end

  @doc """
  Restarts every parser Port and re-syncs every tracked buffer.

  Turns syntax back on for every buffer the parsers could not handle, and tries the parser binary again when it was missing. Returns `:ok` when every Port started, `{:error, reason}` when one did not. Exits when a worker does not answer.
  """
  @spec restart(GenServer.server()) :: :ok | {:error, :binary_not_found}
  def restart(server \\ __MODULE__) do
    server
    |> call_all(:restart, @restart_timeout_ms)
    |> Enum.map(&reply!(&1, :restart, server))
    |> Enum.find(:ok, &match?({:error, _reason}, &1))
  end

  @doc "Returns whether every parser is available (its Port is open and ready)."
  @spec available?(GenServer.server()) :: boolean()
  def available?(server \\ __MODULE__) do
    server
    |> call_all(:available?, @editor_fanout_timeout_ms)
    |> Enum.all?(&(&1 == {:reply, true}))
  end

  # Sends `message` to every worker before waiting for any answer, so the workers answer at once, against one deadline.
  @spec call_all(GenServer.server(), term(), pos_integer()) :: [fanout_answer()]
  defp call_all(server, message, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    requests = for worker <- all_workers(server), do: :gen_server.send_request(worker, message)
    Enum.map(requests, &:gen_server.receive_response(&1, {:abs, deadline}))
  end

  @spec reply!(fanout_answer(), atom(), GenServer.server()) :: term()
  defp reply!({:reply, reply}, _operation, _server), do: reply

  defp reply!(:timeout, operation, server),
    do: exit({:timeout, {__MODULE__, operation, [server]}})

  defp reply!({:error, {reason, _worker}}, operation, server),
    do: exit({reason, {__MODULE__, operation, [server]}})

  @spec log_unavailable(atom(), [fanout_answer()]) :: :ok
  defp log_unavailable(operation, answers) do
    failures = Enum.reject(answers, &match?({:reply, _reply}, &1))
    Minga.Log.warning(:port, "Parser #{operation}: workers unavailable: #{inspect(failures)}")
  end
end
