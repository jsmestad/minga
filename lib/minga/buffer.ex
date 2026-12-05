defmodule Minga.Buffer do
  @moduledoc """
  Domain facade for buffer operations.

  This is the only valid entry point for code outside the buffer domain.
  All buffer operations go through this module: reading content, moving
  cursors, editing text, persisting files, and managing decorations.

  Internally delegates to `Minga.Buffer.Process` (GenServer) and
  `Minga.Buffer.Document` (pure data structure). External callers
  should never reference those modules directly.
  """

  alias Minga.Buffer.ChangeLog
  alias Minga.Buffer.Conflict
  alias Minga.Buffer.Cursor
  alias Minga.Buffer.CursorContext
  alias Minga.Buffer.Document
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.SaveIntent
  alias Minga.Buffer.TextSnapshot

  @type t :: GenServer.server()
  @type server :: t()
  @type position :: {line :: non_neg_integer(), col :: non_neg_integer()}
  @type direction :: :left | :right | :up | :down
  @type document :: Document.t()
  @type motion_fun :: BufferProcess.motion_fun()
  @type text_edit :: BufferProcess.text_edit()
  @type boundary :: BufferProcess.boundary()
  @type save_intent :: SaveIntent.t()
  @type listing_info :: BufferProcess.listing_info()
  @type local_file_visit :: BufferProcess.local_file_visit()

  # ── Lifecycle ──────────────────────────────────────────────────────

  @doc "Supervisor child spec for starting a buffer process."
  @spec child_spec([BufferProcess.start_opt()]) :: Supervisor.child_spec()
  defdelegate child_spec(opts), to: BufferProcess

  @doc "Start a new buffer process."
  @spec start_link([BufferProcess.start_opt()]) :: GenServer.on_start()
  defdelegate start_link(opts \\ []), to: BufferProcess

  @doc "Open a file into the buffer, replacing current content."
  @spec open(t(), String.t()) :: :ok | {:error, term()}
  defdelegate open(server, file_path), to: BufferProcess

  @doc "Looks up a local buffer by its expanded file path, or returns `:not_found`."
  @spec pid_for_path(String.t()) :: {:ok, pid()} | :not_found
  defdelegate pid_for_path(path), to: BufferProcess

  @doc """
  Looks up an open local buffer visiting the same file as `path`, following symlinks.

  `pid_for_path/1` matches the name a buffer was opened with. This function matches the file: a buffer opened through a symlink is found by the real path, and the reverse. Use it when a caller must select the one buffer that owns a file's content, such as agent staging. Returns `:not_found` if no buffer visits that file.
  """
  @spec pid_for_file(String.t()) :: {:ok, pid()} | :not_found
  defdelegate pid_for_file(path), to: BufferProcess

  @doc "Returns the local file buffers registered for a canonical local file identity."
  @spec local_file_pids(String.t()) :: [pid()]
  defdelegate local_file_pids(path), to: BufferProcess

  @doc """
  Looks up the sole local buffer that can supply a baseline for editing the file at `path`.

  Distinct open buffers for the same backing file are ambiguous, even if they currently agree.
  An edit must not choose by spelling or PID and bypass the other buffer's unsaved text.
  """
  @spec editable_file_owner(String.t()) ::
          {:ok, pid()} | :not_found | {:error, :ambiguous_file_owner}
  def editable_file_owner(path) do
    case local_file_pids(BufferProcess.file_identity(path)) do
      [pid] -> {:ok, pid}
      [] -> :not_found
      [_ | _] -> {:error, :ambiguous_file_owner}
    end
  end

  @doc "Checks the exact local backing file and captures its registry entry without changing it."
  @spec validate_local_file_navigation(t(), String.t()) ::
          {:ok, String.t(), local_file_visit()} | {:error, :file_changed | :buffer_unavailable}
  defdelegate validate_local_file_navigation(server, identity), to: BufferProcess

  @doc "Checks the captured local visit without calling the buffer or the filesystem."
  @spec local_file_visit_current?(pid(), local_file_visit()) :: boolean()
  defdelegate local_file_visit_current?(buffer, visit), to: BufferProcess

  @doc "Restores the accepted pane cursor without waiting on the buffer."
  @spec restore_local_file_navigation_cursor(pid(), String.t(), position()) :: :ok
  defdelegate restore_local_file_navigation_cursor(buffer, backing_path, cursor),
    to: BufferProcess

  @doc "Returns the identity of the file at `path`, the same for every spelling of it. Reads the file system."
  @spec file_identity(String.t()) :: String.t()
  defdelegate file_identity(path), to: BufferProcess

  @doc "Returns the file identities `buffer` is registered under, without calling it. Compare with `file_identity/1`."
  @spec file_identities(pid()) :: [String.t()]
  defdelegate file_identities(buffer), to: BufferProcess

  @doc """
  Returns the pid for a buffer at `path`, starting one if it doesn't exist.

  If a buffer is already registered for `path`, returns its pid immediately.
  Otherwise, starts a new buffer under `Minga.Buffer.Supervisor` and
  broadcasts a `:buffer_opened` event so the Editor and other subscribers
  can pick it up.

  Used by agent tools to guarantee every edited file has a buffer with
  undo integration, without depending on the Editor (Layer 2).

  ## Options

  - `:swap_dir`: where the buffer writes its swap file. Without it the buffer uses `Minga.Session.buffer_swap_dir/0`, like every local buffer, so every buffer of an interactive editor keeps unsaved text across a crash, whoever opened it.
  - `:allow_missing`: start a buffer for a path that has no file yet. Recovery uses it for unsaved text whose file is gone.
  - `:options_server`, `:history_attribution`: passed to the buffer and its `:buffer_opened` event.
  """
  @spec ensure_for_path(String.t()) :: {:ok, pid()} | {:error, term()}
  @spec ensure_for_path(String.t(), Minga.Events.registry()) :: {:ok, pid()} | {:error, term()}
  @spec ensure_for_path(String.t(), Minga.Events.registry(), keyword()) ::
          {:ok, pid()} | {:error, term()}
  def ensure_for_path(path, events_registry \\ Minga.Events.default_registry(), opts \\ []) do
    case acquire_file(path, events_registry, opts) do
      {:ok, pid, _origin} -> {:ok, pid}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Acquires a file buffer and tells the caller whether it started that exact process.

  ## Options

  Without `:lease` the file is opened for you: a buffer found for it, through any symlink, is yours from then on, as `opened_by_you/1` makes it.

  Those of `ensure_for_path/3`, and for a Minga edit (ADR-0012, decisions 3 and 8):

  - `:lease`: the process whose life the lease lasts, normally the task's turn. The buffer monitors it, whether this call started the buffer or found it. A found buffer must be the sole buffer visiting the backing file, including through any symlink. A buffer this call starts is Minga's: it has no window, its `:buffer_opened` event names Minga as `author` so listeners for your opens skip it, and it closes when its last lease ends unless the editor showed it. A buffer you have open is never closed by a lease.
  - `:author`: who opens the file for Minga, for the `:buffer_opened` event. Defaults to `:minga`.
  """
  @spec acquire_file(String.t(), Minga.Events.registry(), keyword()) ::
          {:ok, pid(), :existing | :started} | {:error, term()}
  def acquire_file(path, events_registry, opts)
      when is_binary(path) do
    abs_path = Path.expand(path)

    case Keyword.get(opts, :lease) do
      nil -> acquire_unleased(abs_path, events_registry, opts)
      holder when is_pid(holder) -> acquire_leased(abs_path, events_registry, opts, holder)
    end
  end

  # A buffer found by the lookup can stop before it becomes yours, when its own last lease ended in between, so the
  # lookup runs again, like a leased acquisition's.
  @spec acquire_unleased(String.t(), Minga.Events.registry(), keyword()) ::
          {:ok, pid(), :existing | :started} | {:error, term()}
  defp acquire_unleased(abs_path, events_registry, opts) do
    with {:ok, pid} <- file_buffer(abs_path),
         :ok <- opened_by_you(pid) do
      {:ok, pid, :existing}
    else
      :not_found -> acquire_new_file(abs_path, events_registry, opts)
      :stopped -> acquire_unleased(abs_path, events_registry, opts)
      {:error, _reason} = error -> error
    end
  end

  # A buffer found by the lookup can stop before it takes the lease, when its own last lease ended in between.
  # It unregisters its path before it stops, so the next lookup starts a new buffer instead of finding it again.
  @spec acquire_leased(String.t(), Minga.Events.registry(), keyword(), pid()) ::
          {:ok, pid(), :existing | :started} | {:error, term()}
  defp acquire_leased(abs_path, events_registry, opts, holder) do
    with {:ok, pid} <- editable_file_owner(abs_path),
         :ok <- lease_found(pid, holder) do
      {:ok, pid, :existing}
    else
      :not_found -> acquire_new_file(abs_path, events_registry, opts)
      :stopped -> acquire_leased(abs_path, events_registry, opts, holder)
      {:error, _reason} = error -> error
    end
  end

  # Editor opens prefer the spelling being opened, then fall back to a buffer visiting the same file.
  @spec file_buffer(String.t()) :: {:ok, pid()} | :not_found
  defp file_buffer(abs_path) do
    case pid_for_path(abs_path) do
      {:ok, pid} -> {:ok, pid}
      :not_found -> pid_for_file(abs_path)
    end
  end

  @spec lease_found(pid(), pid()) :: :ok | :stopped | {:error, term()}
  defp lease_found(pid, holder) do
    BufferProcess.lease(pid, holder)
  catch
    :exit, reason -> stopped_or_error(reason)
  end

  @doc "Takes a lease on a buffer for a Minga edit, held by `holder` until that process ends. See `acquire_file/3`."
  @spec lease(t(), pid()) :: :ok
  defdelegate lease(server, holder), to: BufferProcess

  @doc """
  Tells a buffer you have it open, so no lease closes it and listeners that skipped its Minga-only open attach.

  Returns `:stopped` when the buffer stopped first, because its last lease ended before it heard from you; open the file again to get a buffer that stays. Any other failure, such as a timeout from a busy buffer, is an error, not a stop.
  """
  @spec opened_by_you(t()) :: :ok | :stopped | {:error, term()}
  def opened_by_you(server) do
    BufferProcess.opened_by_you(server)
  catch
    :exit, reason -> stopped_or_error(reason)
  end

  # Only a buffer that is gone, or that stopped while the call waited, has stopped; asking it again would find a new
  # one. A timeout or a crash is an error, so a caller never loops on a buffer that is busy or broken.
  @spec stopped_or_error(term()) :: :stopped | {:error, term()}
  defp stopped_or_error(reason), do: if(stopped?(reason), do: :stopped, else: {:error, reason})

  @spec stopped?(term()) :: boolean()
  defp stopped?({reason, {GenServer, :call, _call}}), do: stopped?(reason)
  defp stopped?(:noproc), do: true
  defp stopped?(:normal), do: true
  defp stopped?(:shutdown), do: true
  defp stopped?({:shutdown, _reason}), do: true
  defp stopped?(_reason), do: false

  @doc "True while a buffer is open only for Minga's edits: a Minga edit started it and the editor never showed it."
  @spec minga_only?(t()) :: boolean()
  defdelegate minga_only?(server), to: BufferProcess

  @doc """
  Stages a buffer for an existing local file without announcing a new open.

  The caller publishes a new buffer only if it accepts or retains it; an
  already-open buffer is unchanged.

  Pass `reuse_backing_file: true` to prefer the exact path but reuse a buffer
  visiting the same file through another spelling if the exact path is not open.
  """
  @spec stage_existing_file(String.t(), Minga.Events.registry(), keyword()) ::
          {:ok, pid(), :existing | :started} | {:error, term()}
  def stage_existing_file(path, events_registry, opts) when is_binary(path) do
    options_server = Keyword.fetch!(opts, :options_server)

    policy =
      if Keyword.get(opts, :reuse_backing_file, false), do: :backing_file, else: :exact_path

    buffer_opts = [allow_missing: false, open_policy: policy] ++ Keyword.take(opts, [:swap_dir])

    existing =
      if policy == :backing_file,
        do: file_buffer(path),
        else: pid_for_path(path)

    case existing do
      {:ok, pid} ->
        {:ok, pid, :existing}

      :not_found ->
        start_buffer_for_path(path, events_registry, options_server, buffer_opts)
    end
  end

  @doc "Announces a newly opened file buffer to its lifecycle subscribers. `author` says whom it was opened for."
  @spec publish_file_opened(
          pid(),
          String.t(),
          Minga.Events.BufferEvent.history_attribution(),
          Minga.Events.registry(),
          Minga.Events.BufferEvent.author()
        ) :: :ok
  def publish_file_opened(pid, path, history_attribution, events_registry, author \\ :you) do
    Minga.Events.broadcast(
      :buffer_opened,
      %Minga.Events.BufferEvent{
        buffer: pid,
        path: path,
        history_attribution: history_attribution,
        author: author
      },
      events_registry
    )
  end

  @spec acquire_new_file(String.t(), Minga.Events.registry(), keyword()) ::
          {:ok, pid(), :started | :existing} | {:error, term()}
  defp acquire_new_file(path, events_registry, opts) do
    if File.exists?(path) or Keyword.get(opts, :allow_missing, false) do
      options_server = Keyword.get(opts, :options_server, Minga.Config.Options.default_server())
      history_attribution = Keyword.get(opts, :history_attribution, :active_workspace)
      {buffer_opts, author} = minga_open(opts)

      case start_buffer_for_path(
             path,
             events_registry,
             options_server,
             [open_policy: :backing_file] ++ buffer_opts
           ) do
        {:ok, pid, :started} = started ->
          publish_file_opened(pid, path, history_attribution, events_registry, author)
          started

        {:ok, _pid, :existing} ->
          acquire_file(path, events_registry, opts)

        {:error, _reason} = error ->
          error
      end
    else
      {:error, :enoent}
    end
  end

  # A buffer started for a Minga edit holds the lease from its first message, so nothing can close it before the
  # caller's edit, and its open names Minga, so the listeners for your opens skip it.
  @spec minga_open(keyword()) :: {keyword(), Minga.Events.BufferEvent.author()}
  defp minga_open(opts) do
    buffer_opts = Keyword.take(opts, [:swap_dir])

    case Keyword.get(opts, :lease) do
      nil -> {buffer_opts, :you}
      holder -> {[minga_lease: holder] ++ buffer_opts, Keyword.get(opts, :author, :minga)}
    end
  end

  @spec start_buffer_for_path(
          String.t(),
          Minga.Events.registry(),
          Minga.Config.Options.server(),
          keyword()
        ) :: {:ok, pid(), :started | :existing} | {:error, term()}
  defp start_buffer_for_path(
         abs_path,
         events_registry,
         options_server,
         buffer_opts
       ) do
    case DynamicSupervisor.start_child(
           Minga.Buffer.Supervisor,
           {__MODULE__,
            [
              file_path: abs_path,
              events_registry: events_registry,
              options_server: options_server
            ] ++ buffer_opts}
         ) do
      {:ok, pid} ->
        {:ok, pid, :started}

      {:error, {:already_open, pid}} ->
        {:ok, pid, :existing}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ── Content ────────────────────────────────────────────────────────

  @doc "Full text content of the buffer."
  @spec content(t()) :: String.t()
  defdelegate content(server), to: BufferProcess

  @doc "Content and mutation version captured atomically in one call."
  @spec content_with_version(t()) :: {String.t(), non_neg_integer()}
  defdelegate content_with_version(server), to: BufferProcess

  @doc "The whole text with its content version and change sequence, captured atomically in one call."
  @spec text_snapshot(t()) :: Minga.Buffer.TextSnapshot.t()
  defdelegate text_snapshot(server), to: BufferProcess

  @doc "Finds the version of the exact observed bytes, using the original version when available."
  @spec version_for_content(t(), binary(), non_neg_integer() | nil) ::
          {:ok, non_neg_integer()} | {:error, :stale}
  defdelegate version_for_content(server, fingerprint, observed_version), to: BufferProcess

  @doc false
  @spec file_observation(t()) :: {String.t() | nil, String.t(), position(), non_neg_integer()}
  defdelegate file_observation(server), to: BufferProcess

  @doc "Returns the complete text and file path from one buffer state only if the text fits."
  @spec bounded_content_with_path(t(), non_neg_integer()) ::
          {:ok, String.t(), String.t() | nil} | {:error, :too_large}
  defdelegate bounded_content_with_path(server, max_bytes), to: BufferProcess

  @doc "A byte-bounded content prefix and mutation version captured atomically."
  @spec content_prefix_with_version(t(), non_neg_integer()) ::
          {binary(), non_neg_integer(), boolean()}
  defdelegate content_prefix_with_version(server, max_bytes), to: BufferProcess

  @doc "Returns the buffer-owned merge conflict entries."
  @spec conflicts(t()) :: [Minga.Git.MergeConflict.Entry.t()]
  defdelegate conflicts(server), to: BufferProcess

  @doc "Returns the buffer-owned merge conflict count."
  @spec conflict_count(t()) :: non_neg_integer()
  defdelegate conflict_count(server), to: BufferProcess

  @doc "Returns content, cursor, and merge conflict entries from one buffer state."
  @spec conflict_snapshot(t()) ::
          {String.t(), Minga.Buffer.Document.position(), [Minga.Git.MergeConflict.Entry.t()]}
  defdelegate conflict_snapshot(server), to: BufferProcess

  @doc false
  @spec conflict_render_snapshot(t()) :: {non_neg_integer(), [Minga.Git.MergeConflict.Entry.t()]}
  defdelegate conflict_render_snapshot(server), to: BufferProcess

  @doc "Returns the cursor, inclusive conflict regions, and their shared buffer version."
  @spec conflict_view(t()) :: Conflict.view()
  defdelegate conflict_view(server), to: BufferProcess

  @doc """
  Resolves one conflict at the observed version, moving the cursor to the selected
  line (or the region start), clamped to the resulting document.

  Does not save. To persist this exact resolution, pass the returned version to
  `save_if_version/2`. A rejected resolution leaves the buffer unchanged.
  """
  @spec resolve_conflict(t(), non_neg_integer(), Conflict.target(), Conflict.choice()) ::
          {:ok, Conflict.resolution()} | {:error, Conflict.rejection()}
  defdelegate resolve_conflict(server, expected_version, target, choice), to: BufferProcess

  @doc "Bounded metadata, cursor, and viewport lines captured in one buffer call."
  @spec inspection_snapshot(t(), non_neg_integer(), pos_integer()) ::
          Minga.Buffer.InspectionSnapshot.t()
  defdelegate inspection_snapshot(server, viewport_start, viewport_count), to: BufferProcess

  @doc "Captures bounded inspection data using the live cursor or an explicit window cursor."
  @spec inspection_snapshot(t(), non_neg_integer(), pos_integer(), :live | position()) ::
          Minga.Buffer.InspectionSnapshot.t()
  defdelegate inspection_snapshot(server, viewport_start, viewport_count, cursor_source),
    to: BufferProcess

  @doc "Returns the buffer content revision and cursor as one inspection freshness marker."
  @spec inspection_marker(t()) :: {non_neg_integer(), position()}
  defdelegate inspection_marker(server), to: BufferProcess

  @doc "Content and cursor position in a single call (avoids two round-trips)."
  @spec content_and_cursor(t()) :: {String.t(), position()}
  defdelegate content_and_cursor(server), to: BufferProcess

  @doc "A range of lines starting at `start` (0-indexed), returning `count` lines."
  @spec lines(t(), non_neg_integer(), non_neg_integer()) :: [String.t()]
  defdelegate lines(server, start, count), to: BufferProcess

  @doc "Returns existing requested lines from one buffer revision. Invalid indices raise `ArgumentError`."
  @spec lines_at(t(), [non_neg_integer()]) :: %{non_neg_integer() => String.t()}
  defdelegate lines_at(server, line_numbers), to: BufferProcess

  @doc "Content of lines from `start_line` to `end_line` (inclusive, 0-indexed)."
  @spec content_on_lines(t(), non_neg_integer(), non_neg_integer()) :: String.t()
  defdelegate content_on_lines(server, start_line, end_line), to: BufferProcess

  @doc "Logical rows for a linewise register, each followed by LF."
  @spec linewise_register_text(t(), non_neg_integer(), non_neg_integer()) :: String.t()
  defdelegate linewise_register_text(server, start_line, end_line), to: BufferProcess

  @doc "A byte-bounded line range and mutation version captured atomically."
  @spec content_on_lines_with_version(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {String.t(), non_neg_integer(), pos_integer(), non_neg_integer(), boolean()}
  defdelegate content_on_lines_with_version(server, start_line, line_count, max_bytes),
    to: BufferProcess

  @doc "Text between two positions (end inclusive, includes the character at end_pos)."
  @spec text_between_inclusive(t(), position(), position()) :: String.t()
  defdelegate text_between_inclusive(server, start_pos, end_pos), to: BufferProcess

  @doc "Grapheme count between two positions (end inclusive, includes the character at end_pos)."
  @spec content_range_length(t(), position(), position()) :: non_neg_integer()
  defdelegate content_range_length(server, start_pos, end_pos), to: BufferProcess

  @doc "Number of lines in the buffer."
  @spec line_count(t()) :: pos_integer()
  defdelegate line_count(server), to: BufferProcess

  @doc "Last editable row and the content version observed with it."
  @spec text_row_extent(t()) :: {non_neg_integer(), non_neg_integer()}
  defdelegate text_row_extent(server), to: BufferProcess

  @doc "Returns the separator to use when inserting a line at the given line."
  @spec line_separator_for_insert(t(), non_neg_integer()) :: String.t()
  defdelegate line_separator_for_insert(server, line), to: BufferProcess

  @doc "Content size in bytes (used to gate full-document row residence)."
  @spec content_byte_size(t()) :: non_neg_integer()
  defdelegate content_byte_size(server), to: BufferProcess

  @doc "Byte offset of the start of a line (for tree-sitter integration)."
  @spec byte_offset_for_line(t(), non_neg_integer()) :: non_neg_integer()
  defdelegate byte_offset_for_line(server, line), to: BufferProcess

  @doc "Innermost embedded language at the start of a line of the current text; see `Minga.Buffer.Process.language_at_line/2`."
  @spec language_at_line(t(), non_neg_integer()) :: String.t() | nil
  defdelegate language_at_line(server, line), to: BufferProcess

  # ── Cursor ─────────────────────────────────────────────────────────

  @doc "Current cursor position as `{line, col}`."
  @spec cursor(t()) :: position()
  defdelegate cursor(server), to: BufferProcess

  @doc "Sets a buffer-local named mark at the current cursor."
  @spec set_local_mark(t(), String.t()) :: :ok
  defdelegate set_local_mark(server, name), to: BufferProcess

  @doc "Jumps to a local mark, returning the previous and actual cursor positions, or :unset."
  @spec jump_to_local_mark(t(), String.t(), :line | :exact) ::
          {:ok, position(), position()} | :unset
  defdelegate jump_to_local_mark(server, name, kind), to: BufferProcess

  @doc "Begins a temporary traversal of original lines at the given change sequence."
  @spec start_line_traversal(t(), ChangeLog.sequence(), [non_neg_integer()]) ::
          {:ok, reference()} | :stale
  defdelegate start_line_traversal(server, sequence, lines), to: BufferProcess

  @doc "Moves to and consumes the next surviving original line, or reports completion."
  @spec visit_next_line(t(), reference()) :: :ok | :done
  defdelegate visit_next_line(server, traversal), to: BufferProcess

  @doc "Releases a temporary line traversal."
  @spec end_line_traversal(t(), reference()) :: :ok
  defdelegate end_line_traversal(server, traversal), to: BufferProcess

  @doc "Returns the cursor together with its buffer change sequence."
  @spec cursor_checkpoint(t()) :: Cursor.checkpoint()
  defdelegate cursor_checkpoint(server), to: BufferProcess

  @doc "Coherent cursor-local text and buffer metadata."
  @spec cursor_context(t()) :: CursorContext.t()
  defdelegate cursor_context(server), to: BufferProcess

  @doc "Move the cursor to an exact position."
  @spec move_to(t(), position()) :: :ok
  defdelegate move_to(server, pos), to: BufferProcess

  @doc "Restores a saved cursor in the current text, following line edits above it."
  @spec restore_cursor(t(), Cursor.checkpoint()) :: :ok
  defdelegate restore_cursor(server, checkpoint), to: BufferProcess

  @doc "Moves to an exact byte position only while the expected content revision is current."
  @spec move_to_if_version(t(), non_neg_integer(), position()) ::
          {:ok, position()} | {:error, :stale | :position_out_of_range}
  defdelegate move_to_if_version(server, version, position), to: BufferProcess

  @doc "Validates an exact byte position without moving the cursor."
  @spec resolve_position_if_version(t(), non_neg_integer(), position()) ::
          {:ok, position()} | {:error, :stale | :position_out_of_range}
  defdelegate resolve_position_if_version(server, version, position), to: BufferProcess

  @doc "Moves to an exact one-based line and zero-based UTF-16 column only at the expected buffer revision."
  @spec move_to_utf16_if_version(t(), non_neg_integer(), pos_integer(), non_neg_integer()) ::
          {:ok, position()}
          | {:error, :stale | :line_out_of_range | :column_out_of_range | :column_not_boundary}
  defdelegate move_to_utf16_if_version(server, version, line, column), to: BufferProcess

  @doc "Resolves an exact UTF-16 caret position without moving the cursor."
  @spec resolve_utf16_position_if_version(
          t(),
          non_neg_integer(),
          pos_integer(),
          non_neg_integer()
        ) ::
          {:ok, position()}
          | {:error, :stale | :line_out_of_range | :column_out_of_range | :column_not_boundary}
  defdelegate resolve_utf16_position_if_version(server, version, line, column),
    to: BufferProcess

  @doc "Apply a cursor motion inside the buffer process."
  @spec apply_motion(t(), motion_fun()) :: :ok
  defdelegate apply_motion(server, motion_fn), to: BufferProcess

  @doc "Move the cursor one step in a direction."
  @spec move(t(), direction()) :: :ok
  defdelegate move(server, direction), to: BufferProcess

  @doc "Move cursor if possible, returning the result position and whether a boundary was hit."
  @spec move_if_possible(t(), :left | :right) ::
          {:ok, position()} | {:at_boundary, position()}
  defdelegate move_if_possible(server, direction), to: BufferProcess

  # ── Editing ────────────────────────────────────────────────────────

  @doc "Insert a single character at the cursor."
  @spec insert_char(t(), String.t(), Minga.Buffer.EditSource.t()) :: :ok
  defdelegate insert_char(server, char, source \\ Minga.Buffer.EditSource.user()),
    to: BufferProcess

  @doc "Insert a multi-character string at the cursor."
  @spec insert_text(t(), String.t(), Minga.Buffer.EditSource.t()) ::
          :ok | {:error, :read_only}
  defdelegate insert_text(server, text, source \\ Minga.Buffer.EditSource.user()),
    to: BufferProcess

  @doc "Atomically overwrites the character at the caret, returning committed markers and restoration receipt."
  @spec overwrite_at_cursor(t(), String.t()) ::
          {:ok, BufferProcess.overwrite_marker(), BufferProcess.overwrite_marker(),
           Minga.Buffer.Operation.overwrite_receipt()}
          | {:error, :read_only}
  defdelegate overwrite_at_cursor(server, text), to: BufferProcess

  @doc "Restores one overwrite only at its committed revision and cursor."
  @spec restore_overwrite(
          t(),
          BufferProcess.overwrite_marker(),
          Minga.Buffer.Operation.overwrite_receipt()
        ) ::
          {:ok, BufferProcess.overwrite_marker()}
          | {:error, :stale | :read_only | :invalid_range}
  defdelegate restore_overwrite(server, marker, receipt), to: BufferProcess

  @doc "Inserts newline-terminated text as complete lines above the cursor, which lands on the first new line."
  @spec insert_lines_above(t(), String.t()) :: :ok | {:error, :read_only}
  defdelegate insert_lines_above(server, lines), to: BufferProcess

  @doc "Inserts newline-prefixed text as complete lines below the cursor, which lands on the first new line."
  @spec insert_lines_below(t(), String.t()) :: :ok | {:error, :read_only}
  defdelegate insert_lines_below(server, lines), to: BufferProcess

  @doc "Inserts the lines of a file below the captured caret, as one undo step."
  @spec insert_file_lines_if_current(t(), Cursor.checkpoint(), String.t()) ::
          :ok | {:error, :stale | :read_only | :invalid_range}
  defdelegate insert_file_lines_if_current(server, checkpoint, text), to: BufferProcess

  @doc """
  Replace a characterwise inclusive range with new text (the general-purpose edit operation).

  Returns `{:error, :invalid_utf8}` when the result would not be valid UTF-8 and `{:error, :malformed_edit}` for a malformed position or replacement; the buffer is unchanged on every error.
  """
  @spec apply_edit(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          String.t(),
          Minga.Buffer.EditSource.t()
        ) :: :ok | {:error, :read_only | Minga.Buffer.Operation.edit_error()}
  defdelegate apply_edit(
                server,
                start_line,
                start_col,
                end_line,
                end_col,
                new_text,
                source \\ Minga.Buffer.EditSource.user()
              ),
              to: BufferProcess

  @doc "Replace complete lines, adding a separator only when the replacement needs one before an unselected following line."
  @spec replace_lines(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          String.t(),
          Minga.Buffer.EditSource.t()
        ) :: :ok | {:error, :read_only}
  defdelegate replace_lines(
                server,
                start_line,
                end_line,
                new_text,
                source \\ Minga.Buffer.EditSource.user()
              ),
              to: BufferProcess

  @doc "Apply a batch of edits atomically (for LSP workspace edits)."
  @spec apply_edits(t(), [text_edit()], Minga.Buffer.EditSource.t()) ::
          :ok | {:error, :read_only | Minga.Buffer.Operation.batch_error()}
  defdelegate apply_edits(server, edits, source \\ Minga.Buffer.EditSource.lsp(:unknown)),
    to: BufferProcess

  @doc "Shift every line in an inclusive range by one indentation level as one undo step."
  @spec shift_lines(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          Minga.Buffer.Operation.line_shift(),
          Minga.Buffer.EditSource.t()
        ) :: :ok | {:error, :read_only}
  defdelegate shift_lines(
                server,
                start_line,
                end_line,
                shift,
                source \\ Minga.Buffer.EditSource.user()
              ),
              to: BufferProcess

  @doc "Delete the character before the cursor."
  @spec delete_before(t()) :: :ok
  defdelegate delete_before(server), to: BufferProcess

  @doc "Delete the character at the cursor."
  @spec delete_at(t()) :: :ok
  defdelegate delete_at(server), to: BufferProcess

  @doc "Delete text between two positions."
  @spec delete_range(t(), position(), position()) :: :ok
  defdelegate delete_range(server, from_pos, to_pos), to: BufferProcess

  @doc "Resolves and applies a character-search operator atomically, returning the affected text."
  @spec apply_char_operator(
          t(),
          Minga.Editing.Motion.Char.direction(),
          String.t(),
          pos_integer(),
          Minga.Editing.Motion.Char.search_kind(),
          :delete | :change | :yank
        ) :: BufferProcess.char_operator_result()
  defdelegate apply_char_operator(server, direction, char, count, kind, action), to: BufferProcess

  @doc "Resolves and applies an exclusive line-origin operator atomically."
  @spec apply_line_origin_operator(
          t(),
          Minga.Editing.Motion.Line.origin_motion(),
          :delete | :change | :yank
        ) ::
          BufferProcess.char_operator_result()
  defdelegate apply_line_origin_operator(server, motion, action), to: BufferProcess

  @doc "Resolves and applies an around-word operator atomically."
  @spec apply_around_word_operator(
          t(),
          pos_integer(),
          :delete | :change | :yank,
          Minga.Core.WidthOracle.t()
        ) ::
          BufferProcess.around_word_operator_result()
  defdelegate apply_around_word_operator(server, count, action, oracle), to: BufferProcess

  @doc "Resolves and applies a linewise file-jump operator atomically."
  @spec apply_file_jump_operator(
          t(),
          Minga.Buffer.Operation.file_jump_motion(),
          :delete | :change | :yank,
          Minga.Core.WidthOracle.t()
        ) :: BufferProcess.file_jump_operator_result()
  defdelegate apply_file_jump_operator(server, motion, action, oracle), to: BufferProcess

  @doc "Captures a character-search line target for a checked line edit."
  @spec capture_char_line_target(
          t(),
          Minga.Editing.Motion.Char.direction(),
          String.t(),
          pos_integer(),
          Minga.Editing.Motion.Char.search_kind()
        ) ::
          {:ok, BufferProcess.char_line_target(), position(), String.t()}
          | :no_motion
          | {:error, :read_only}
  defdelegate capture_char_line_target(server, direction, char, count, kind), to: BufferProcess

  @doc "Commits a checked line edit and its cursor placement atomically."
  @spec commit_char_line_edit(
          t(),
          BufferProcess.char_line_target(),
          BufferProcess.char_line_edit()
        ) ::
          :ok | {:error, :stale | :read_only | :invalid_range}
  defdelegate commit_char_line_edit(server, target, edit), to: BufferProcess

  @doc "Delete lines from `start_line` to `end_line` (inclusive)."
  @spec delete_lines(t(), non_neg_integer(), non_neg_integer()) :: :ok
  defdelegate delete_lines(server, start_line, end_line), to: BufferProcess

  @doc "Clear the contents of a single line."
  @spec clear_line(t(), non_neg_integer()) :: {:ok, String.t()}
  defdelegate clear_line(server, line), to: BufferProcess

  @doc "Clears selected lines for replacement, preserving their final terminator and returning linewise register text."
  @spec change_lines(t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, String.t()} | {:error, :read_only}
  defdelegate change_lines(server, first_line, last_line), to: BufferProcess

  @doc "Replace the entire buffer content."
  @spec replace_content(t(), String.t(), Minga.Buffer.State.edit_source()) ::
          :ok | {:error, term()}
  defdelegate replace_content(server, new_content, source \\ :user), to: BufferProcess

  @doc """
  Gives the buffer unsaved text from the exact publication read by swap recovery.

  See `Minga.Buffer.Process.adopt_recovered_text/3`.
  """
  @spec adopt_recovered_text(
          t(),
          String.t(),
          Minga.Session.Swap.identity(),
          :explicit | :automatic
        ) ::
          :ok | {:error, :read_only | :modified | :binary_file | :stale_swap}
  defdelegate adopt_recovered_text(server, content, source, mode \\ :explicit), to: BufferProcess

  @doc "Preserves the saved review and releases the swap before a deliberate buffer close."
  @spec prepare_close(t()) :: :ok | {:error, term()}
  defdelegate prepare_close(server), to: BufferProcess

  @doc "Closes a clean, nonpersistent buffer without racing a queued edit."
  @spec close_if_clean(t()) :: {:ok, String.t() | :scratch} | :already_closed | {:error, term()}
  @spec close_if_clean(t(), GenServer.server()) ::
          {:ok, String.t() | :scratch} | :already_closed | {:error, term()}
  defdelegate close_if_clean(server, wait_tracker \\ Minga.Frontend.WaitRequests),
    to: BufferProcess

  @doc """
  Asks every file buffer that writes into `swap_dir` to discard unsaved text, retain any saved review, and stop further swap writes because the editor is quitting.

  The release only calls buffers registered for that directory. A busy buffer from another directory cannot delay this quit.

  Each buffer gets `timeout` (2 seconds by default) to answer. A release that expires while still in the buffer's queue leaves its swap available for recovery.

  A failed release returns the file path and reason. A publication failure leaves the previous generation recoverable. A swap left by a buffer that crashed earlier is not touched: the user has not decided about that text.
  """
  @spec release_swaps(String.t(), timeout()) :: :ok | {:error, [{String.t(), term()}]}
  def release_swaps(swap_dir, timeout \\ 2_000) when is_binary(swap_dir) do
    files =
      Registry.select(Minga.Buffer.SwapRegistry, [
        {{:_, :"$1", {swap_dir, :"$2"}}, [], [{{:"$2", :"$1"}}]}
      ])

    failed =
      files
      |> Enum.flat_map(fn {path, buffer} ->
        case release_swap(buffer, swap_dir, timeout) do
          :ok -> []
          {:error, reason} -> [{path, reason}]
        end
      end)

    if failed == [], do: :ok, else: {:error, failed}
  end

  @spec release_swap(pid(), String.t(), timeout()) :: :ok | {:error, term()}
  defp release_swap(buffer, swap_dir, timeout) do
    BufferProcess.release_swap(buffer, swap_dir, timeout)
  catch
    # A buffer can exit while the editor quits.
    :exit, {:noproc, _call} -> :ok
    :exit, {:normal, _call} -> :ok
    :exit, {:timeout, _call} -> {:error, :timeout}
    :exit, reason -> {:error, reason}
  end

  @doc "Atomically replaces content at `expected_version`, preserving the nearest valid cursor position."
  @spec replace_content_if_version(
          t(),
          non_neg_integer(),
          String.t(),
          Minga.Buffer.State.edit_source()
        ) :: {:ok, non_neg_integer()} | {:error, :read_only | :stale}
  defdelegate replace_content_if_version(server, expected_version, new_content, source \\ :user),
    to: BufferProcess

  @doc "Atomically replaces content only while this exact file and snapshot revision are current."
  @spec replace_content_if_snapshot(
          t(),
          TextSnapshot.identity(),
          String.t(),
          Minga.Buffer.State.edit_source()
        ) :: {:ok, non_neg_integer()} | {:error, :read_only | :stale}
  defdelegate replace_content_if_snapshot(server, identity, new_content, source),
    to: BufferProcess

  @doc "Atomically replaces a half-open byte range as its own undo entry when `expected_version` is current."
  @spec replace_byte_range_if_version(
          t(),
          non_neg_integer(),
          position(),
          non_neg_integer(),
          String.t(),
          Minga.Buffer.EditSource.t()
        ) :: {:ok, non_neg_integer()} | {:error, :invalid_range | :read_only | :stale}
  defdelegate replace_byte_range_if_version(
                server,
                expected_version,
                position,
                byte_length,
                replacement,
                source \\ Minga.Buffer.EditSource.user()
              ),
              to: BufferProcess

  @doc "Replace generated/internal content, bypassing user read-only restrictions."
  @spec replace_generated_content(t(), String.t()) :: :ok
  defdelegate replace_generated_content(server, new_content), to: BufferProcess

  @doc "Accept content as the saved base revision and clear dirty state."
  @spec accept_saved_content(t(), String.t()) :: :ok
  defdelegate accept_saved_content(server, new_content), to: BufferProcess

  @doc "Reloads only the offered file bytes and only over the buffer revision that raised the conflict."
  @spec reload_if_offered(t(), TextSnapshot.identity(), binary()) :: :ok | {:error, term()}
  defdelegate reload_if_offered(server, identity, offered), to: BufferProcess

  @doc "Marks the buffer saved when its content already equals the file on disk."
  @spec mark_saved_if_disk_matches(t()) :: :ok | {:error, term()}
  defdelegate mark_saved_if_disk_matches(server), to: BufferProcess

  @doc "Marks an unchanged fileless scratch buffer clean after its owner saves the text."
  @spec confirm_scratch_save(t(), non_neg_integer()) :: :ok | :stale
  defdelegate confirm_scratch_save(server, version), to: BufferProcess

  @doc "Acknowledge the current disk metadata after keeping local edits during a file-change conflict."
  @spec acknowledge_disk_change(t()) :: :ok
  defdelegate acknowledge_disk_change(server), to: BufferProcess
  @doc "Reconciles one external disk hint against current buffer state."
  @spec reconcile_disk_change(t(), String.t(), :native | :bulk) ::
          :ignored | :unchanged | :reloaded | :conflict | {:error, term()}
  defdelegate reconcile_disk_change(server, path, source), to: BufferProcess

  @doc "Find and replace the first occurrence of `old_text` with `new_text`, attributed to `source`."
  @spec find_and_replace(
          t(),
          String.t(),
          String.t(),
          Minga.Buffer.State.edit_source(),
          boundary()
        ) ::
          {:ok, String.t()} | {:error, String.t()}
  defdelegate find_and_replace(server, old_text, new_text, source, boundary \\ nil),
    to: BufferProcess

  @doc """
  Validates the full source revision and commits an entire file mutation as one undo entry attributed to `source`.

  A file buffer with your unsaved edits holds the call until you save it; `on_wait` hears when it starts waiting. See `Minga.Buffer.Process.conditional_mutate/6`.
  """
  @spec conditional_mutate(
          t(),
          FileMutation.expectation(),
          FileMutation.operation(),
          FileMutation.identity(),
          Minga.Buffer.State.edit_source(),
          [BufferProcess.conditional_mutate_opt()]
        ) :: {:ok, FileMutation.Receipt.t()} | {:error, term()}
  defdelegate conditional_mutate(server, expected, operation, identity, source, opts \\ []),
    to: BufferProcess

  @doc "Drops the Minga edits of task `task_id` that wait for you to save this buffer, and returns their steps."
  @spec drop_minga_waits(t(), Minga.Buffer.Author.id()) :: [Minga.Buffer.Author.step()]
  defdelegate drop_minga_waits(server, task_id), to: BufferProcess

  @doc "Publishes a fork deletion only while its original parent content is current, retaining the open buffer."
  @spec publish_fork_deletion(
          t(),
          String.t(),
          (-> :ok | {:conflict, term()} | {:error, term()})
        ) :: :ok | {:conflict, term()} | {:error, term()}
  defdelegate publish_fork_deletion(server, ancestor, publication), to: BufferProcess

  @doc "Append text to the end of the buffer."
  @spec append(t(), String.t()) :: :ok
  defdelegate append(server, text), to: BufferProcess

  @doc """
  Appends text at the end of the buffer and trims the oldest lines
  to stay within `max_lines` and `max_bytes` bounds.

  Operates in a single GenServer call. Bypasses read-only.
  """
  @spec bounded_append(t(), String.t(), pos_integer(), pos_integer()) :: :ok
  defdelegate bounded_append(server, text, max_lines, max_bytes), to: BufferProcess

  # ── Undo/Redo ──────────────────────────────────────────────────────

  @doc "Undo your last edit group. Minga's edits are never undone this way; see `Minga.Buffer.Process.undo/1`."
  @spec undo(t()) ::
          :ok
          | Minga.Buffer.UndoHistory.blocked()
          | {:error, BufferProcess.history_error()}
  defdelegate undo(server), to: BufferProcess

  @doc "Redo your last undone edit group."
  @spec redo(t()) ::
          :ok
          | Minga.Buffer.UndoHistory.blocked()
          | {:error, BufferProcess.history_error()}
  defdelegate redo(server), to: BufferProcess

  @doc "Undo or redo your edit, with an exact review offer when a Minga change blocks it."
  @spec move_history(t(), :undo | :redo) ::
          :ok | BufferProcess.blocked_review() | {:error, BufferProcess.history_error()}
  defdelegate move_history(server, operation), to: BufferProcess

  @doc "Revert every remaining step of the Minga task that edited this buffer most recently, or of the newer task that blocks it, keeping your edits."
  @spec undo_agent_session(t()) ::
          {:ok, non_neg_integer()}
          | :empty
          | Minga.Buffer.UndoHistory.blocked()
          | {:error, BufferProcess.history_error()}
  defdelegate undo_agent_session(server), to: BufferProcess

  @doc "Reverts `task`'s remaining steps in this buffer and, in a clean file buffer, writes the file. See `Minga.Buffer.Process.undo_agent_session/2`."
  @spec undo_agent_session(t(), Minga.Buffer.UndoHistory.task()) ::
          {:ok, non_neg_integer()}
          | :empty
          | Minga.Buffer.UndoHistory.blocked()
          | {:error, term()}
  defdelegate undo_agent_session(server, task), to: BufferProcess

  @doc "The Minga tasks a prepared review target covers. See `Minga.Buffer.Process.review_target_tasks/1`."
  @spec review_target_tasks(BufferProcess.review_target()) :: [Minga.Buffer.Author.id()]
  defdelegate review_target_tasks(target), to: BufferProcess

  @doc "Prepare an exact review decision for the selected whole pending units in this buffer."
  @spec prepare_review(t(), BufferProcess.review_selection()) ::
          {:ok, BufferProcess.review_target(), Minga.Buffer.UndoHistory.review_scope(),
           pos_integer()}
          | :empty
          | {:error, BufferProcess.review_selection_error()}
  defdelegate prepare_review(server, selection), to: BufferProcess

  @doc "Prepares a review decision with its full source footprint and visual-selection ribbon count."
  @spec prepare_review_with_extent(t(), BufferProcess.review_selection()) ::
          {:ok, BufferProcess.review_target(), Minga.Buffer.UndoHistory.review_scope(),
           pos_integer(), Minga.Buffer.ReviewRibbon.extent()}
          | :empty
          | {:error, BufferProcess.review_selection_error()}
  defdelegate prepare_review_with_extent(server, selection), to: BufferProcess

  @doc "Moves to a pending change head in the current version of the buffer."
  @spec move_to_review_change(t(), :next | :previous, pos_integer()) ::
          {:ok, Document.position()} | :at_boundary
  defdelegate move_to_review_change(server, direction, count), to: BufferProcess

  @doc "Reads the cursor and pending change rank from one buffer observation."
  @spec cursor_with_review_position(t()) ::
          {Document.position(),
           {Minga.Buffer.ReviewPosition.rank(), non_neg_integer(), pos_integer(),
            non_neg_integer()}
           | nil}
  defdelegate cursor_with_review_position(server), to: BufferProcess

  @doc "Moves as `]h` would from the exact observation presented in the modeline."
  @spec move_to_presented_review_change(t(), non_neg_integer(), pos_integer(), non_neg_integer()) ::
          {:ok, Document.position()} | :at_boundary | :stale
  defdelegate move_to_presented_review_change(server, version, revision, point), to: BufferProcess

  @doc "Resolves a review text object and applies a selection or operator without a second buffer read."
  @spec review_text_object(t(), :inner | :around, BufferProcess.review_object_action()) ::
          BufferProcess.review_object_result()
  defdelegate review_text_object(server, modifier, action), to: BufferProcess

  @doc "Decides exact prepared units. `:reject_preserving_cursor` maps the cursor instead of moving to the rejected edit."
  @spec decide_review(
          t(),
          BufferProcess.review_target(),
          :keep | :reject | :reject_preserving_cursor
        ) ::
          :ok
          | {:ok, nonempty_list(Minga.Buffer.UndoHistory.rejected_unit())}
          | Minga.Buffer.UndoHistory.blocked()
          | {:error, BufferProcess.review_error()}
  defdelegate decide_review(server, target, decision), to: BufferProcess

  @doc "Returns before and after text for an exact review offer without modifying the file."
  @spec preview_review(t(), BufferProcess.review_target()) ::
          {:ok, String.t(), String.t()}
          | Minga.Buffer.UndoHistory.blocked()
          | {:error, BufferProcess.review_error()}
  defdelegate preview_review(server, target), to: BufferProcess

  @doc "Reads source hunks for an exact review offer with the version of the unchanged live document."
  @spec review_source_hunks(t(), BufferProcess.review_target()) ::
          BufferProcess.review_source_result()
  defdelegate review_source_hunks(server, target), to: BufferProcess

  @doc "Checks that an offered review preview still matches the buffer and history."
  @spec review_offer_current(t(), non_neg_integer(), BufferProcess.review_target()) ::
          :ok | :stale
  defdelegate review_offer_current(server, version, target), to: BufferProcess

  @doc "Resolves the same pending task unit and moves the file cursor to it."
  @spec move_to_review_unit(t(), Minga.Buffer.UndoHistory.review_location()) ::
          {:ok, Document.position()} | :unavailable
  defdelegate move_to_review_unit(server, unit), to: BufferProcess

  @doc "Moves to a still-pending unit in its exact local backing file and returns the placed cursor."
  @spec move_to_local_review_unit(
          t(),
          Minga.Buffer.UndoHistory.review_location(),
          String.t(),
          timeout()
        ) ::
          {:ok, Document.position()}
          | {:error, :review_source_unavailable | :review_source_timeout}
  defdelegate move_to_local_review_unit(server, unit, path, timeout \\ 5_000), to: BufferProcess

  @doc "Requests Keep without waiting for Git or checkpoint publication."
  @spec request_keep(t(), BufferProcess.review_target()) :: :gen_server.request_id()
  defdelegate request_keep(server, target), to: BufferProcess

  @doc "Requests Keep with an OTP request collection and caller-owned correlation label."
  @spec request_keep(
          t(),
          BufferProcess.review_target(),
          term(),
          :gen_server.request_id_collection()
        ) :: :gen_server.request_id_collection()
  defdelegate request_keep(server, target, label, requests), to: BufferProcess

  @doc "Restore one previously rejected review unit without using your redo stack."
  @spec restore_review(t(), Minga.Buffer.UndoHistory.rejected_unit()) ::
          :ok | Minga.Buffer.UndoHistory.blocked() | {:error, BufferProcess.review_error()}
  defdelegate restore_review(server, receipt), to: BufferProcess

  # ── Authorship ─────────────────────────────────────────────────────

  @doc "Who wrote the character at `position`: you, Minga in a task, or `:unattributed`."
  @spec author_at(t(), Document.position()) :: Minga.Buffer.Provenance.author() | nil
  defdelegate author_at(server, position), to: BufferProcess

  @doc "The Minga writer, exact step, time and review state of a live byte at the given buffer version."
  @spec attribution_at(t(), Document.position(), non_neg_integer()) ::
          Minga.Buffer.Provenance.attribution() | nil
  defdelegate attribution_at(server, position, version), to: BufferProcess

  @doc "The distinct authors of each line from `first_line`, at most `count` lines."
  @spec line_authors(t(), non_neg_integer(), non_neg_integer()) :: [
          [Minga.Buffer.Provenance.author()]
        ]
  defdelegate line_authors(server, first_line, count), to: BufferProcess

  @doc "The remaining Minga steps of task `task_id` in this buffer, oldest first, with the ranges each touched."
  @spec minga_changes(t(), Minga.Buffer.Author.id()) :: [
          {Minga.Buffer.Author.key(), [{Document.position(), Document.position()}]}
        ]
  defdelegate minga_changes(server, task_id), to: BufferProcess

  @doc "Reads the task's positioned pending units and the exact offer to decide them together."
  @spec task_review_entries(t(), Minga.Buffer.Author.id()) :: BufferProcess.task_review_offer()
  defdelegate task_review_entries(server, task_id), to: BufferProcess

  @doc "Force the next edit to start a new undo group."
  @spec break_undo_coalescing(t()) :: :ok
  defdelegate break_undo_coalescing(server), to: BufferProcess

  # ── File persistence ───────────────────────────────────────────────

  @doc "Save the buffer to disk."
  @spec save(t()) :: :ok | {:error, term()}
  defdelegate save(server), to: BufferProcess

  @doc "Saves only at the requested version and, with `:expected_path`, the requested file path."
  @spec save_if_version(t(), non_neg_integer()) :: :ok | {:error, term()}
  @spec save_if_version(t(), non_neg_integer(), keyword()) :: :ok | {:error, term()}
  defdelegate save_if_version(server, expected_version, opts \\ []), to: BufferProcess

  @spec prepare_save_as(t(), String.t(), boolean()) ::
          {:ok, save_intent()} | {:error, term()}
  defdelegate prepare_save_as(server, target, overwrite), to: BufferProcess

  @spec save_as_if_version(t(), non_neg_integer(), save_intent(), keyword()) ::
          :ok | {:error, term()}
  defdelegate save_as_if_version(server, expected_version, target, opts \\ []), to: BufferProcess

  @doc """
  Saves all dirty buffers registered for local files to disk.

  Enumerates the Buffer.Registry, filters for dirty buffers, and saves each one.
  Read-only buffers and save failures are logged as warnings but do not block
  other saves. Returns the count of successfully saved buffers and a list of
  any warnings (path + error reason).
  """
  @spec save_all_dirty() :: {non_neg_integer(), [String.t()]}
  def save_all_dirty do
    pids = Registry.select(Minga.Buffer.Registry, [{{:_, :"$1", :_}, [], [:"$1"]}])

    {saved, warnings} =
      Enum.reduce(pids, {0, []}, fn pid, {count, warns} ->
        save_if_dirty(pid, count, warns)
      end)

    {saved, Enum.reverse(warnings)}
  end

  @spec save_if_dirty(pid(), non_neg_integer(), [String.t()]) ::
          {non_neg_integer(), [String.t()]}
  defp save_if_dirty(pid, count, warns) do
    if Process.alive?(pid) and BufferProcess.dirty?(pid) do
      case BufferProcess.save(pid) do
        :ok ->
          {count + 1, warns}

        {:error, reason} ->
          path = BufferProcess.file_path(pid) || "unknown"
          {count, ["failed to save #{path}: #{inspect(reason)}" | warns]}
      end
    else
      {count, warns}
    end
  catch
    :exit, _ -> {count, warns}
  end

  @doc "Save even if the buffer appears clean."
  @spec force_save(t()) :: :ok | {:error, term()}
  defdelegate force_save(server), to: BufferProcess

  @doc "Reload content from disk, discarding unsaved changes."
  @spec reload(t()) :: :ok | {:error, term()}
  defdelegate reload(server), to: BufferProcess

  @doc "Save the buffer to a new file path."
  @spec save_as(t(), String.t()) :: :ok | {:error, term()}
  defdelegate save_as(server, file_path), to: BufferProcess

  @doc "Retargets the buffer without writing content. Refuses a path open in another buffer."
  @spec retarget_path(t(), String.t()) :: :ok | {:error, term()}
  defdelegate retarget_path(server, file_path), to: BufferProcess

  # ── Identity and metadata ──────────────────────────────────────────

  @doc "Returns the metadata needed to list this buffer in one call, without reading content."
  @spec listing_info(t()) :: listing_info()
  defdelegate listing_info(server), to: BufferProcess

  @doc "File path of the buffer, or nil for scratch buffers."
  @spec file_path(t()) :: String.t() | nil
  defdelegate file_path(server), to: BufferProcess

  @doc "Detected filetype (e.g., `:elixir`, `:json`)."
  @spec filetype(t()) :: atom()
  defdelegate filetype(server), to: BufferProcess

  @doc "Override the detected filetype."
  @spec set_filetype(t(), atom()) :: :ok
  defdelegate set_filetype(server, filetype), to: BufferProcess

  @doc "Logical name of the buffer (e.g., `*Messages*`), or nil for file buffers."
  @spec buffer_name(t()) :: String.t() | nil
  defdelegate buffer_name(server), to: BufferProcess

  @doc "Human-readable display name (file basename or buffer name)."
  @spec display_name(t()) :: String.t()
  defdelegate display_name(server), to: BufferProcess

  @doc "Whether the buffer has unsaved changes."
  @spec dirty?(t()) :: boolean()
  defdelegate dirty?(server), to: BufferProcess

  @doc "Whether the buffer is read-only."
  @spec read_only?(t()) :: boolean()
  defdelegate read_only?(server), to: BufferProcess

  @doc "Sets the read-only flag at runtime (e.g. when the backing volume unmounts)."
  @spec set_read_only(t(), boolean()) :: :ok
  defdelegate set_read_only(server, read_only?), to: BufferProcess

  @spec storage(t()) :: Minga.Buffer.State.storage()
  defdelegate storage(server), to: BufferProcess

  @doc "Whether the buffer is hidden from buffer lists."
  @spec unlisted?(t()) :: boolean()
  defdelegate unlisted?(server), to: BufferProcess

  @doc "Whether the buffer survives tab close (e.g., `*Messages*`)."
  @spec persistent?(t()) :: boolean()
  defdelegate persistent?(server), to: BufferProcess

  @doc "Buffer kind: `:file`, `:nofile`, `:nowrite`, `:prompt`, or `:terminal`."
  @spec buffer_type(t()) :: Minga.Buffer.State.buffer_type()
  defdelegate buffer_type(server), to: BufferProcess

  @doc "Monotonic version counter (incremented on every content change)."
  @spec version(t()) :: non_neg_integer()
  defdelegate version(server), to: BufferProcess

  # ── Per-buffer options ─────────────────────────────────────────────

  @doc "Read a per-buffer option (falls back to global config)."
  @spec get_option(t(), atom()) :: term()
  defdelegate get_option(server, name), to: BufferProcess

  @doc "Set a per-buffer option override."
  @spec set_option(t(), atom(), term()) :: {:ok, term()} | {:error, String.t()}
  defdelegate set_option(server, name, value), to: BufferProcess

  @doc "Returns all buffer option values currently cached on this buffer."
  @spec local_options(t()) :: %{atom() => term()}
  defdelegate local_options(server), to: BufferProcess

  @doc "Returns only options explicitly overridden on this buffer."
  @spec local_option_overrides(t()) :: %{atom() => term()}
  defdelegate local_option_overrides(server), to: BufferProcess

  # ── Snapshots ──────────────────────────────────────────────────────

  @doc "Capture a snapshot of the document state (for undo boundaries and tab switching)."
  @spec snapshot(t()) :: document()
  defdelegate snapshot(server), to: BufferProcess

  @doc "Captures the indexed document and its version together for a conditional edit."
  @spec snapshot_with_version(t()) :: {document(), non_neg_integer()}
  defdelegate snapshot_with_version(server), to: BufferProcess

  @doc "Commit a previously captured document snapshot."
  @spec commit_snapshot(t(), document()) :: :ok
  defdelegate commit_snapshot(server, new_buf), to: BufferProcess

  @doc "Render-ready snapshot of visible lines for the rendering pipeline."
  @spec render_snapshot(t(), non_neg_integer(), non_neg_integer()) ::
          Minga.Buffer.RenderSnapshot.t()
  defdelegate render_snapshot(server, first_line, count), to: BufferProcess

  @doc "Atomically consumes renderer deltas and snapshots each line range they changed."
  @spec renderer_consume(t(), [{non_neg_integer(), non_neg_integer()}]) ::
          Minga.Buffer.RendererConsume.t()
  defdelegate renderer_consume(server, prior_affected_ranges \\ []), to: BufferProcess

  @doc "Returns a bounded line range only when the expected version is still current."
  @spec render_lines(t(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          {:ok, Minga.Buffer.RenderSnapshot.t()} | :stale
  defdelegate render_lines(server, expected_version, first_line, count), to: BufferProcess

  @doc "Returns pending review regions qualified by the last renderer observation, with no text payload."
  @spec render_review_regions(
          t(),
          Minga.Buffer.RendererConsume.review_lease(),
          [Minga.Buffer.RendererConsume.line_range()]
        ) :: {:ok, [Minga.Buffer.RendererConsume.review_region()]} | :stale
  defdelegate render_review_regions(server, lease, ranges), to: BufferProcess

  @doc "Returns sequence-qualified changes without advancing a consumer cursor."
  @spec changes_since(t(), ChangeLog.sequence()) :: ChangeLog.sequence_changes()
  defdelegate changes_since(server, sequence), to: BufferProcess

  @doc "Returns the atomic content version and monotonic change sequence."
  @spec sync_revision(t()) :: {non_neg_integer(), ChangeLog.sequence()}
  defdelegate sync_revision(server), to: BufferProcess

  @doc "Returns the file and exact snapshot identity without reading or copying its text."
  @spec file_sync_revision(t()) :: TextSnapshot.identity()
  defdelegate file_sync_revision(server), to: BufferProcess

  @doc """
  Runs `fun` in the buffer process on the text at change sequence `sequence` without waiting for it: it receives the line count and a line reader, and only its result crosses back, as `{:buffer_lines, tag, {:ok, result} | :stale}` to `reply_to`. `:stale` means the buffer is at another sequence.
  """
  @spec request_lines(t(), ChangeLog.sequence(), BufferProcess.lines_reader(), pid(), term()) ::
          :ok
  defdelegate request_lines(server, sequence, fun, reply_to, tag), to: BufferProcess

  @doc "Requests an atomic asynchronous parser synchronization snapshot."
  @spec request_sync_snapshot(t(), :full | ChangeLog.sequence(), pid(), reference()) :: :ok
  defdelegate request_sync_snapshot(server, cursor, reply_to, token), to: BufferProcess

  @doc "Delivers parser output for the buffer's syntax; see `Minga.Buffer.Process.deliver_syntax/2`."
  @spec deliver_syntax(t(), BufferProcess.syntax_delivery()) :: :ok
  defdelegate deliver_syntax(server, delivery), to: BufferProcess

  @doc "Returns the buffer's accepted syntax."
  @spec syntax(t()) :: Minga.Buffer.Syntax.t()
  defdelegate syntax(server), to: BufferProcess

  # ── Edit deltas (for LSP incremental sync) ─────────────────────────

  @doc "Consume edit deltas accumulated since the given consumer's last read, or return `:reset_required` when the consumer must full-sync."
  @spec consume_edit_deltas(t(), Minga.Buffer.ChangeLog.consumer()) ::
          BufferProcess.edit_delta_update()
  defdelegate consume_edit_deltas(server, consumer_id), to: BufferProcess

  # ── Decorations ────────────────────────────────────────────────────

  @doc "Current decoration state (highlights, virtual text, folds, etc.)."
  @spec decorations(t()) :: Minga.Core.Decorations.t()
  defdelegate decorations(server), to: BufferProcess

  @doc "Version counter for decorations (for change detection)."
  @spec decorations_version(t()) :: non_neg_integer()
  defdelegate decorations_version(server), to: BufferProcess

  @doc "Removes every conceal range in a group atomically."
  @spec remove_conceal_group(t(), atom()) :: :ok
  defdelegate remove_conceal_group(server, group), to: BufferProcess

  @doc "Apply a batch of decoration changes atomically."
  @spec batch_decorations(t(), (Minga.Core.Decorations.t() -> Minga.Core.Decorations.t())) ::
          :ok
  defdelegate batch_decorations(server, fun), to: BufferProcess

  @doc "Opens all buffer-owned decoration folds that would hide this line."
  @spec open_decoration_folds_at(t(), non_neg_integer()) :: :ok
  defdelegate open_decoration_folds_at(server, line), to: BufferProcess

  @doc "Replace buffer content and apply decorations in one atomic operation."
  @spec replace_content_with_decorations(t(), String.t(), function(), keyword()) :: :ok
  defdelegate replace_content_with_decorations(server, content, decoration_fn, opts \\ []),
    to: BufferProcess

  @doc "Add a highlight range."
  @spec add_highlight(
          t(),
          Minga.Core.Decorations.highlight_range_pos(),
          Minga.Core.Decorations.highlight_range_pos(),
          keyword()
        ) :: reference()
  defdelegate add_highlight(server, start_pos, end_pos, opts), to: BufferProcess

  @doc "Remove a highlight by ID."
  @spec remove_highlight(t(), reference()) :: :ok
  defdelegate remove_highlight(server, id), to: BufferProcess

  @doc "Remove all highlights in a group."
  @spec remove_highlight_group(t(), atom()) :: :ok
  defdelegate remove_highlight_group(server, group), to: BufferProcess

  @doc "Add virtual text anchored to a line."
  @spec add_virtual_text(t(), Minga.Core.Decorations.highlight_range_pos(), keyword()) ::
          reference()
  defdelegate add_virtual_text(server, anchor, opts), to: BufferProcess

  @doc "Remove virtual text by ID."
  @spec remove_virtual_text(t(), reference()) :: :ok
  defdelegate remove_virtual_text(server, id), to: BufferProcess

  @doc "Add a block decoration (multi-line annotation) anchored to a line."
  @spec add_block_decoration(t(), non_neg_integer(), keyword()) :: reference()
  defdelegate add_block_decoration(server, anchor_line, opts), to: BufferProcess

  @doc "Remove a block decoration by ID."
  @spec remove_block_decoration(t(), reference()) :: :ok
  defdelegate remove_block_decoration(server, id), to: BufferProcess

  # ── Face overrides (per-buffer syntax highlighting customization) ──

  @doc "Current face override map."
  @spec face_overrides(t()) :: %{String.t() => keyword()}
  defdelegate face_overrides(server), to: BufferProcess

  @doc "Override a face's attributes for this buffer."
  @spec remap_face(t(), String.t(), keyword()) :: :ok
  defdelegate remap_face(server, face_name, attrs), to: BufferProcess

  @doc "Remove a face override for this buffer."
  @spec clear_face_override(t(), String.t()) :: :ok
  defdelegate clear_face_override(server, face_name), to: BufferProcess
end
