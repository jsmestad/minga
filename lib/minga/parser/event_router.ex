defmodule Minga.Parser.EventRouter do
  @moduledoc """
  Parser event decoding, snippet correlation, and editor-buffer event routing.

  The manager supplies synchronization work and installs the returned values.
  Parser buffer IDs never escape to editor presentation.

  A buffer's syntax output (capture names, line spans, injection ranges, conceals and parse completion) goes to the buffer process itself through `Minga.Buffer.deliver_syntax/2`, which decides what is current. Fold ranges, and the completion as a wake-up, go to subscribers as `{:buffer_event, buffer, correlation, payload}`.
  """

  alias Minga.Buffer
  alias Minga.Language.Grammar
  alias Minga.Log
  alias Minga.Parser.Budgets
  alias Minga.Parser.BufferRegistration
  alias Minga.Parser.BufferRegistry
  alias Minga.Parser.EventCorrelation
  alias Minga.Parser.InFlight
  alias Minga.Parser.ParseSync
  alias Minga.Parser.PortLifecycle
  alias Minga.Parser.Protocol
  alias Minga.Parser.RequestHandler
  alias Minga.Parser.SnippetState

  @snippet_buffer_id_start 4_000_000_000

  @typedoc """
  The work and snippet state to install.

  `{:parsed, ...}` says a buffer's parse completed, which resets the parser's restart backoff. `{:held, ...}` carries a registration whose syntax was turned off without a parser restart, which the manager announces.
  """
  @type route_result ::
          {ParseSync.t(), SnippetState.t()}
          | {:parsed, ParseSync.t(), SnippetState.t()}
          | {:held, ParseSync.contained(), ParseSync.t(), SnippetState.t()}
  @type highlight_start_result ::
          {:noreply, SnippetState.t(), ParseSync.t()}
          | {:reply, :unsupported | :unavailable, SnippetState.t(), ParseSync.t()}
  @type highlight_source_event ::
          {:highlight_names, non_neg_integer(), [String.t()]}
          | {:highlight_line_spans, non_neg_integer(), non_neg_integer(),
             Minga.Language.Highlight.LineSpans.lines()}

  @doc """
  Starts a synchronous snippet highlight request or reports an unsupported grammar.

  Every request reaches the parser, including one for a snippet the parser died on or stopped before.
  """
  @spec start_highlight(
          String.t(),
          String.t(),
          non_neg_integer(),
          GenServer.from(),
          port() | nil,
          SnippetState.t(),
          ParseSync.t()
        ) :: highlight_start_result()
  def start_highlight(language, source, timeout, from, port, snippets, work) do
    case Grammar.read_query(language) do
      {:ok, query} ->
        key = SnippetState.key(language, source)
        buffer_id = SnippetState.next_buffer_id(snippets)
        commands = snippet_commands(buffer_id, language, query, source, work.budgets.snippet_ms)
        write_snippet(buffer_id, commands, key, timeout, from, port, snippets, work)

      {:error, _reason} ->
        {:reply, :unsupported, snippets, work}
    end
  end

  @doc "Routes one encoded parser frame to a synchronous requester or subscriber."
  @spec route(binary(), port() | nil, ParseSync.t(), SnippetState.t(), %{pid() => reference()}) ::
          route_result()
  def route(data, port, work, snippets, subscribers) do
    case Protocol.decode_event(data) do
      {:ok, {:indent_result, request_id, _line, indent_level}} ->
        {reply_request(work, request_id, indent_level), snippets}

      {:ok, {kind, request_id, result}}
      when kind in [
             :textobject_result,
             :textobject_target_result,
             :document_symbols_result,
             :match_item_result,
             :node_info
           ] ->
        {reply_request(work, request_id, result), snippets}

      {:ok, {:highlight_names, _buffer_id, _names} = event} ->
        handle_highlight_or_broadcast(event, port, work, snippets, subscribers)

      {:ok, {:highlight_line_spans, _buffer_id, _version, _lines} = event} ->
        handle_highlight_or_broadcast(event, port, work, snippets, subscribers)

      {:ok, {:language_at_response, _barrier_id, _language} = event} ->
        complete_unit_or_broadcast(event, port, work, snippets, subscribers)

      {:ok, {:request_reparse, buffer_id}} ->
        {recover_parser_buffer(work, port, buffer_id), snippets}

      {:ok, {:parse_complete, buffer_id, version}} ->
        complete_parse(work, port, buffer_id, version, subscribers, snippets)

      {:ok, {:budget_exceeded, subject, buffer_id, id}} ->
        exceed_budget(subject, buffer_id, id, port, work, snippets)

      {:ok, event} ->
        broadcast_or_drop_snippet_event(event, port, work, snippets, subscribers)

      :unknown ->
        Log.warning(:port, "Parser: received unknown opcode")
        {work, snippets}

      {:error, reason} ->
        Log.warning(:port, "Parser: failed to decode event: #{inspect(reason)}")
        {work, snippets}
    end
  end

  @doc "Times out and closes one synchronous snippet buffer."
  @spec timeout_highlight(non_neg_integer(), port() | nil, SnippetState.t(), ParseSync.t()) ::
          {SnippetState.t(), ParseSync.t()}
  def timeout_highlight(buffer_id, port, snippets, work) do
    case SnippetState.pop(snippets, buffer_id) do
      {nil, _snippets} ->
        {snippets, work}

      {pending, snippets} ->
        GenServer.reply(pending.from, :timeout)
        {snippets, close_snippet_buffer(work, port, buffer_id)}
    end
  end

  @spec snippet_commands(
          non_neg_integer(),
          String.t(),
          String.t(),
          String.t(),
          Budgets.milliseconds()
        ) :: [binary()]
  defp snippet_commands(buffer_id, language, query, source, budget_ms) do
    [
      Protocol.encode_set_language(buffer_id, language),
      Protocol.encode_set_highlight_query(buffer_id, query)
      | Budgets.limit(budget_ms, Protocol.encode_parse_buffer(buffer_id, 1, source))
    ]
  end

  @spec write_snippet(
          non_neg_integer(),
          [binary()],
          SnippetState.key(),
          non_neg_integer(),
          GenServer.from(),
          port() | nil,
          SnippetState.t(),
          ParseSync.t()
        ) :: highlight_start_result()
  defp write_snippet(buffer_id, commands, key, timeout, from, port, snippets, work) do
    case PortLifecycle.write_unit(
           port,
           work.in_flight,
           {:snippet, key},
           commands,
           work.budgets.snippet_ms
         ) do
      {:ok, in_flight} ->
        timer_ref = Process.send_after(self(), {:highlight_source_timeout, buffer_id}, timeout)
        pending = %{from: from, names: nil, lines: nil, timer_ref: timer_ref}
        {^buffer_id, snippets} = SnippetState.allocate(snippets, pending)
        {:noreply, snippets, ParseSync.put_in_flight(work, in_flight)}

      :closed ->
        {:reply, :unavailable, snippets, work}
    end
  end

  # A barrier answer ends one unit of parser work. Any other language answer is an ordinary parser event.
  @spec complete_unit_or_broadcast(
          {:language_at_response, non_neg_integer(), String.t()},
          port() | nil,
          ParseSync.t(),
          SnippetState.t(),
          %{pid() => reference()}
        ) :: route_result()
  defp complete_unit_or_broadcast({_, barrier_id, _} = event, port, work, snippets, subscribers) do
    case ParseSync.complete_unit(work, port, barrier_id) do
      {:ok, work} -> {work, snippets}
      {:held, contained, work} -> {:held, contained, work, snippets}
      :unknown -> broadcast_or_drop_snippet_event(event, port, work, snippets, subscribers)
    end
  end

  # Work the parser stopped for running past its budget is the unit at the head of the record, as a death is. The
  # head is used, not the event's IDs alone: a request or snippet whose caller timed out has no pending entry left, but
  # its unit is still the one the parser was working on. The unit is marked reported first, so a failure before its
  # barrier answer is a plain restart: the stop was already handled.
  @spec exceed_budget(
          :parse | :request,
          non_neg_integer(),
          non_neg_integer(),
          port() | nil,
          ParseSync.t(),
          SnippetState.t()
        ) :: route_result()
  defp exceed_budget(subject, buffer_id, id, port, work, snippets) do
    case {subject, InFlight.head(work.in_flight)} do
      {:parse, {_barrier, {:parse, _buffer, _generation, ^id, _sequence} = owner}} ->
        work = ParseSync.report_stop(work)

        case ParseSync.exceed_parse_budget(work, port, owner) do
          {:held, contained, work} -> {:held, contained, work, snippets}
          :not_registered -> {work, snippets}
        end

      {:parse, {_barrier, {:snippet, {language, _hash}}}} ->
        work = ParseSync.report_stop(work)

        Log.warning(
          :port,
          "Parser took longer than #{Budgets.describe(work.budgets.snippet_ms)} to highlight a #{language} snippet; " <>
            "it is shown without colors"
        )

        stop_snippet(buffer_id, port, work, snippets)

      {:request, {_barrier, {:request, buffer_pid, _generation, _sequence}}} ->
        work = work |> ParseSync.report_stop() |> reply_request(id, nil)

        Log.warning(
          :port,
          "Parser: a request for #{inspect(buffer_pid)} took longer than #{Budgets.describe(work.budgets.request_ms)}"
        )

        {work, snippets}

      {_subject, head} ->
        Log.warning(
          :port,
          "Parser: budget_exceeded for #{subject} #{id} does not match #{inspect(head)}"
        )

        {work, snippets}
    end
  end

  # The caller, if still waiting, gets :unavailable; the next request for the same text is tried again. A caller that
  # timed out already closed the snippet's buffer.
  @spec stop_snippet(
          non_neg_integer(),
          port() | nil,
          ParseSync.t(),
          SnippetState.t()
        ) :: route_result()
  defp stop_snippet(buffer_id, port, work, snippets) do
    case SnippetState.pop(snippets, buffer_id) do
      {nil, snippets} ->
        {work, snippets}

      {pending, snippets} ->
        Process.cancel_timer(pending.timer_ref)
        GenServer.reply(pending.from, :unavailable)
        {close_snippet_buffer(work, port, buffer_id), snippets}
    end
  end

  # A grammar that a restarted parser loads again was announced when it was first loaded. A failed load is announced
  # either way. A pool worker other than worker 0 mirrors worker 0's load, which announces it, so neither outcome of a
  # mirrored load is announced.
  @spec replayed_grammar?(term(), ParseSync.t()) :: boolean()
  defp replayed_grammar?({:grammar_loaded, loaded?, name}, work) do
    case InFlight.head(work.in_flight) do
      {_barrier, {:mirror, {:grammar, ^name}}} -> true
      {_barrier, {:replay, {:grammar, ^name}}} -> loaded?
      _other -> false
    end
  end

  defp replayed_grammar?(_event, _work), do: false

  @spec close_snippet_buffer(ParseSync.t(), port() | nil, non_neg_integer()) :: ParseSync.t()
  defp close_snippet_buffer(work, port, buffer_id) do
    ParseSync.put_in_flight(work, PortLifecycle.close_buffer(port, work.in_flight, buffer_id))
  end

  @spec handle_highlight_or_broadcast(
          highlight_source_event(),
          port() | nil,
          ParseSync.t(),
          SnippetState.t(),
          %{pid() => reference()}
        ) :: route_result()
  defp handle_highlight_or_broadcast(event, port, work, snippets, subscribers) do
    case handle_highlight_event(event, port, work, snippets) do
      {:handled, work, snippets} ->
        {work, snippets}

      :miss ->
        broadcast_or_drop_snippet_event(event, port, work, snippets, subscribers)
    end
  end

  @spec handle_highlight_event(
          highlight_source_event(),
          port() | nil,
          ParseSync.t(),
          SnippetState.t()
        ) :: {:handled, ParseSync.t(), SnippetState.t()} | :miss
  defp handle_highlight_event({:highlight_names, buffer_id, names}, port, work, snippets),
    do: update_highlight_pending(buffer_id, :names, names, port, work, snippets)

  defp handle_highlight_event(
         {:highlight_line_spans, buffer_id, _version, lines},
         port,
         work,
         snippets
       ),
       do: update_highlight_pending(buffer_id, :lines, lines, port, work, snippets)

  @spec broadcast_or_drop_snippet_event(
          term(),
          port() | nil,
          ParseSync.t(),
          SnippetState.t(),
          %{pid() => reference()}
        ) :: route_result()
  defp broadcast_or_drop_snippet_event(event, port, work, snippets, subscribers) do
    cond do
      snippet_buffer_event?(event) ->
        Log.debug(:port, "Parser: dropping late snippet event #{inspect(event_name(event))}")
        {work, snippets}

      replayed_grammar?(event, work) ->
        Log.debug(:port, "Parser: #{inspect(event)} is a grammar loaded again after a restart")
        {work, snippets}

      true ->
        {broadcast_editor_event(event, work, port, subscribers), snippets}
    end
  end

  @spec broadcast_editor_event(
          term(),
          ParseSync.t(),
          port() | nil,
          %{pid() => reference()}
        ) :: ParseSync.t()
  defp broadcast_editor_event(event, work, _port, subscribers) do
    case editor_event_identity(event) do
      {buffer_id, version} ->
        broadcast_registered(work.buffers, buffer_id, version, event, subscribers)

      :global ->
        broadcast(subscribers, {:minga_highlight, event})
    end

    work
  end

  @spec editor_event_identity(term()) ::
          {non_neg_integer(), pos_integer() | :unversioned}
          | :global
  defp editor_event_identity({:highlight_line_spans, id, version, _}), do: {id, version}
  defp editor_event_identity({:conceal_spans, id, version, _}), do: {id, version}
  defp editor_event_identity({:fold_ranges, id, version, _}), do: {id, version}
  defp editor_event_identity({:highlight_names, id, _}), do: {id, :unversioned}
  defp editor_event_identity({:injection_ranges, id, _}), do: {id, :unversioned}
  defp editor_event_identity(_event), do: :global

  @spec broadcast_registered(
          BufferRegistry.t(),
          non_neg_integer(),
          pos_integer() | :unversioned,
          term(),
          %{pid() => reference()}
        ) :: :ok
  defp broadcast_registered(buffers, buffer_id, version, event, subscribers) do
    with buffer_pid when is_pid(buffer_pid) <- BufferRegistry.resolve(buffers, buffer_id),
         {:ok, registration} <- BufferRegistry.fetch(buffers, buffer_pid),
         {:ok, correlation} <- BufferRegistration.correlation_for(registration, version) do
      route_buffer_event(subscribers, strip_editor_identity(event), buffer_pid, correlation)
    end

    :ok
  end

  @spec route_buffer_event(%{pid() => reference()}, term(), pid(), EventCorrelation.t()) :: :ok
  defp route_buffer_event(_subscribers, {:highlight_names, names}, buffer_pid, correlation),
    do: Buffer.deliver_syntax(buffer_pid, {:result, parse(correlation), {:names, names}})

  defp route_buffer_event(_subscribers, {:highlight_line_spans, lines}, buffer_pid, correlation),
    do: Buffer.deliver_syntax(buffer_pid, {:result, parse(correlation), {:line_spans, lines}})

  defp route_buffer_event(_subscribers, {:injection_ranges, ranges}, buffer_pid, correlation),
    do: Buffer.deliver_syntax(buffer_pid, {:result, parse(correlation), {:injections, ranges}})

  defp route_buffer_event(_subscribers, {:conceal_spans, spans}, buffer_pid, correlation),
    do: Buffer.deliver_syntax(buffer_pid, {:result, parse(correlation), {:conceals, spans}})

  defp route_buffer_event(subscribers, payload, buffer_pid, correlation),
    do: broadcast_buffer_event(subscribers, payload, buffer_pid, correlation)

  @spec parse(EventCorrelation.t()) :: Minga.Buffer.Syntax.parse()
  defp parse(%EventCorrelation{generation: generation, version: version, sequence: sequence}),
    do: {generation, version, sequence}

  @spec broadcast_buffer_event(%{pid() => reference()}, term(), pid(), EventCorrelation.t()) ::
          :ok
  defp broadcast_buffer_event(subscribers, payload, buffer_pid, correlation) do
    broadcast(subscribers, {:minga_highlight, {:buffer_event, buffer_pid, correlation, payload}})
  end

  @spec strip_editor_identity(term()) :: term()
  defp strip_editor_identity({:highlight_names, _id, value}), do: {:highlight_names, value}

  defp strip_editor_identity({:highlight_line_spans, _id, _version, value}),
    do: {:highlight_line_spans, value}

  defp strip_editor_identity({:injection_ranges, _id, value}), do: {:injection_ranges, value}
  defp strip_editor_identity({:conceal_spans, _id, _version, value}), do: {:conceal_spans, value}
  defp strip_editor_identity({:fold_ranges, _id, _version, value}), do: {:fold_ranges, value}

  defp strip_editor_identity(event), do: event

  @spec update_highlight_pending(
          non_neg_integer(),
          :names | :lines,
          [String.t()] | Minga.Language.Highlight.LineSpans.lines(),
          port() | nil,
          ParseSync.t(),
          SnippetState.t()
        ) ::
          {:handled, ParseSync.t(), SnippetState.t()} | :miss
  defp update_highlight_pending(buffer_id, field, value, port, work, snippets) do
    case SnippetState.fetch(snippets, buffer_id) do
      :error ->
        :miss

      {:ok, pending} ->
        maybe_complete_highlight(buffer_id, Map.put(pending, field, value), port, work, snippets)
    end
  end

  @spec maybe_complete_highlight(
          non_neg_integer(),
          SnippetState.pending_highlight(),
          port() | nil,
          ParseSync.t(),
          SnippetState.t()
        ) ::
          {:handled, ParseSync.t(), SnippetState.t()}
  defp maybe_complete_highlight(
         buffer_id,
         %{names: names, lines: lines} = pending,
         port,
         work,
         snippets
       )
       when is_list(names) and is_tuple(lines) do
    Process.cancel_timer(pending.timer_ref)
    GenServer.reply(pending.from, {:ok, names, lines})
    {_pending, snippets} = SnippetState.pop(snippets, buffer_id)
    {:handled, close_snippet_buffer(work, port, buffer_id), snippets}
  end

  defp maybe_complete_highlight(buffer_id, pending, _port, work, snippets),
    do: {:handled, work, SnippetState.put(snippets, buffer_id, pending)}

  # Parse completion is its own message, the last of every parse, so the buffer has every result of the parse (line
  # spans, injection ranges, conceals) and the editor its fold ranges when they learn the parse is done (#4314). A
  # parse that sent no injection ranges or conceals has none. A snippet parse already finished with its
  # line spans; its completion is dropped, and only a buffer's completed parse is reported as `{:parsed, ...}`.
  @spec complete_parse(
          ParseSync.t(),
          port() | nil,
          non_neg_integer(),
          pos_integer(),
          %{pid() => reference()},
          SnippetState.t()
        ) :: route_result()
  defp complete_parse(work, port, buffer_id, version, subscribers, snippets) do
    if snippet_buffer_id?(buffer_id) do
      {work, snippets}
    else
      with buffer_pid when is_pid(buffer_pid) <- BufferRegistry.resolve(work.buffers, buffer_id),
           {:ok, next_work, completed} <-
             ParseSync.complete_parse(work, port, buffer_pid, version) do
        correlation = BufferRegistration.completed_correlation(completed)
        Buffer.deliver_syntax(buffer_pid, {:result, parse(correlation), :parse_complete})
        broadcast_buffer_event(subscribers, :parse_complete, buffer_pid, correlation)
        {:parsed, next_work, snippets}
      else
        _stale_or_missing -> {work, snippets}
      end
    end
  end

  @spec recover_parser_buffer(ParseSync.t(), port() | nil, non_neg_integer()) :: ParseSync.t()
  defp recover_parser_buffer(work, port, buffer_id) do
    case BufferRegistry.resolve(work.buffers, buffer_id) do
      buffer_pid when is_pid(buffer_pid) -> ParseSync.force_parse(work, port, buffer_pid)
      nil -> work
    end
  end

  @spec snippet_buffer_event?(term()) :: boolean()
  defp snippet_buffer_event?(event), do: snippet_buffer_id?(event_buffer_id(event))

  @spec event_buffer_id(term()) :: non_neg_integer() | nil
  defp event_buffer_id({:highlight_names, id, _}), do: id
  defp event_buffer_id({:highlight_line_spans, id, _, _}), do: id
  defp event_buffer_id({:injection_ranges, id, _}), do: id
  defp event_buffer_id({:fold_ranges, id, _, _}), do: id
  defp event_buffer_id({:conceal_spans, id, _, _}), do: id
  defp event_buffer_id(_event), do: nil

  @spec snippet_buffer_id?(non_neg_integer() | nil) :: boolean()
  defp snippet_buffer_id?(id) when is_integer(id), do: id >= @snippet_buffer_id_start
  defp snippet_buffer_id?(_id), do: false

  @spec event_name(tuple()) :: atom()
  defp event_name(event), do: elem(event, 0)

  @spec reply_request(ParseSync.t(), non_neg_integer(), term()) :: ParseSync.t()
  defp reply_request(work, request_id, result) do
    {:noreply, requests} = RequestHandler.reply(work.requests, request_id, result)
    ParseSync.put_requests(work, requests)
  end

  @spec broadcast(%{pid() => reference()}, term()) :: :ok
  defp broadcast(subscribers, message) do
    subscribers |> Map.keys() |> Enum.each(&send(&1, message))
  end
end
