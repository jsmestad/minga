defmodule Minga.Buffer.TaskReject do
  @moduledoc """
  Observes the exact pending units of one task across open buffers and the project review index.

  Observation and execution each acquire indexed files with leases owned by their short-lived worker. A confirmed command can act only on offers from that observation. A reopened file must still hold the same durable checkpoint and exact units. Unavailable files are reported, never reselected.

  Each file is independent. The file that launched the command goes last, and only when every other file succeeded.
  """

  alias Minga.Buffer
  alias Minga.Buffer.Author
  alias Minga.Buffer.Process, as: BufferProcess

  @typedoc "A file to reject in: a running buffer, or the path of a file from the review index."
  @type target :: pid() | String.t()

  @typedoc """
  What happened in one file:

  - `{:rejected, steps}`: the task's steps were reverted and the file written.
  - `:held`: the file `SPC a u` was pressed in, kept because another file failed.
  - `:deleted_text_lost`: a file Minga deleted whose text no record kept after a restart, so it cannot come back.
  - `{:blocked, :you}`: your edit inside the task's change keeps the revert from being exact; *Messages* has the line.
  - `{:error, reason}`: the buffer refused or could not be reached.
  """
  @type outcome ::
          {:rejected, non_neg_integer()}
          | :held
          | :deleted_text_lost
          | {:blocked, :you}
          | {:error, term()}

  @typedoc "One file's result: its path (or `nil` for a buffer without one) and what happened."
  @type result :: {String.t() | nil, outcome()}

  @typedoc """
  Options for observation and execution:

  - `:skip`: buffers to leave alone, such as the origin during observation or a file whose save failed.
  - `:events_registry`: where buffers started for the reject announce themselves.
  - `:acquire_opts`: more options for `Minga.Buffer.acquire_file/3`, such as `:swap_dir`.
  """
  @type option ::
          {:skip, [pid()]}
          | {:events_registry, Minga.Events.registry()}
          | {:acquire_opts, keyword()}

  @type offer :: BufferProcess.task_reject_offer()
  @type entry :: offer() | {:unavailable, result()}
  @type scope :: %{
          changes: non_neg_integer(),
          files: non_neg_integer(),
          complete?: boolean(),
          entries: [entry()]
        }
  @typep acquisition :: {:ok, pid()} | {:error, String.t(), term()}

  @doc "Observes pending units without deciding them. Run in a short-lived worker that owns indexed leases."
  @spec scope({:minga, Author.id()}, [target()], [option()]) :: scope()
  def scope({:minga, id} = task, targets, opts) when is_binary(id) do
    skipped = MapSet.new(Keyword.get(opts, :skip, []))

    targets
    |> visit_targets(opts, skipped, &observe_scope(&1, &2, task))
    |> Enum.reduce(%{changes: 0, files: 0, complete?: true, entries: []}, fn
      {:unavailable, _} = unavailable, scope ->
        %{scope | complete?: false, entries: [unavailable | scope.entries]}

      {offer, count}, scope ->
        %{
          scope
          | changes: scope.changes + count,
            files: scope.files + if(is_binary(offer.path), do: 1, else: 0),
            entries: [offer | scope.entries]
        }
    end)
    |> Map.update!(:entries, &Enum.reverse/1)
  end

  @spec observe_scope(acquisition(), target(), {:minga, Author.id()}) ::
          [{:unavailable, result()} | {offer(), pos_integer()}]
  defp observe_scope({:error, path, reason}, _candidate, _task),
    do: [{:unavailable, {path, {:error, reason}}}]

  defp observe_scope({:ok, buffer}, candidate, task) do
    case BufferProcess.prepare_task_reject(buffer, {:task, task}, is_binary(candidate)) do
      {:ok, offer, ^task, count} ->
        [{offer, count}]

      :empty when is_binary(candidate) ->
        missing_history(buffer, candidate)

      :empty ->
        []
    end
  catch
    :exit, reason ->
      path = if is_binary(candidate), do: candidate
      [{:unavailable, {path, {:error, {:buffer_unavailable, reason}}}}]
  end

  @spec missing_history(pid(), Path.t()) :: [{:unavailable, result()}]
  defp missing_history(buffer, path) do
    if Buffer.prepare_review(buffer, :latest) == :empty do
      why =
        if Buffer.minga_only?(buffer) and not File.exists?(path),
          do: :deleted_text_lost,
          else: {:error, :history_unavailable}

      [{:unavailable, {path, why}}]
    else
      []
    end
  end

  @doc "Decides only the observed offers, holding the origin if another file could not be decided."
  @spec decide([entry()], offer() | nil, [option()]) :: [result()]
  def decide(entries, last, opts) do
    Task.async(fn -> decide_holding(entries, last, opts) end)
    |> Task.await(:infinity)
  end

  @spec decide_holding([entry()], offer() | nil, [option()]) :: [result()]
  defp decide_holding(entries, last, opts) do
    skipped = MapSet.new(Keyword.get(opts, :skip, []))

    reversed =
      Enum.reduce(entries, [], fn
        {:unavailable, result}, acc ->
          [result | acc]

        offer, acc ->
          if MapSet.member?(skipped, offer.buffer),
            do: acc,
            else: [decide_offer(offer, opts) | acc]
      end)

    Enum.reverse(reversed, decide_last(last, reversed, opts))
  end

  @spec decide_last(offer() | nil, [result()], [option()]) :: [result()]
  defp decide_last(nil, _results, _opts), do: []

  defp decide_last(offer, results, opts) do
    if Enum.all?(results, &match?({_, {:rejected, _}}, &1)),
      do: [decide_offer(offer, opts)],
      else: [{offer.path, :held}]
  end

  @spec visit_targets([target()], [option()], MapSet.t(pid() | nil), (acquisition(), target() ->
                                                                        [item])) ::
          [item]
        when item: term()
  defp visit_targets(targets, opts, skipped, visit) do
    {items, _seen} =
      Enum.flat_map_reduce(targets, skipped, fn candidate, seen ->
        visit_target(buffer_for(candidate, opts), candidate, seen, visit)
      end)

    items
  end

  @spec visit_target(acquisition(), target(), MapSet.t(pid() | nil), (acquisition(), target() ->
                                                                        [item])) ::
          {[item], MapSet.t(pid() | nil)}
        when item: term()
  defp visit_target({:ok, buffer} = found, candidate, seen, visit) do
    if MapSet.member?(seen, buffer),
      do: {[], seen},
      else: {visit.(found, candidate), MapSet.put(seen, buffer)}
  end

  defp visit_target({:error, _, _} = unavailable, candidate, seen, visit),
    do: {visit.(unavailable, candidate), seen}

  @spec decide_offer(offer(), [option()]) :: result()
  defp decide_offer(offer, opts) do
    result =
      case offered_buffer(offer, opts) do
        {:ok, buffer} -> reject_in(buffer, offer)
        {:error, _path, reason} -> {:error, reason}
      end

    {offer.path, result}
  catch
    :exit, reason -> {offer.path, {:error, {:buffer_unavailable, reason}}}
  end

  @spec reject_in(pid(), offer()) :: outcome()
  defp reject_in(buffer, offer) do
    case BufferProcess.reject_task_offer(buffer, offer) do
      {:ok, receipts} -> {:rejected, length(receipts)}
      {:blocked, {:overlaps, :you}} -> {:blocked, :you}
      {:blocked, other} -> {:error, {:blocked, other}}
      {:error, _} = error -> error
    end
  end

  @spec offered_buffer(offer(), [option()]) :: acquisition()
  defp offered_buffer(%{checkpoint: checkpoint, path: path}, opts)
       when is_binary(checkpoint) and is_binary(path),
       do: buffer_for(path, opts)

  defp offered_buffer(%{buffer: buffer}, _opts), do: {:ok, buffer}

  @spec buffer_for(target(), [option()]) :: {:ok, pid()} | {:error, String.t(), term()}
  defp buffer_for(buffer, _opts) when is_pid(buffer), do: {:ok, buffer}

  defp buffer_for(path, opts) when is_binary(path) do
    registry = Keyword.get(opts, :events_registry, Minga.Events.default_registry())
    acquire = [lease: self(), allow_missing: true] ++ Keyword.get(opts, :acquire_opts, [])

    case Buffer.acquire_file(path, registry, acquire) do
      {:ok, buffer, _origin} -> {:ok, buffer}
      {:error, reason} -> {:error, path, reason}
    end
  end
end
