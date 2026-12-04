defmodule MingaEditor.Agent.TaskReceipts do
  @moduledoc "In-memory receipts owned by one Editor generation; not conversation history."

  alias MingaAgent.SessionManager
  alias MingaAgent.Session.TaskTurn

  @max_pending 32
  @max_settled 128
  @uuid ~r/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i

  @type handle :: String.t()
  @type receipt :: %{
          submission_id: String.t(),
          digest: binary(),
          session: pid() | nil,
          monitor: reference() | nil,
          request: String.t() | nil,
          terminal: TaskTurn.result() | nil
        }
  @type t :: %__MODULE__{
          records: %{handle() => receipt()},
          by_submission: %{String.t() => handle()},
          settled: :queue.queue(handle()) | nil,
          pending: non_neg_integer(),
          live: %{String.t() => reference()}
        }
  defstruct records: %{}, by_submission: %{}, settled: nil, pending: 0, live: %{}

  @type reply :: %{
          required(:handle) => handle(),
          required(:state) => atom(),
          optional(atom()) => term()
        }

  @spec submit(t(), term(), term()) ::
          {:new, handle(), t()} | {:existing, handle()} | {:error, atom()}
  def submit(receipts, goal, submission_id) do
    with :ok <- validate_goal(goal), {:ok, id} <- validate_id(submission_id) do
      digest = :crypto.hash(:sha256, goal)
      live_limit = SessionManager.task_conversation_limit()

      case Map.fetch(receipts.by_submission, id) do
        {:ok, handle} ->
          match_submission(receipts.records[handle], handle, digest)

        :error when receipts.pending >= @max_pending ->
          {:error, :pending_capacity}

        :error when map_size(receipts.live) >= live_limit ->
          {:error, :live_capacity}

        :error ->
          handle = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)

          record = %{
            submission_id: id,
            digest: digest,
            session: nil,
            monitor: nil,
            request: nil,
            terminal: nil
          }

          {:new, handle,
           %{
             receipts
             | records: Map.put(receipts.records, handle, record),
               by_submission: Map.put(receipts.by_submission, id, handle),
               pending: receipts.pending + 1
           }}
      end
    end
  end

  @spec match_submission(receipt(), handle(), binary()) ::
          {:existing, handle()} | {:error, :submission_conflict}
  defp match_submission(%{digest: digest}, handle, digest), do: {:existing, handle}
  defp match_submission(_record, _handle, _digest), do: {:error, :submission_conflict}

  @spec reserve_live(t(), String.t()) :: {:ok, t()} | :already_reserved | {:error, :live_capacity}
  def reserve_live(%__MODULE__{live: live} = receipts, id) do
    cond do
      Map.has_key?(live, id) -> :already_reserved
      map_size(live) >= SessionManager.task_conversation_limit() -> {:error, :live_capacity}
      true -> {:ok, %{receipts | live: Map.put(live, id, make_ref())}}
    end
  end

  @spec release_live(t(), String.t(), reference()) :: t()
  def release_live(%__MODULE__{live: live} = receipts, id, token) do
    if Map.fetch(live, id) == {:ok, token},
      do: %{receipts | live: Map.delete(live, id)},
      else: receipts
  end

  @spec fetch(t(), term()) :: {:ok, receipt()} | {:error, :unknown_or_expired}
  def fetch(%__MODULE__{records: records}, handle) do
    case Map.fetch(records, handle) do
      {:ok, record} -> {:ok, record}
      :error -> {:error, :unknown_or_expired}
    end
  end

  @spec watch(t(), handle(), pid()) :: {:ok, t()} | :stale
  def watch(receipts, handle, session) do
    case fetch(receipts, handle) do
      {:ok, %{session: nil, terminal: nil} = record} ->
        {:ok,
         put(receipts, handle, %{record | session: session, monitor: Process.monitor(session)})}

      _stale ->
        :stale
    end
  end

  @spec accepted(t(), handle(), pid(), String.t()) :: t()
  def accepted(receipts, handle, session, request) do
    case fetch(receipts, handle) do
      {:ok, %{session: ^session, request: nil, terminal: nil} = record} ->
        put(receipts, handle, %{record | request: request})

      _stale ->
        receipts
    end
  end

  @spec completed(t(), handle(), pid(), String.t(), TaskTurn.result()) :: t()
  def completed(receipts, handle, session, request, result) do
    case fetch(receipts, handle) do
      {:ok, %{session: ^session, request: ^request, terminal: nil} = record} ->
        settle(receipts, handle, record, result)

      _stale ->
        receipts
    end
  end

  @spec refused(t(), handle(), :failed | :stopped, String.t()) :: t()
  def refused(receipts, handle, status, reason) do
    case fetch(receipts, handle) do
      {:ok, %{request: nil, terminal: nil} = record} ->
        settle(receipts, handle, record, TaskTurn.failure(status, reason))

      _stale ->
        receipts
    end
  end

  @spec down(t(), reference(), pid(), term()) :: {:ok, t()} | :unrelated
  def down(%__MODULE__{pending: 0}, _ref, _pid, _reason), do: :unrelated

  def down(receipts, ref, pid, reason) do
    case Enum.find(receipts.records, fn {_, record} ->
           record.monitor == ref and record.session == pid
         end) do
      {handle, record} ->
        result =
          if reason in [:normal, :shutdown] or match?({:shutdown, _}, reason),
            do: TaskTurn.failure(:stopped, "The conversation stopped."),
            else: TaskTurn.failure(:failed, "The session exited before reporting a result.")

        {:ok, settle(receipts, handle, record, result)}

      nil ->
        :unrelated
    end
  end

  @spec put(t(), handle(), receipt()) :: t()
  defp put(receipts, handle, record),
    do: %{receipts | records: Map.put(receipts.records, handle, record)}

  @spec settle(t(), handle(), receipt(), TaskTurn.result()) :: t()
  defp settle(receipts, handle, record, result) do
    if record.monitor, do: Process.demonitor(record.monitor, [:flush])
    record = %{record | session: nil, monitor: nil, request: nil, terminal: result}
    receipts = put(receipts, handle, record)
    settled = :queue.in(handle, receipts.settled || :queue.new())
    receipts = %{receipts | settled: settled, pending: receipts.pending - 1}

    if :queue.len(settled) > @max_settled do
      {{:value, oldest}, kept} = :queue.out(settled)
      {expired, records} = Map.pop!(receipts.records, oldest)

      %{
        receipts
        | settled: kept,
          records: records,
          by_submission: Map.delete(receipts.by_submission, expired.submission_id)
      }
    else
      receipts
    end
  end

  @spec validate_goal(term()) :: :ok | {:error, :invalid_goal}
  defp validate_goal(goal) when is_binary(goal) and byte_size(goal) <= 16_384 do
    if String.valid?(goal) and String.trim(goal) != "", do: :ok, else: {:error, :invalid_goal}
  end

  defp validate_goal(_), do: {:error, :invalid_goal}

  @spec validate_id(term()) :: {:ok, String.t()} | {:error, :invalid_submission_id}
  defp validate_id(id) when is_binary(id) and byte_size(id) == 36 do
    if Regex.match?(@uuid, id),
      do: {:ok, String.downcase(id, :ascii)},
      else: {:error, :invalid_submission_id}
  end

  defp validate_id(_), do: {:error, :invalid_submission_id}
end
