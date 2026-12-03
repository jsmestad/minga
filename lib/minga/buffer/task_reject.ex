defmodule Minga.Buffer.TaskReject do
  @moduledoc """
  Rejects one Minga task in every file it edited, file by file, each in its own buffer process (ADR-0012, decision 6).

  `SPC a u` passes the buffers you have open and the files of the project's review index (`Minga.Session.ReviewIndex`), so a file nobody has open is covered too. Each buffer reverts the task's steps through `Minga.Buffer.undo_agent_session/2` and, having nothing unsaved, writes its file in the same order as a Minga edit. A file with no buffer gets one through `Minga.Buffer.acquire_file/3`, leased by a short-lived process that ends when the reject does, so a buffer opened only for this closes again once its record is on disk.

  A file that fails does not stop the rest: the files already rejected stay rejected, and the result names each file with what happened, so running the reject again finishes the task once the cause is dealt with. The buffer passed as `:last` (the one `SPC a u` was pressed in) goes after every other file, and only when they all succeeded. Otherwise it keeps the task's changes, so pressing `SPC a u` there again still finds the task.
  """

  alias Minga.Buffer
  alias Minga.Buffer.Author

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
  Options:

  - `:last`: the buffer `SPC a u` was pressed in. It is rejected last, and only when every other file succeeded. Given as `{buffer, target}`, it rejects exactly the target you confirmed there (`Minga.Buffer.decide_review/3`), and refuses with `{:error, :stale_review}` when the task's changes there moved since.
  - `:skip`: buffers to leave alone, such as files whose save failed, even when a path from the index names them.
  - `:events_registry`: where buffers started for the reject announce themselves.
  - `:acquire_opts`: more options for `Minga.Buffer.acquire_file/3`, such as `:swap_dir`.
  """
  @type option ::
          {:last, pid() | {pid(), Minga.Buffer.Process.review_target()}}
          | {:skip, [pid()]}
          | {:events_registry, Minga.Events.registry()}
          | {:acquire_opts, keyword()}

  @doc """
  Rejects `task` in each target that holds its changes, and returns what happened in each of them, in order.

  Targets the task never edited are left out of the result. The same file named twice (an open buffer and its path in the index) is rejected once.
  """
  @spec run(Author.t() | {:minga, :untasked}, [target()], [option()]) :: [result()]
  def run(task, targets, opts \\ [])

  # Minga's edits without a task have no other files to look in: only the buffer you pressed it in.
  def run({:minga, :untasked} = task, _targets, opts), do: run_holding(task, [], opts)

  def run({:minga, task_id} = task, targets, opts) when is_binary(task_id),
    do: run_holding(task, targets, opts)

  @spec run_holding(Author.t() | {:minga, :untasked}, [target()], [option()]) :: [result()]
  defp run_holding(task, targets, opts) do
    # The process that runs the reject holds the leases, so they end with it.
    fn -> reject_all(task, targets, opts) end
    |> Task.async()
    |> Task.await(:infinity)
  end

  @spec reject_all(Author.t(), [target()], [option()]) :: [result()]
  defp reject_all(task, targets, opts) do
    last = Keyword.get(opts, :last)

    # A path from the index can name a buffer already decided elsewhere: the one rejected last, or one skipped.
    skipped = MapSet.new([last_buffer(last) | Keyword.get(opts, :skip, [])])

    {results, _seen} =
      Enum.flat_map_reduce(targets, skipped, fn target, seen ->
        case buffer_for(target, opts) do
          {:ok, buffer} -> reject_once(task, buffer, seen)
          {:error, path, reason} -> {[{path, {:error, reason}}], seen}
        end
      end)

    results ++ reject_last(task, last, results)
  end

  @spec last_buffer(pid() | {pid(), term()} | nil) :: pid() | nil
  defp last_buffer({buffer, _target}), do: buffer
  defp last_buffer(buffer), do: buffer

  @spec reject_last(Author.t(), pid() | {pid(), term()} | nil, [result()]) :: [result()]
  defp reject_last(_task, nil, _results), do: []

  defp reject_last(task, last, results) do
    buffer = last_buffer(last)

    cond do
      not Enum.all?(results, &match?({_path, {:rejected, _steps}}, &1)) ->
        if edited?(task, buffer), do: [{path(buffer), :held}], else: []

      is_pid(last) ->
        {result, _seen} = reject_once(task, last, MapSet.new())
        result

      true ->
        decide_target(last)
    end
  end

  # The target you confirmed in the file you pressed `SPC a u` in, decided exactly, or not at all.
  @spec decide_target({pid(), Minga.Buffer.Process.review_target()}) :: [result()]
  defp decide_target({buffer, target}) do
    path = path(buffer)

    if unsaved_file?(buffer, path) do
      [{path, {:error, :unsaved_edits}}]
    else
      case Buffer.decide_review(buffer, target, :reject) do
        {:ok, receipts} -> [{path, {:rejected, length(receipts)}}]
        {:blocked, {:overlaps, :you}} -> [{path, {:blocked, :you}}]
        {:blocked, other} -> [{path, {:error, {:blocked, other}}}]
        {:error, reason} -> [{path, {:error, reason}}]
      end
    end
  catch
    :exit, reason -> [{path(buffer), {:error, {:buffer_unavailable, reason}}}]
  end

  @spec reject_once(Author.t(), pid(), MapSet.t(pid())) :: {[result()], MapSet.t(pid())}
  defp reject_once(task, buffer, seen) do
    if MapSet.member?(seen, buffer),
      do: {[], seen},
      else: {reject_in(task, buffer), MapSet.put(seen, buffer)}
  end

  @spec reject_in(Author.t(), pid()) :: [result()]
  defp reject_in(task, buffer) do
    path = path(buffer)

    cond do
      not edited?(task, buffer) -> lost_deletion(buffer, path)
      # The editor saves first; a reject must never write your unsaved text, or leave the file behind the buffer.
      unsaved_file?(buffer, path) -> [{path, {:error, :unsaved_edits}}]
      true -> revert(task, buffer, path)
    end
  catch
    :exit, reason -> [{path(buffer), {:error, {:buffer_unavailable, reason}}}]
  end

  @spec revert(Author.t(), pid(), String.t() | nil) :: [result()]
  defp revert(task, buffer, path) do
    case Buffer.undo_agent_session(buffer, task) do
      {:ok, steps} -> [{path, {:rejected, steps}}]
      :empty -> []
      {:blocked, {:overlaps, :you}} -> [{path, {:blocked, :you}}]
      {:blocked, other} -> [{path, {:error, {:blocked, other}}}]
      {:error, reason} -> [{path, {:error, reason}}]
    end
  end

  # A file the review index lists as unreviewed, missing on disk and with no Minga changes in its buffer is a
  # deletion whose text was not kept after a restart: nothing can bring it back, so the reject is refused.
  @spec lost_deletion(pid(), String.t() | nil) :: [result()]
  defp lost_deletion(buffer, path) when is_binary(path) do
    if Buffer.minga_only?(buffer) and not File.exists?(path) and
         Buffer.prepare_review(buffer, :latest) == :empty,
       do: [{path, :deleted_text_lost}],
       else: []
  end

  defp lost_deletion(_buffer, _path), do: []

  @spec edited?(Author.t(), pid()) :: boolean()
  defp edited?({:minga, task_id}, buffer) do
    Buffer.minga_changes(buffer, task_id) != []
  catch
    :exit, _reason -> false
  end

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

  # A buffer without a file has nothing on disk to restore, so its unsaved text does not matter here.
  @spec unsaved_file?(pid(), String.t() | nil) :: boolean()
  defp unsaved_file?(_buffer, nil), do: false
  defp unsaved_file?(buffer, _path), do: Buffer.dirty?(buffer)

  @spec path(pid()) :: String.t() | nil
  defp path(buffer) do
    Buffer.file_path(buffer)
  catch
    :exit, _reason -> nil
  end
end
