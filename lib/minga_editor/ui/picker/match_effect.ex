defmodule MingaEditor.UI.Picker.MatchEffect do
  @moduledoc "Resolves the full match set captured by a picker action, outside the Editor mailbox."
  @behaviour MingaEditor.Effect

  alias Minga.Buffer
  alias Minga.Buffer.Document
  alias Minga.Core.PositionEncoding
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.HugeFile
  alias MingaEditor.NativeIPC.Server, as: NativeIPCServer
  alias MingaEditor.PickerUI
  alias MingaEditor.Quickfix
  alias MingaEditor.ResultList
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.RenderCorrelation
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.FilesystemCandidate
  alias MingaEditor.UI.Picker.ProjectFileCandidate

  @type kind :: :project_files | :directory_files | :locations | :buffers
  @type offer :: {kind(), Picker.t(), pos_integer()}
  @type action :: :open | :export | :quickfix | :close_buffers
  @type result :: {:result_list, ResultList.t(), String.t() | nil} | {:close_buffers, [Item.t()]}
  @type receipt :: {GenServer.server(), pos_integer()}
  @typep point ::
           {String.t(), non_neg_integer(), non_neg_integer(), PositionEncoding.encoding()}
  @typep indexed_location :: {non_neg_integer(), Item.t(), point() | nil}
  @typep indexed_entries :: %{non_neg_integer() => ResultList.entry()}

  @enforce_keys [:source, :action]
  defstruct [:source, :action, :receipt, :file_limit]

  @type t :: %__MODULE__{
          source: PickerUI.act_source(),
          action: action(),
          receipt: receipt() | nil,
          file_limit: pos_integer() | nil
        }

  @spec new(PickerUI.act_source(), action()) :: t()
  def new(source, action), do: %__MODULE__{source: source, action: action}

  @spec start(State.t(), t(), receipt() | nil) :: :ok | {:error, :picker_action_unavailable}
  def start(state, effect, receipt \\ nil)

  def start(%State{effect_scheduler: nil}, %__MODULE__{}, _receipt),
    do: {:error, :picker_action_unavailable}

  def start(%State{} = state, %__MODULE__{} = effect, receipt) do
    request =
      Request.new(
        %{
          effect
          | receipt: receipt,
            file_limit: HugeFile.limit(state.interaction.options_server)
        },
        :picker_match_action,
        Policy.latest_wins()
      )

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _, _} -> :ok
      {:error, _reason} -> {:error, :picker_action_unavailable}
    end
  catch
    :exit, _reason -> {:error, :picker_action_unavailable}
  end

  @impl true
  @spec run(t()) :: {:ok, result()} | {:error, String.t()}
  def run(%__MODULE__{
        source: {_, _, _, _, {:buffers, snapshot, _count}},
        action: :close_buffers
      }),
      do: {:ok, {:close_buffers, Picker.all_matches(snapshot)}}

  def run(%__MODULE__{source: {_, _, _, _, {kind, snapshot, _count}}, action: action} = effect) do
    list_kind = if kind == :locations or action == :quickfix, do: :locations, else: :files

    with {:ok, entries} <-
           resolve_entries(Picker.all_matches(snapshot), kind, effect.file_limit, list_kind) do
      origin =
        if snapshot.query == "", do: snapshot.title, else: "#{snapshot.title}: #{snapshot.query}"

      list = ResultList.new(list_kind, origin, entries)
      content = if action in [:export, :quickfix], do: ResultList.content(list)
      {:ok, {:result_list, list, content}}
    end
  end

  @impl true
  @spec apply(State.t(), Outcome.t()) :: {State.t(), Outcome.t()}
  def apply(state, %Outcome{request: %{effect: %__MODULE__{} = effect}} = outcome) do
    case apply_result(state, effect, outcome) do
      {:pending_open, next} ->
        {next, Outcome.applying(outcome)}

      {next, applied} ->
        report_receipt(next, effect.receipt, applied.value)
        {next, applied}
    end
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: :applying}), do: true
  def render?(%Outcome{} = outcome), do: Outcome.terminal?(outcome)

  @spec apply_result(State.t(), t(), Outcome.t()) ::
          {State.t(), Outcome.t()} | {:pending_open, State.t()}
  defp apply_result(state, effect, %Outcome{value: {:completed, result}} = outcome) do
    case PickerUI.finish_match_action(state, effect.source, effect.action, result, outcome) do
      {:pending_open, next} -> {:pending_open, next}
      {next, :ok} -> {next, Outcome.completed(outcome.request, :applied)}
      {next, {:error, message}} -> {next, Outcome.failed(outcome.request, message)}
      :stale -> {state, Outcome.stale(outcome, :picker_changed)}
    end
  end

  defp apply_result(state, effect, %Outcome{value: {:failed, reason}} = outcome) do
    if PickerUI.current_match_offer?(state, effect.source) do
      {NoticeWorkflow.publish(state, failure_detail(reason)), outcome}
    else
      {state, Outcome.stale(outcome, :picker_changed)}
    end
  end

  defp apply_result(state, _effect, outcome), do: {state, outcome}

  @doc "Finalizes the Editor-owned application of a claimed match operation."
  @spec finish_open(State.t(), Outcome.t() | nil, Outcome.value()) :: :ok
  def finish_open(_state, nil, _value), do: :ok

  def finish_open(
        state,
        %Outcome{request: %{effect: %__MODULE__{receipt: receipt}}} = outcome,
        value
      ) do
    report_receipt(state, receipt, value)
    EffectScheduler.finalize(state.effect_scheduler, %{outcome | value: value})
  end

  @doc "Settles a native match operation when the Editor applies its terminal outcome."
  @spec report_receipt(State.t(), receipt() | nil, Outcome.value()) :: :ok
  def report_receipt(_state, nil, _value), do: :ok

  def report_receipt(state, {server, id}, {:completed, _result}) do
    revision = RenderCorrelation.latest_intent_revision(state.render.render_correlation) + 1

    with {:ok, _receipt} <-
           NativeIPCServer.operation_applied(server, id, state.workspace.windows.active, revision),
         :ok <- NativeIPCServer.finish_operation(server, id, :applied) do
      :ok
    else
      {:error, :unknown_operation} -> :ok
    end
  catch
    :exit, reason -> log_receipt_failure(reason)
  end

  def report_receipt(_state, {server, id}, {:failed, reason}),
    do: finish_receipt(server, id, :rejected, failure_detail(reason))

  def report_receipt(_state, {server, id}, {status, _reason}) when status in [:stale, :canceled],
    do: finish_receipt(server, id, :superseded, "picker_replaced")

  def report_receipt(_state, _receipt, _lifecycle), do: :ok

  @spec finish_receipt(GenServer.server(), pos_integer(), :rejected | :superseded, String.t()) ::
          :ok
  defp finish_receipt(server, id, outcome, detail) do
    case NativeIPCServer.finish_operation(server, id, outcome, nil, nil, detail) do
      :ok -> :ok
      {:error, :unknown_operation} -> :ok
    end
  catch
    :exit, reason -> log_receipt_failure(reason)
  end

  @spec failure_detail(term()) :: String.t()
  defp failure_detail(message) when is_binary(message), do: message
  defp failure_detail(_reason), do: "Could not apply the picker action"

  @spec log_receipt_failure(term()) :: :ok
  defp log_receipt_failure(reason),
    do: Minga.Log.warning(:editor, "Picker operation receipt unavailable: #{inspect(reason)}")

  @spec resolve_entries([Item.t()], kind(), pos_integer() | nil, ResultList.kind()) ::
          {:ok, [ResultList.entry()]} | {:error, String.t()}
  defp resolve_entries(items, :locations, limit, :locations) do
    by_path =
      items
      |> Enum.with_index(fn item, index -> {index, item, location(item)} end)
      |> Enum.group_by(fn
        {_, _, {path, _, _, _}} -> path
        {_, _, nil} -> nil
      end)

    with {:ok, resolved} <- Enum.reduce_while(by_path, {:ok, %{}}, &resolve_file(&1, &2, limit)) do
      {:ok, for(index <- 0..(length(items) - 1)//1, do: Map.fetch!(resolved, index))}
    end
  end

  defp resolve_entries(items, kind, _limit, list_kind), do: entries(items, kind, list_kind, [])

  @spec entries([Item.t()], kind(), ResultList.kind(), [ResultList.entry()]) ::
          {:ok, [ResultList.entry()]} | {:error, String.t()}
  defp entries([], _kind, _list_kind, acc), do: {:ok, Enum.reverse(acc)}

  defp entries(
         [%Item{id: %FilesystemCandidate{kind: :directory}} | rest],
         :directory_files,
         list_kind,
         acc
       ),
       do: entries(rest, :directory_files, list_kind, acc)

  defp entries([item | rest], kind, list_kind, acc) do
    case entry(item, kind, list_kind) do
      {:ok, entry} -> entries(rest, kind, list_kind, [entry | acc])
      :error -> {:error, "Could not resolve #{item.label}; no matches were applied"}
    end
  end

  @spec entry(Item.t(), kind(), ResultList.kind()) :: {:ok, ResultList.entry()} | :error
  defp entry(%Item{id: %ProjectFileCandidate{} = candidate}, :project_files, list_kind) do
    case ProjectFileCandidate.resolve(candidate) do
      {:ok, path} ->
        {:ok, file_entry(path, candidate, list_kind)}

      {:error, _reason} ->
        :error
    end
  end

  defp entry(%Item{id: %FilesystemCandidate{} = candidate}, :directory_files, list_kind) do
    case FilesystemCandidate.resolve_file(candidate) do
      {:ok, path} ->
        {:ok, file_entry(path, candidate, list_kind)}

      {:error, _reason} ->
        :error
    end
  end

  defp entry(%Item{}, _kind, _list_kind), do: :error

  @spec file_entry(
          String.t(),
          ProjectFileCandidate.t() | FilesystemCandidate.t(),
          ResultList.kind()
        ) ::
          ResultList.entry()
  defp file_entry(path, candidate, list_kind) do
    description = if list_kind == :locations, do: "#{path}:1:1", else: candidate.path
    {{path, {0, 0}, {:picker_file, candidate}}, description}
  end

  @spec resolve_file(
          {String.t() | nil, [indexed_location()]},
          {:ok, indexed_entries()},
          pos_integer()
        ) ::
          {:cont, {:ok, indexed_entries()}} | {:halt, {:error, String.t()}}
  defp resolve_file({path, [{_, first, _} | _] = indexed}, {:ok, resolved}, limit) do
    with "/" <> _ <- path,
         {:ok, content, source} <- read_file(path, limit) do
      observed = {:crypto.hash(:sha256, content), source}

      case locations(indexed, Document.new(content), observed, resolved) do
        {:ok, _entries} = result -> {:cont, result}
        {:error, _reason} = error -> {:halt, error}
      end
    else
      _unavailable -> {:halt, location_error(first)}
    end
  end

  @spec locations([indexed_location()], Document.t(), Quickfix.observation(), indexed_entries()) ::
          {:ok, indexed_entries()} | {:error, String.t()}
  defp locations([], _document, _observed, resolved), do: {:ok, resolved}

  defp locations([{index, item, {path, row, column, encoding}} | rest], doc, observed, resolved) do
    with text when is_binary(text) <- Document.line_at(doc, row),
         :ok <- verify_search_line(item, text),
         {:ok, col} <- PositionEncoding.exact_byte_column(text, column, encoding) do
      description = "#{path}:#{row + 1}:#{col + 1}  #{item.description}"
      entry = {{path, {row, col}, {:captured_file, observed}}, description}
      locations(rest, doc, observed, Map.put(resolved, index, entry))
    else
      _missing_or_changed -> location_error(item)
    end
  end

  @spec location_error(Item.t()) :: {:error, String.t()}
  defp location_error(item),
    do: {:error, "Could not resolve #{item.label}; no matches were applied"}

  @spec verify_search_line(Item.t(), String.t()) :: :ok | {:error, :stale}
  defp verify_search_line(%Item{id: %{file: _, text: expected}}, text) do
    if expected == text, do: :ok, else: {:error, :stale}
  end

  defp verify_search_line(%Item{}, _text), do: :ok

  @spec location(Item.t()) :: point() | nil
  defp location(%Item{id: %{file: path, line: line, col: col}})
       when is_integer(line) and line > 0 and is_integer(col) and col >= 0,
       do: {path, line - 1, col, :utf8}

  defp location(%Item{id: %{path: path, line: line, index: _}})
       when is_integer(line) and line > 0,
       do: {path, line - 1, 0, :utf8}

  defp location(%Item{id: {path, row, col}, meta: meta})
       when is_integer(row) and row >= 0 and is_integer(col) and col >= 0,
       do: {path, row, col, Map.get(meta, :lsp_encoding, :utf8)}

  defp location(%Item{}), do: nil

  @spec read_file(String.t(), pos_integer()) ::
          {:ok, String.t(), {pid(), non_neg_integer()} | nil} | :unavailable
  defp read_file(path, limit) do
    case Buffer.pid_for_path(path) do
      {:ok, buffer} ->
        {content, version} = Buffer.content_with_version(buffer)
        {:ok, content, {buffer, version}}

      :not_found ->
        with {:ok, %{type: :regular, size: size}} when size <= limit <- File.stat(path),
             {:ok, content} <- File.read(path) do
          {:ok, content, nil}
        else
          _unreadable -> :unavailable
        end
    end
  catch
    :exit, _closed -> :unavailable
  end
end
