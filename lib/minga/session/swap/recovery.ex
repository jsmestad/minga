defmodule Minga.Session.Swap.Recovery do
  @moduledoc """
  Scans the swap directory for orphaned swap files and determines
  which ones are recoverable.

  A swap file is recoverable when:
  - It parses correctly (valid MINGA_SWAP_V1 header)
  - The OS PID that wrote it is no longer alive (`kill -0` check)
  - The original file still exists on disk

  Swap files written by a still-running Minga instance are left alone.
  Corrupt swap files are cleaned up automatically.
  Recognized generation temporary files are removed only after their owner OS process exits.
  """

  alias Minga.Session.Swap

  @typedoc "A recoverable swap file entry."
  @type entry :: %{
          path: String.t(),
          swap_path: String.t(),
          swap_mtime: integer(),
          changed_since?: boolean()
        }

  @typedoc """
  One swap file with unsaved text that is waiting, with what a person needs to decide about it.

  `project` is the canonical root of the project the file is in, or `nil`. `lines` counts the lines of the unsaved text. `changed_lines` counts the lines that differ from the file on disk (a rewritten line counts once, and lines that only moved do not count); it is `nil` when the file is gone or cannot be read.
  """
  @type waiting_entry :: %{
          path: String.t(),
          swap_path: String.t(),
          source: Swap.identity(),
          swap_mtime: integer(),
          changed_since?: boolean(),
          project: String.t() | nil,
          file_exists?: boolean(),
          lines: non_neg_integer(),
          changed_lines: pos_integer() | nil
        }

  @typedoc """
  Which recoverable swap files a scan returns.

  `:all` returns every one. `{:project, root}` returns those whose file is inside `root`. `{:file, path}` returns the one for that file, and `{:files, paths}` those for any of the files. `{:any, scopes}` returns what any of the scopes returns. A swap outside the scope keeps its unsaved text on disk until its own project or file is opened: no scan drops unsaved text that it does not return.
  """
  @type scope ::
          :all
          | {:project, String.t()}
          | {:file, String.t()}
          | {:files, [String.t()]}
          | {:any, [scope()]}

  @typedoc "Options for scan and recovery operations. `:roots` and `:outside` apply to `recoverable_projects/1` only."
  @type option ::
          {:swap_dir, String.t()}
          | {:pid_alive?, (integer() -> boolean())}
          | {:owner_alive?, (Swap.metadata() -> boolean())}
          | {:scope, scope()}
          | {:roots, [String.t()]}
          | {:outside, scope()}

  @typedoc "Unsaved text waiting in one project. `root` is `nil` for files outside any project."
  @type waiting_project :: %{root: String.t() | nil, files: pos_integer()}

  # `:saved` loses nothing: the file already holds the text.
  # `:unparseable` names no file, so only an unscoped scan removes it.
  # `:left_alone` is a swap that a running editor owns, or one that cannot be read right now.
  @typep verdict ::
           {:recoverable, entry()}
           | {:saved, swap_path :: String.t()}
           | {:unparseable, swap_path :: String.t()}
           | {:damaged_review, swap_path :: String.t()}
           | :left_alone

  @doc """
  Scans the swap directory and returns the recoverable entries in scope.

  Each entry contains the original file path, the swap file path, the time the swap was written, and `changed_since?`: whether the file was written after the swap. The caller decides what to do with them. An entry with `changed_since?` holds text that is older than the file, so it is for the user to look at, not to put back unasked.

  ## The lifetime of a swap file

  A swap file is never removed for its age. It leaves the disk only when:

  - its text is recovered (`recover/1`) or the user declines it (`discard/1`);
  - the buffer that wrote it is saved, closed, or its editor quits on the user's decision;
  - this scan finds that its owner has exited and the file on disk already holds the same text, so nothing is unsaved;
  - an unscoped scan (`:all`) finds a swap that cannot be parsed and whose owner has exited. This is logged as a warning. A scoped scan leaves it, because it cannot tell whose it is.

  A swap whose file no longer exists, or cannot be read, is still recoverable: the swap is the only copy of that text. A swap that cannot itself be read right now is left alone.

  A swap whose owner is still running belongs to that editor and is left alone.

  ## Options

  - `:swap_dir` - override the default swap directory (for testing)
  - `:owner_alive?` - decides whether the run that wrote a swap is alive (default `Minga.Session.Swap.owner_alive?/1`)
  - `:pid_alive?` - decides it from the process id alone, and replaces `:owner_alive?` too (for testing)
  - `:scope` - which entries to return (default `:all`); see `t:scope/0`
  """
  @spec scan([option()]) :: [entry()]
  def scan(opts \\ []) do
    dir = Swap.swap_dir(opts)
    pid_alive? = Keyword.get(opts, :pid_alive?, &Swap.pid_alive?/1)
    owner_alive? = owner_check(opts)
    scope = Keyword.get(opts, :scope, :all)

    case File.ls(dir) do
      {:ok, files} ->
        sweep_orphaned_temporary_files(dir, files, pid_alive?)

        dir
        |> verdicts(files, pid_alive?, owner_alive?)
        |> Enum.flat_map(&apply_verdict(&1, scope))

      {:error, _} ->
        []
    end
  end

  @doc """
  Lists the projects that have unsaved text waiting in swap files, with the number of files in each.

  It reads the swap directory and removes nothing. A project home or a startup message uses it to say where unsaved text is waiting, so a swap for a project that is not open is never invisible. Files outside any project are counted under a `nil` root.

  Pass `roots:` with the project roots the caller knows (for example its recent projects) to count each file under the deepest of those roots that contains it. Without `roots:`, each file is counted under the nearest project marker above it. A scan with `scope: {:project, root}` returns every file inside `root`, so when one known root contains another, the outer root's count leaves out the files counted under the inner one.

  Pass `outside:` with a scope to leave out the files that a scan with that scope returns. An editor uses it to count the text that is waiting in other places than the one it opened.
  """
  @spec recoverable_projects([option()]) :: [waiting_project()]
  def recoverable_projects(opts \\ []) do
    dir = Swap.swap_dir(opts)
    pid_alive? = Keyword.get(opts, :pid_alive?, &Swap.pid_alive?/1)
    owner_alive? = owner_check(opts)

    case File.ls(dir) do
      {:ok, files} ->
        dir
        |> verdicts(files, pid_alive?, owner_alive?)
        |> Enum.flat_map(fn
          {:recoverable, entry} -> [entry]
          _removed_or_left_alone -> []
        end)
        |> reject_inside(Keyword.get(opts, :outside))
        |> Enum.map(&project_root(&1.path, Keyword.get(opts, :roots)))
        |> Enum.frequencies()
        |> Enum.map(fn {root, count} -> %{root: root, files: count} end)
        |> Enum.sort_by(&{is_nil(&1.root), &1.root})

      {:error, _} ->
        []
    end
  end

  @doc """
  Lists every swap file whose unsaved text is waiting, newest first, with its project, when it was written and how much of it differs from the file.

  It reads the swap directory and removes nothing. This is the list a person looks at to recover or discard text that no start has put back: text of a project that is not open, of a project whose directory is gone, or text that was held back because its file changed afterwards.
  """
  @spec waiting([option()]) :: [waiting_entry()]
  def waiting(opts \\ []) do
    dir = Swap.swap_dir(opts)
    owner_alive? = owner_check(opts)

    case File.ls(dir) do
      {:ok, files} ->
        for name <- files,
            String.ends_with?(name, ".swap"),
            entry <- waiting_entry(Path.join(dir, name), owner_alive?) do
          entry
        end
        |> Enum.sort_by(& &1.swap_mtime, :desc)

      {:error, _} ->
        []
    end
  end

  @doc """
  Counts the files in scope whose review marks cannot come back, and leaves their changes untracked.

  A file's marks cannot come back when its review record, left by a run that is no longer alive, has unreviewed Minga changes but neither of its checkpoints describes the bytes on disk and it kept no text to rebase them onto, or when the record's review data cannot be read. The first kind is removed, so a later start does not count it again and the file simply opens without those marks. The second kind is moved aside unchanged (`Minga.Session.Swap.hold/1`) for the same reason. Records with unsaved text are never touched. The caller says it once per start: "Could not restore review marks for N files; their changes are now untracked."
  """
  @spec lost_review_marks([option()]) :: non_neg_integer()
  def lost_review_marks(opts \\ []) do
    dir = Swap.swap_dir(opts)
    owner_alive? = owner_check(opts)
    scope = Keyword.get(opts, :scope, :all)

    case File.ls(dir) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".swap"))
        |> Enum.flat_map(&lost_review(Path.join(dir, &1), owner_alive?, scope))
        |> Enum.uniq()
        |> length()

      {:error, _reason} ->
        0
    end
  end

  @spec lost_review(String.t(), owner_check(), scope()) :: [String.t()]
  defp lost_review(swap_path, owner_alive?, scope) do
    case Swap.read(swap_path) do
      {:ok, %{kind: :clean, path: path} = meta, ""} ->
        if not Map.get(meta, :held?, false) and in_scope?(path, scope) and not owner_alive?.(meta),
          do: retire_lost_review(review_lost(meta), swap_path, path),
          else: []

      _unsaved_text_or_unreadable ->
        []
    end
  end

  @spec review_lost(Swap.metadata()) :: :remove | :hold | :restorable
  defp review_lost(%{review: :invalid}), do: :hold

  defp review_lost(%{path: path, review: %{text: nil} = review}) do
    if unreviewed_record?(review), do: disk_lost(path, review), else: :restorable
  end

  defp review_lost(_restorable_legacy_or_unknown), do: :restorable

  @spec unreviewed_record?(Swap.review()) :: boolean()
  defp unreviewed_record?(%{unreviewed: true}), do: true
  defp unreviewed_record?(%{pending: %{unreviewed: true}}), do: true
  defp unreviewed_record?(_review), do: false

  # Neither checkpoint describes the bytes on disk. A file that is gone or unreadable is left for later.
  @spec disk_lost(String.t(), Swap.review()) :: :remove | :restorable
  defp disk_lost(path, review) do
    case File.read(path) do
      {:ok, disk} ->
        digest = :crypto.hash(:sha256, disk)

        if match?({^digest, _}, review.saved) or pending_checkpoint(review, digest) != nil,
          do: :restorable,
          else: :remove

      {:error, _reason} ->
        :restorable
    end
  end

  @spec retire_lost_review(:remove | :hold | :restorable, String.t(), String.t()) :: [String.t()]
  defp retire_lost_review(:restorable, _swap_path, _path), do: []

  defp retire_lost_review(:remove, swap_path, path) do
    _result = File.rm(swap_path)
    [path]
  end

  defp retire_lost_review(:hold, swap_path, path) do
    _result = Swap.hold(swap_path)
    [path]
  end

  @doc """
  Reads the exact publication and unsaved bytes of a swap file, and leaves the swap where it is.

  The reader does not own the text yet. The swap leaves the disk when a buffer takes the text over (`Minga.Buffer.adopt_recovered_text/3`), so a failure between reading and showing the text loses nothing.
  """
  @spec read(String.t()) :: {:ok, Swap.identity(), binary()} | {:error, term()}
  def read(swap_path) when is_binary(swap_path) do
    case Swap.read(swap_path) do
      {:ok, %{kind: :clean}, _content} -> {:error, :no_unsaved_text}
      {:ok, meta, content} -> {:ok, Swap.identity(meta, content), content}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Finds the latest eligible review checkpoint for bytes already loaded from disk.

  `{:ok, checkpoint, meta}` is a checkpoint, committed or pending, that describes exactly these bytes. `{:rebase, checkpoint, text, meta}` is the committed checkpoint of a file that changed outside Minga since, with the text it describes, so the caller can restore it against `text` and record the difference to the bytes on disk as untracked changes. `:none` means no checkpoint applies.
  """
  @spec clean_for(String.t(), binary(), [option()]) ::
          {:ok, Swap.saved_review(), Swap.metadata()}
          | {:rebase, Swap.saved_review(), binary(), Swap.metadata()}
          | :none
          | {:error, :invalid_review, String.t()}
  def clean_for(path, disk, opts \\ []) when is_binary(path) and is_binary(disk) do
    own_pid = Swap.os_pid()
    owner_alive? = owner_check(opts)

    path
    |> Swap.paths_for_file(opts)
    |> Enum.reduce(nil, &latest_review(&1, path, &2, own_pid, owner_alive?))
    |> attachable_review(disk)
  end

  @spec latest_review(
          String.t(),
          String.t(),
          {Swap.metadata(), binary()} | nil,
          integer(),
          owner_check()
        ) :: {Swap.metadata(), binary()} | nil
  defp latest_review(swap_path, path, previous, own_pid, owner_alive?),
    do: newer_record(Swap.read(swap_path), path, previous, own_pid, owner_alive?)

  # A record this run wrote, or one of a run that has ended, replaces `previous` when it was written later.
  @spec newer_record(
          {:ok, Swap.metadata(), binary()} | {:error, term()},
          String.t(),
          {Swap.metadata(), binary()} | nil,
          integer(),
          owner_check()
        ) :: {Swap.metadata(), binary()} | nil
  defp newer_record(
         {:ok, %{held?: true, kind: :dirty}, _content},
         _path,
         previous,
         _own,
         _alive?
       ),
       do: previous

  defp newer_record(
         {:ok, %{path: path, revision: {_, _, _}, os_pid: pid} = meta, content},
         path,
         previous,
         own_pid,
         owner_alive?
       ) do
    if (pid == own_pid or not owner_alive?.(meta)) and newer_review?(meta, previous),
      do: {meta, content},
      else: previous
  end

  defp newer_record(_legacy_or_unavailable, _path, previous, _own_pid, _owner_alive?),
    do: previous

  @doc """
  The files whose latest review record says Minga's changes in them are unreviewed, sorted.

  This is what a project's index of unreviewed files is rebuilt from (`Minga.Session.ReviewIndex`). A record counts when this run wrote it or its run has ended, and the latest such record for a file decides, as it does when the file is opened (`clean_for/3`). `:scope` limits the files, as in `scan/1`. Records moved aside because they could not be read do not count.
  """
  @spec unreviewed_files([option()]) :: [String.t()]
  def unreviewed_files(opts \\ []) do
    dir = Swap.swap_dir(opts)
    own_pid = Swap.os_pid()
    owner_alive? = owner_check(opts)
    scope = Keyword.get(opts, :scope, :all)

    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.ends_with?(&1, ".swap"))
        |> Enum.reduce(
          %{},
          &latest_in_scope(Path.join(dir, &1), &2, own_pid, owner_alive?, scope)
        )
        |> Enum.flat_map(&unreviewed_path/1)
        |> Enum.sort()

      {:error, _reason} ->
        []
    end
  end

  @doc "Whether `path` is inside the project at `root`, both resolved through symlinks, as a `{:project, root}` scope decides."
  @spec in_project?(String.t(), String.t()) :: boolean()
  def in_project?(path, root) when is_binary(path) and is_binary(root),
    do: in_scope?(path, {:project, root})

  @spec unreviewed_path({String.t(), {Swap.metadata(), binary()}}) :: [String.t()]
  defp unreviewed_path({path, {meta, _no_text}}),
    do: if(unreviewed_meta?(meta), do: [path], else: [])

  @doc "Whether the latest review record of `path` says Minga's changes in it are unreviewed, by the rules of `unreviewed_files/1`."
  @spec unreviewed_file?(String.t(), [option()]) :: boolean()
  def unreviewed_file?(path, opts \\ []) when is_binary(path) do
    own_pid = Swap.os_pid()
    owner_alive? = owner_check(opts)

    path
    |> Swap.paths_for_file(opts)
    |> Enum.reduce(nil, &latest_review(&1, path, &2, own_pid, owner_alive?))
    |> case do
      {meta, _content} -> unreviewed_meta?(meta)
      nil -> false
    end
  end

  # Keeps only the metadata: a scan of every record must not hold every file's text at once.
  @spec latest_in_scope(String.t(), map(), integer(), owner_check(), scope()) :: map()
  defp latest_in_scope(swap_path, latest, own_pid, owner_alive?, scope) do
    case Swap.read(swap_path) do
      {:ok, %{path: path} = meta, content} ->
        if in_scope?(path, scope),
          do: keep_newer(latest, path, {:ok, meta, content}, own_pid, owner_alive?),
          else: latest

      _unreadable ->
        latest
    end
  end

  @spec keep_newer(map(), String.t(), {:ok, Swap.metadata(), binary()}, integer(), owner_check()) ::
          map()
  defp keep_newer(latest, path, {:ok, meta, _content} = read, own_pid, owner_alive?) do
    case newer_record(read, path, latest[path], own_pid, owner_alive?) do
      {^meta, _content} -> Map.put(latest, path, {meta, ""})
      _previous -> latest
    end
  end

  @spec unreviewed_meta?(Swap.metadata()) :: boolean()
  defp unreviewed_meta?(%{held?: true}), do: false
  defp unreviewed_meta?(%{review: %{} = review}), do: unreviewed_record?(review)
  defp unreviewed_meta?(_no_review), do: false

  @spec newer_review?(Swap.metadata(), {Swap.metadata(), binary()} | nil) :: boolean()
  defp newer_review?(_meta, nil), do: true

  defp newer_review?(%{revision: {owner, gen, time}}, {%{revision: {other, n, written}}, _text}),
    do: {time, owner, gen} > {written, other, n}

  @spec attachable_review({Swap.metadata(), binary()} | nil, binary()) ::
          {:ok, Swap.saved_review(), Swap.metadata()}
          | {:rebase, Swap.saved_review(), binary(), Swap.metadata()}
          | :none
          | {:error, :invalid_review, String.t()}
  defp attachable_review({%{kind: :clean, review: %{} = review} = meta, ""}, disk) do
    digest = :crypto.hash(:sha256, disk)
    pending = pending_checkpoint(review, digest)

    cond do
      match?({^digest, _}, review.saved) ->
        {:ok, review.saved, meta}

      pending != nil ->
        {:ok, pending, meta}

      review.saved != nil and is_binary(review[:text]) ->
        {:rebase, review.saved, review.text, meta}

      true ->
        :none
    end
  end

  defp attachable_review({%{kind: :dirty, review: %{} = review} = meta, disk}, disk) do
    digest = :crypto.hash(:sha256, disk)
    pending = pending_checkpoint(review, digest)

    cond do
      is_binary(review.dirty) and Swap.matches_disk_base?(meta, digest) ->
        {:ok, {digest, review.dirty}, meta}

      pending != nil ->
        {:ok, pending, meta}

      true ->
        :none
    end
  end

  defp attachable_review({%{kind: :clean, review: :invalid, swap_path: path}, ""}, _disk),
    do: {:error, :invalid_review, path}

  defp attachable_review({%{kind: :dirty, review: :invalid, swap_path: path}, disk}, disk),
    do: {:error, :invalid_review, path}

  defp attachable_review(_no_match, _disk), do: :none

  # A save or a Minga write records its checkpoint as pending before it writes the file.
  # When the file holds those bytes, the write happened and the run stopped before it promoted the checkpoint.
  @spec pending_checkpoint(Swap.review(), <<_::256>>) :: Swap.saved_review() | nil
  defp pending_checkpoint(%{pending: %{saved: {digest, _} = saved}}, digest), do: saved
  defp pending_checkpoint(_review, _digest), do: nil

  @doc """
  Removes unsaved text because the user decided against it. Keeps its last saved review checkpoint, if any.

  `{:error, :enoent}` means the swap is already gone: something else recovered or removed it meanwhile.
  """
  @spec remove(String.t()) :: :ok | {:error, term()}
  def remove(swap_path) when is_binary(swap_path) do
    case Swap.read(swap_path) do
      {:ok, %{kind: :clean}, _content} -> {:error, :no_unsaved_text}
      {:ok, meta, _content} -> discard_text(meta)
      {:error, _reason} = error -> error
    end
  end

  @doc "Discards only the publication shown in the waiting list, never a new occupant of its slot."
  @spec discard_offered(Swap.identity()) :: :ok | {:error, term()}
  def discard_offered(source) do
    with {:ok, meta, _content} <- claim_offered(source) do
      try do
        discard_text(meta)
      after
        restore_slot(meta.swap_path, source.swap_path)
      end
    end
  end

  @doc "Claims the offered swap before opening a destination buffer. A failed adoption leaves the draft available."
  @spec recover_offered(Swap.identity(), (Swap.identity(), binary() ->
                                            {:ok, pid()} | {:error, term()})) ::
          {:ok, pid()} | {:error, term()}
  def recover_offered(source, adopt) do
    with {:ok, meta, content} <- claim_offered(source) do
      case adopt.(%{source | swap_path: meta.swap_path}, content) do
        {:ok, _buffer} = adopted ->
          adopted

        {:error, _reason} = error ->
          restore_slot(meta.swap_path, source.swap_path)
          error
      end
    end
  end

  @spec claim_offered(Swap.identity()) :: {:ok, Swap.metadata(), binary()} | {:error, term()}
  defp claim_offered(%{swap_path: slot} = source) do
    with {:ok, ^source, _bytes} <- read(slot),
         {:ok, held} <- Swap.hold(slot) do
      verify_claim(source, held)
    else
      {:ok, _other, _bytes} -> {:error, :stale_swap}
      error -> error
    end
  end

  # A publisher might have replaced the slot since the first read.
  @spec verify_claim(Swap.identity(), String.t()) ::
          {:ok, Swap.metadata(), binary()} | {:error, term()}
  defp verify_claim(source, held) do
    expected = %{source | swap_path: held}

    with {:ok, meta, content} = record <- Swap.read(held),
         ^expected <- Swap.identity(meta, content) do
      record
    else
      other ->
        restore_slot(held, source.swap_path)
        if is_map(other), do: {:error, :stale_swap}, else: other
    end
  end

  # Never overwrite a new occupant. When the slot is taken, the held record remains recoverable.
  @spec restore_slot(String.t(), String.t()) :: :ok | {:error, term()}
  defp restore_slot(held, slot) do
    with :ok <- File.ln(held, slot), do: File.rm(held)
  end

  @spec discard_text(Swap.metadata()) :: :ok | {:error, term()}
  defp discard_text(%{kind: :dirty, review: %{saved: {_, _} = saved}, revision: {_, _, _}} = meta) do
    with {:ok, prepared} <- Swap.prepare_saved_only(meta, saved) do
      if Swap.current?(meta) do
        Swap.publish(prepared)
      else
        Swap.discard(prepared)
        {:error, :stale_swap}
      end
    end
  end

  defp discard_text(%{revision: _} = meta) do
    if Swap.current?(meta), do: File.rm(meta.swap_path), else: {:error, :stale_swap}
  end

  defp discard_text(%{swap_path: swap_path}), do: File.rm(swap_path)

  @doc "Deletes a swap file (user declined recovery)."
  @spec discard(String.t()) :: :ok
  def discard(swap_path) when is_binary(swap_path) do
    _result = remove(swap_path)
    :ok
  end

  @doc """
  Recovers content from a swap file.

  Returns `{:ok, file_path, content}` where content is the unsaved
  buffer text. The caller is responsible for opening a buffer with
  this content and marking it as dirty. The swap file is deleted
  after successful recovery.
  """
  @spec recover(String.t()) :: {:ok, String.t(), binary()} | {:error, term()}
  def recover(swap_path) when is_binary(swap_path) do
    case Swap.read(swap_path) do
      {:ok, %{kind: :clean}, _content} ->
        {:error, :no_unsaved_text}

      {:ok, meta, content} ->
        with :ok <- discard_text(meta), do: {:ok, meta.path, content}

      error ->
        error
    end
  end

  @typep pid_check :: (integer() -> boolean())
  @typep owner_check :: (Swap.metadata() -> boolean())

  # A parsed swap names its owner run. A caller that decides by process id alone (tests) decides this too.
  @spec owner_check([option()]) :: owner_check()
  defp owner_check(opts) do
    case Keyword.fetch(opts, :pid_alive?) do
      {:ok, pid_alive?} -> fn meta -> pid_alive?.(meta.os_pid) end
      :error -> Keyword.get(opts, :owner_alive?, &Swap.owner_alive?/1)
    end
  end

  @spec verdicts(String.t(), [String.t()], pid_check(), owner_check()) :: [verdict()]
  defp verdicts(dir, files, pid_alive?, owner_alive?) do
    files
    |> Enum.filter(&String.ends_with?(&1, ".swap"))
    |> Enum.map(&verdict(Path.join(dir, &1), pid_alive?, owner_alive?))
  end

  # Decides what a swap file is, without changing anything on disk.
  @spec verdict(String.t(), pid_check(), owner_check()) :: verdict()
  defp verdict(swap_path, pid_alive?, owner_alive?) do
    case Swap.read(swap_path) do
      {:ok, %{held?: true} = meta, content} ->
        orphan_verdict(meta, content)

      {:ok, meta, content} ->
        if owner_alive?.(meta), do: :left_alone, else: orphan_verdict(meta, content)

      {:error, :invalid_format} ->
        if owner_alive?(swap_path, pid_alive?), do: :left_alone, else: {:unparseable, swap_path}

      {:error, :invalid_review_record} ->
        if owner_alive?(swap_path, pid_alive?),
          do: :left_alone,
          else: {:damaged_review, swap_path}

      # The swap exists but cannot be read right now (permissions, an I/O error). It may hold unsaved text.
      {:error, _reason} ->
        :left_alone
    end
  end

  # A swap that cannot be parsed still names its owner in its file name: `<hash>.<os_pid>.swap`.
  # A running editor may have written it in a format this build does not know.
  @spec owner_alive?(String.t(), (integer() -> boolean())) :: boolean()
  defp owner_alive?(swap_path, pid_alive?) do
    with [pid_string] <- Regex.run(~r/\.(\d+)\.swap\z/, swap_path, capture: :all_but_first),
         {os_pid, ""} <- Integer.parse(pid_string) do
      pid_alive?.(os_pid)
    else
      _no_owner_in_name -> false
    end
  end

  @spec orphan_verdict(Swap.metadata(), binary()) :: verdict()
  defp orphan_verdict(%{kind: :clean}, _content), do: :left_alone

  defp orphan_verdict(meta, content), do: orphan_verdict(meta, content, File.read(meta.path))

  @spec orphan_verdict(Swap.metadata(), binary(), {:ok, binary()} | {:error, term()}) :: verdict()
  defp orphan_verdict(meta, content, disk) do
    case disk do
      {:ok, ^content} ->
        if Map.has_key?(meta, :revision), do: :left_alone, else: {:saved, meta.swap_path}

      # Different text, a file that no longer exists, or one that cannot be read right now.
      # The swap is the only copy of the unsaved text, so it stays recoverable.
      disk ->
        {:recoverable,
         %{
           path: meta.path,
           swap_path: meta.swap_path,
           swap_mtime: meta.mtime,
           changed_since?: changed_since?(meta, disk)
         }}
    end
  end

  # True when the file was written after the swap was. The swap's text is then older than what the file holds now,
  # so it must not replace it without the user deciding.
  @spec changed_since?(Swap.metadata(), {:ok, binary()} | {:error, term()}) :: boolean()
  defp changed_since?(%{held?: true}, _disk), do: true
  defp changed_since?(%{revision: {:invalid, _}}, _disk), do: true

  defp changed_since?(%{disk_base: _} = meta, {:ok, disk}),
    do: not Swap.matches_disk_base?(meta, :crypto.hash(:sha256, disk))

  defp changed_since?(%{path: path, mtime: swap_mtime}, _disk) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: file_mtime}} -> file_mtime > swap_mtime
      {:error, _reason} -> false
    end
  end

  @spec apply_verdict(verdict(), scope()) :: [entry()]
  defp apply_verdict({:recoverable, entry}, scope),
    do: if(in_scope?(entry.path, scope), do: [entry], else: [])

  defp apply_verdict(:left_alone, _scope), do: []

  defp apply_verdict({:saved, swap_path}, _scope) do
    File.rm(swap_path)
    []
  end

  defp apply_verdict({:damaged_review, swap_path}, :all) do
    Minga.Log.warning(:editor, "Could not read review swap #{swap_path}. It was left in place.")
    []
  end

  defp apply_verdict({:damaged_review, _path}, _scope), do: []

  defp apply_verdict({:unparseable, swap_path}, :all) do
    File.rm(swap_path)
    Minga.Log.warning(:editor, "Removed a swap file that cannot be parsed: #{swap_path}")
    []
  end

  defp apply_verdict({:unparseable, _swap_path}, _scope), do: []

  @spec in_scope?(String.t(), scope()) :: boolean()
  defp in_scope?(_path, :all), do: true
  defp in_scope?(path, {:file, file}), do: canonical(path) == canonical(file)

  defp in_scope?(path, {:files, files}) do
    file = canonical(path)
    Enum.any?(files, &(canonical(&1) == file))
  end

  defp in_scope?(path, {:project, root}), do: inside?(canonical(path), canonical(root))
  defp in_scope?(path, {:any, scopes}), do: Enum.any?(scopes, &in_scope?(path, &1))

  @spec inside?(String.t(), String.t()) :: boolean()
  defp inside?(path, root), do: String.starts_with?(path, String.trim_trailing(root, "/") <> "/")

  # Project sessions are keyed by the canonical project root, so swaps are matched the same way.
  # A project opened through a symlink still finds the swaps of its files.
  # A file that no longer exists is placed under the canonical path of its nearest existing directory.
  @spec canonical(String.t()) :: String.t()
  defp canonical(path) do
    expanded = Path.expand(path)

    case Minga.Project.Root.canonical_path(expanded) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> canonical_missing(expanded, Path.dirname(expanded))
    end
  end

  @spec canonical_missing(String.t(), String.t()) :: String.t()
  defp canonical_missing(path, path), do: path
  defp canonical_missing(path, parent), do: Path.join(canonical(parent), Path.basename(path))

  @spec waiting_entry(String.t(), owner_check()) :: [waiting_entry()]
  defp waiting_entry(path, owner_alive?) do
    case Swap.read(path) do
      {:ok, %{kind: :clean}, _content} ->
        []

      {:ok, meta, content} ->
        if meta[:held?] || not owner_alive?.(meta),
          do: describe_waiting(meta, content, File.read(meta.path)),
          else: []

      {:error, _reason} ->
        []
    end
  end

  @spec describe_waiting(Swap.metadata(), binary(), {:ok, binary()} | {:error, term()}) :: [
          waiting_entry()
        ]
  defp describe_waiting(meta, content, disk) do
    case orphan_verdict(meta, content, disk) do
      {:recoverable, entry} ->
        unsaved = text_lines(content)

        [
          Map.merge(entry, %{
            source: Swap.identity(meta, content),
            project: project_root(entry.path, nil),
            file_exists?: match?({:ok, _}, disk),
            lines: length(unsaved),
            changed_lines: changed_lines(disk, unsaved)
          })
        ]

      _not_waiting ->
        []
    end
  end

  # The lines of a text as a person counts them: a final newline ends the last line, it does not start another.
  @spec text_lines(binary()) :: [String.t()]
  defp text_lines(""), do: []

  defp text_lines(text) do
    text |> String.trim_trailing("\n") |> String.split("\n")
  end

  # How many lines differ, in time linear in the size of both texts, so one long file cannot stall the list.
  # Each text's lines are counted by content. A rewritten line is one line the unsaved text gained and one
  # the file had that it lost, and counts once: the larger of the two totals is the number a person would say.
  # The swap is listed because its text differs from the file, so the answer is never zero.
  @spec changed_lines({:ok, binary()} | {:error, term()}, [String.t()]) :: pos_integer() | nil
  defp changed_lines({:ok, text}, unsaved) do
    saved = text |> text_lines() |> Enum.frequencies()
    kept = Enum.frequencies(unsaved)

    max(max(surplus(kept, saved), surplus(saved, kept)), 1)
  end

  defp changed_lines({:error, _reason}, _unsaved), do: nil

  # The number of lines `counts` has beyond what `other` has of the same content.
  @spec surplus(%{String.t() => pos_integer()}, %{String.t() => pos_integer()}) ::
          non_neg_integer()
  defp surplus(counts, other) do
    Enum.reduce(counts, 0, fn {line, count}, total ->
      total + max(count - Map.get(other, line, 0), 0)
    end)
  end

  @spec reject_inside([entry()], scope() | nil) :: [entry()]
  defp reject_inside(entries, nil), do: entries
  defp reject_inside(entries, scope), do: Enum.reject(entries, &in_scope?(&1.path, scope))

  # With known roots, a file belongs to the deepest root that contains it, which is how a scoped scan matches it.
  # Without them, the nearest project marker above the file names its project.
  @spec project_root(String.t(), [String.t()] | nil) :: String.t() | nil
  defp project_root(path, nil) do
    case Minga.Project.Detector.detect(path) do
      {:ok, root, _type} -> canonical(root)
      :none -> nil
    end
  end

  defp project_root(path, roots) when is_list(roots) do
    file = canonical(path)

    roots
    |> Enum.map(&canonical/1)
    |> Enum.filter(&inside?(file, &1))
    |> Enum.max_by(&String.length/1, fn -> nil end)
  end

  @spec sweep_orphaned_temporary_files(
          String.t(),
          [String.t()],
          (integer() -> boolean())
        ) :: :ok
  defp sweep_orphaned_temporary_files(directory, files, pid_alive?) do
    Enum.each(files, fn filename ->
      maybe_remove_orphaned_temporary_file(directory, filename, pid_alive?)
    end)
  end

  @spec maybe_remove_orphaned_temporary_file(
          String.t(),
          String.t(),
          (integer() -> boolean())
        ) :: :ok
  defp maybe_remove_orphaned_temporary_file(directory, filename, pid_alive?) do
    case Swap.temporary_owner_pid(filename) do
      {:ok, os_pid} -> remove_temporary_file_if_orphaned(directory, filename, os_pid, pid_alive?)
      :error -> :ok
    end
  end

  @spec remove_temporary_file_if_orphaned(
          String.t(),
          String.t(),
          pos_integer(),
          (integer() -> boolean())
        ) :: :ok
  defp remove_temporary_file_if_orphaned(directory, filename, os_pid, pid_alive?) do
    if pid_alive?.(os_pid) do
      :ok
    else
      remove_orphaned_temporary_file(Path.join(directory, filename))
    end
  end

  @spec remove_orphaned_temporary_file(String.t()) :: :ok
  defp remove_orphaned_temporary_file(path) do
    case File.rm(path) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Minga.Log.warning(
          :editor,
          "Failed to remove orphaned swap temporary file #{path}: #{inspect(reason)}"
        )
    end
  end
end
