defmodule Minga.Buffer.Process do
  @moduledoc """
  GenServer wrapping a `Document` with file I/O and dirty tracking.

  Each open file gets its own `Buffer.Process` process, managed by
  the `Buffer.Supervisor` (DynamicSupervisor). If a buffer process
  crashes, only that buffer is lost, and all other buffers and the
  editor continue running.

  ## Examples

      {:ok, pid} = Minga.Buffer.Process.start_link(file_path: "README.md")
      :ok = Minga.Buffer.Process.insert_char(pid, "x")
      true = Minga.Buffer.Process.dirty?(pid)
      :ok = Minga.Buffer.Process.save(pid)
      false = Minga.Buffer.Process.dirty?(pid)
  """

  use GenServer

  alias Minga.Buffer.{
    ChangeLog,
    Conflict,
    ConflictIndex,
    Cursor,
    CursorContext,
    CursorShift,
    Document,
    DraftOrigins,
    FileMutation,
    GitAuthorship,
    InspectionSnapshot,
    Lines,
    LineTraversal,
    LocalMarks,
    Operation,
    Persistence,
    Position,
    Replace,
    ReviewDamage,
    ReviewPosition,
    ReviewRibbon,
    SaveIntent,
    Selection,
    Syntax,
    UndoHistory,
    UndoPatch
  }

  alias Minga.Buffer.EffectAdmission
  alias Minga.Buffer.FileMutation.Admission

  alias Minga.Buffer.Author
  alias Minga.Buffer.DocumentChange
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.KeptReview.{GitEvidence, Ledger, Observation}
  alias Minga.Buffer.Persistence.LocalWriter
  alias Minga.Buffer.Persistence.SystemFileSystem
  alias Minga.Buffer.Provenance
  alias Minga.Buffer.State.LocalPersistence
  alias Minga.Buffer.State.Leases
  alias Minga.Buffer.State.MingaWaits
  alias Minga.Buffer.State.Swap, as: SwapState
  alias Minga.Buffer.UndoHistory.Restore
  alias Minga.Session.Swap
  alias Minga.Session.Swap.Recovery, as: SwapRecovery
  alias Minga.Config
  alias Minga.Core.Decorations
  alias Minga.Core.Face
  alias Minga.Core.PositionEncoding
  alias Minga.Core.Unicode
  alias Minga.Editing.Motion.Char
  alias Minga.Editing.Motion.Line
  alias Minga.Editing.TextObject
  alias Minga.Events
  alias Minga.Git.MergeConflict
  alias Minga.Git.MergeConflict.Entry
  alias Minga.Language

  alias Minga.Buffer.State, as: BufState

  require Author
  import EditSource, only: [is_undo_source: 1]

  @typedoc "Options for starting a buffer server."
  @type start_opt ::
          {:file_path, String.t()}
          | {:content, String.t()}
          | {:name, GenServer.name()}
          | {:buffer_name, String.t()}
          | {:buffer_type, BufState.buffer_type()}
          | {:storage, BufState.storage()}
          | {:allow_missing, boolean()}
          | {:open_policy, :allow_duplicate | :exact_path | :backing_file}
          | {:persistence_file_system, module()}
          | {:persistence_file_system_options, keyword()}
          | {:filetype, atom()}
          | {:options_server, Minga.Config.Options.server() | nil}
          | {:read_only, boolean()}
          | {:unlisted, boolean()}
          | {:persistent, boolean()}
          | {:swap_dir, String.t() | nil}
          | {:swap_backend, module()}
          | {:swap_backend_options, keyword()}
          | {:swap_timer_start, SwapState.timer_start()}
          | {:events_registry, Minga.Events.registry()}
          | {:history_run_budget, pos_integer()}
          | {:keep_observer, BufState.keep_observer()}
          | {:minga_lease, pid()}

  @typedoc "Internal state of the buffer server."
  @type state :: BufState.t()
  @typedoc "Why an undo, redo or `SPC a u` changed nothing: a patch failed, or the history reset after an internal error."
  @type history_error :: UndoPatch.apply_error() | :history_reset
  @opaque review_target :: {pid(), UndoHistory.review_target()}
  @type task_reject_offer :: %{
          buffer: pid(),
          path: String.t() | nil,
          version: non_neg_integer(),
          epoch: pos_integer(),
          target: UndoHistory.review_target(),
          checkpoint: binary() | nil,
          unsaved?: boolean()
        }
  @type task_review_detail ::
          {created? :: boolean(), Minga.Buffer.ReviewHunks.summary() | nil,
           review_excerpt() | nil}
  @typep review_excerpt :: {:snippet, String.t()} | :deletion | :unlocated
  @type task_review_entry ::
          {UndoHistory.review_location(), review_target(),
           [{Document.position(), Document.position()}], task_review_detail()}
  @type task_review_offer ::
          {[task_review_entry()], review_target() | nil, UndoHistory.review_decisions()}
  @type review_source_result ::
          {:ok, non_neg_integer(), [Minga.Core.Diff.hunk()]}
          | UndoHistory.blocked()
          | {:error, :stale_review}
          | :unavailable
  @type review_object_action :: :select | :range | :yank | :delete | :change
  @type review_object_kind :: :charwise | :linewise
  @type review_object_result ::
          :empty
          | {:selected, review_object_kind(), Document.position()}
          | {:range, Document.position(), Document.position()}
          | {:operated, review_object_kind(), String.t(),
             {Document.position(), Document.position()}}
  @type blocked_review ::
          {:blocked, {:overlaps, UndoHistory.minga_group() | :you}, review_target() | nil}
  @type review_error ::
          UndoHistory.review_error()
          | :review_capacity
          | :read_only
          | :review_in_progress
          | :review_capture_failed
          | {:checkpoint_failed, term()}
  @type edit_delta_update :: {:ok, [EditDelta.t()]} | :reset_required
  @type motion_fun :: (Document.t(), Document.position() -> Document.position())
  @typep review_target_input :: UndoHistory.review_target() | UndoHistory.rejected_unit()

  @type review_lines :: :whole | :current | :last | {non_neg_integer(), non_neg_integer()}
  @type review_selection ::
          UndoHistory.review_selection()
          | {:lines, review_lines(), :current | non_neg_integer()}
          | {:cursor, pos_integer()}
          | {:presented_ribbon, Minga.Buffer.RendererConsume.review_lease(), ReviewRibbon.head()}
          | {:visual, :char | :line, Document.position(), Document.position(), non_neg_integer()}
  @type review_selection_error :: :invalid_range | :stale_selection
  @type listing_info :: %{
          name: String.t() | nil,
          file_path: String.t() | nil,
          filetype: atom(),
          unlisted: boolean(),
          read_only: boolean(),
          dirty: boolean()
        }
  @typep operation_result ::
           {:delta, Document.t(), EditDelta.t()}
           | {:full, Document.t()}
           | {:batch, Document.t(), [UndoPatch.t()]}
  @typep operation_undo :: :full | :batch | :force_delta | :force_full
  @typep operation_sync :: :record_delta | :clear
  @typep operation_opts :: {operation_undo(), BufState.edit_source(), operation_sync()}
  @typedoc "A character operator commits the exact found range or reports why no edit ran."
  @type char_operator_result ::
          {:ok, :empty}
          | {:ok, String.t(), Document.position(), Document.position()}
          | :no_motion
          | {:error, :read_only}

  @typedoc "A file-jump operator's committed linewise text and inclusive line positions."
  @type file_jump_operator_result ::
          {:ok, String.t(), Document.position(), Document.position()} | {:error, :read_only}

  @type around_word_operator_result ::
          {:ok, :charwise | :linewise, String.t(), Document.position(), Document.position()}
          | :no_motion
          | {:error, :read_only}

  @typedoc "Identity of the document and caret at a successful character-search line target."
  @type char_line_target :: {pid(), String.t() | nil, overwrite_marker()}

  @typedoc "One byte edit within the captured line, with the undo and resulting caret columns."
  @type char_line_edit :: %{
          start_col: non_neg_integer(),
          remove_bytes: non_neg_integer(),
          replacement: String.t(),
          undo_col: non_neg_integer(),
          cursor_col: non_neg_integer()
        }

  # ── Child Spec ──

  @doc """
  Returns a child spec with `restart: :temporary`.

  Buffers run under a DynamicSupervisor. If a buffer crashes, it should
  stay dead rather than restarting without its original init args (file
  path, content). The Editor detects the dead buffer via `:DOWN` monitor
  and shows a clear indicator to the user.
  """
  @spec child_spec([start_opt()]) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary
    }
  end

  # ── Client API ──

  @doc "Starts a buffer server. Pass `file_path:` to open a file, or `content:` for an unnamed buffer."
  @spec start_link([start_opt()]) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "Opens a file, replacing the current buffer content."
  @spec open(GenServer.server(), String.t()) :: :ok | {:error, term()}
  def open(server, file_path) do
    GenServer.call(server, {:open, file_path})
  end

  @doc "Inserts a character at the current cursor position."
  @spec insert_char(GenServer.server(), String.t(), EditSource.t()) :: :ok
  def insert_char(server, char, source \\ EditSource.user()) do
    GenServer.call(server, {:insert_text, char, source})
  end

  @doc """
  Inserts a string at the current cursor position.

  The whole string is inserted in one buffer operation, advancing the cursor to the end.
  """
  @spec insert_text(GenServer.server(), String.t(), EditSource.t()) ::
          :ok | {:error, :read_only}
  def insert_text(server, text, source \\ EditSource.user()) do
    GenServer.call(server, {:insert_text, text, source})
  end

  @typedoc "Text revision, monotonic edit sequence, and caret of a committed overwrite."
  @type overwrite_marker :: {non_neg_integer(), non_neg_integer(), Document.position()}

  @doc "Overwrites one character at the current caret and returns the before/after markers and restoration receipt from the same edit."
  @spec overwrite_at_cursor(GenServer.server(), String.t()) ::
          {:ok, overwrite_marker(), overwrite_marker(), Operation.overwrite_receipt()}
          | {:error, :read_only}
  def overwrite_at_cursor(server, text) when is_binary(text) and byte_size(text) > 0 do
    GenServer.call(server, {:overwrite_at_cursor, text})
  end

  @doc "Restores an exact overwrite only if the expected revision and cursor are still current."
  @spec restore_overwrite(GenServer.server(), overwrite_marker(), Operation.overwrite_receipt()) ::
          {:ok, overwrite_marker()} | {:error, :stale | :read_only | :invalid_range}
  def restore_overwrite(server, marker, receipt) do
    GenServer.call(server, {:restore_overwrite, marker, receipt})
  end

  @doc "Inserts newline-terminated text as complete lines above the cursor."
  @spec insert_lines_above(GenServer.server(), String.t()) :: :ok | {:error, :read_only}
  def insert_lines_above(server, lines), do: GenServer.call(server, {:insert_lines_above, lines})

  @doc "Inserts newline-prefixed text as complete lines below the cursor."
  @spec insert_lines_below(GenServer.server(), String.t()) :: :ok | {:error, :read_only}
  def insert_lines_below(server, lines), do: GenServer.call(server, {:insert_lines_below, lines})

  @doc "Inserts file lines below the caret, only if the captured cursor and edit sequence still match."
  @spec insert_file_lines_if_current(GenServer.server(), Cursor.checkpoint(), String.t()) ::
          :ok | {:error, :stale | :read_only | :invalid_range}
  def insert_file_lines_if_current(server, checkpoint, text) when is_binary(text) do
    GenServer.call(server, {:insert_file_lines_if_current, checkpoint, text})
  end

  @doc """
  Replaces a characterwise inclusive range with new text, as one undo entry.

  The range and the cursor follow `Minga.Buffer.Operation.replace_range/4`. Returns `{:error, :invalid_utf8}` when the result would not be valid UTF-8, for example because a column falls inside a multi-byte code point, and `{:error, :malformed_edit}` when a position or the replacement has the wrong shape. The buffer is unchanged on every error.
  """
  @spec apply_edit(
          GenServer.server(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          String.t(),
          EditSource.t()
        ) :: :ok | {:error, :read_only | Operation.edit_error()}
  def apply_edit(
        server,
        start_line,
        start_col,
        end_line,
        end_col,
        new_text,
        source \\ EditSource.user()
      ) do
    GenServer.call(
      server,
      {:apply_edit, {start_line, start_col}, {end_line, end_col}, new_text, source}
    )
  end

  @doc "Replaces complete lines, adding a separator only when the replacement needs one before an unselected following line."
  @spec replace_lines(
          GenServer.server(),
          non_neg_integer(),
          non_neg_integer(),
          String.t(),
          EditSource.t()
        ) :: :ok | {:error, :read_only}
  def replace_lines(server, start_line, end_line, new_text, source \\ EditSource.user())
      when start_line >= 0 and end_line >= 0 and is_binary(new_text) do
    GenServer.call(server, {:replace_lines, start_line, end_line, new_text, source})
  end

  @doc "Atomically replaces a half-open byte range as its own undo entry when the buffer version is current."
  @spec replace_byte_range_if_version(
          GenServer.server(),
          non_neg_integer(),
          Document.position(),
          non_neg_integer(),
          String.t(),
          EditSource.t()
        ) :: {:ok, non_neg_integer()} | {:error, :invalid_range | :read_only | :stale}
  def replace_byte_range_if_version(
        server,
        expected_version,
        position,
        byte_length,
        replacement,
        source \\ EditSource.user()
      )
      when is_integer(expected_version) and expected_version >= 0 and
             is_integer(byte_length) and byte_length >= 0 and is_binary(replacement) do
    GenServer.call(
      server,
      {:replace_byte_range_if_version, expected_version, position, byte_length, replacement,
       source}
    )
  end

  @typedoc "A single text edit: `{start_pos, end_pos, replacement_text}`."
  @type text_edit ::
          {{non_neg_integer(), non_neg_integer()}, {non_neg_integer(), non_neg_integer()},
           String.t()}

  @doc """
  Applies multiple text edits in a single GenServer call.

  All edits are applied to the Document sequentially, but only one undo
  entry is pushed and the version bumps once. Edits should be sorted in
  reverse document order (last position first) so earlier offsets remain
  valid as later text is replaced. If edits are not pre-sorted, this
  function sorts them automatically. Each edit follows
  `Minga.Buffer.Operation.replace_range/4`: a column past its line's end
  means the line end.

  Returns `{:error, {:edit_failed, index, :invalid_utf8}}`, and changes
  nothing, when the buffer is not valid UTF-8 or the edit at `index` in
  `edits` would leave it invalid, for example overlapping edits that split
  a code point. Returns `{:error, {:edit_failed, index, :malformed_edit}}`,
  and changes nothing, when the edit at `index` is not a
  `{{line, col}, {line, col}, text}` tuple with non-negative integer
  positions and a binary text.

  Used by AI/LSP batch operations to avoid N round-trips and N undo entries.

  Source defaults to `{:lsp, :unknown}` (not `:user`) because batch edits
  are typically LSP code actions or agent tool calls, not interactive typing.
  """
  @spec apply_edits(GenServer.server(), [text_edit()], EditSource.t()) ::
          :ok | {:error, :read_only | Operation.batch_error()}
  def apply_edits(server, edits, source \\ EditSource.lsp(:unknown)) when is_list(edits) do
    GenServer.call(server, {:apply_edits, edits, source})
  end

  @doc """
  Shifts every line from `start_line` to `end_line` by one indentation level as one edit.

  The shift is one undo step and one document edit. Change-log consumers and `:buffer_changed` subscribers still receive one delta per changed line, each with its own version and sequence, in the order a line-by-line edit would have produced them. See `Minga.Buffer.Operation.shift_lines/4`.
  """
  @spec shift_lines(
          GenServer.server(),
          non_neg_integer(),
          non_neg_integer(),
          Operation.line_shift(),
          EditSource.t()
        ) :: :ok | {:error, :read_only}
  def shift_lines(server, start_line, end_line, shift, source \\ EditSource.user())
      when is_integer(start_line) and start_line >= 0 and is_integer(end_line) and
             end_line >= start_line do
    GenServer.call(server, {:shift_lines, start_line, end_line, shift, source})
  end

  @doc """
  Atomically finds and replaces text in the buffer, recording `source` as the edit's author.

  The search, ambiguity check, and replacement all happen inside a single
  `handle_call`, so there is no TOCTOU race between reading content and
  applying the edit. Returns `{:ok, message}` on success, or `{:error, reason}`
  if the text is not found, is ambiguous (multiple matches), or the buffer
  is read-only. Minga passes its author key (`Minga.Buffer.EditSource.minga/2`).
  """
  @typedoc "An edit boundary as `{start_line, end_line}` (both inclusive, 0-indexed), or nil for unbounded."
  @type boundary :: {non_neg_integer(), non_neg_integer()} | nil

  @spec find_and_replace(
          GenServer.server(),
          String.t(),
          String.t(),
          BufState.edit_source(),
          boundary()
        ) :: {:ok, String.t()} | {:error, String.t()}
  def find_and_replace(server, old_text, new_text, source, boundary \\ nil)
      when is_undo_source(source) do
    GenServer.call(server, {:find_and_replace, old_text, new_text, boundary, source})
  end

  @doc """
  Checks the full source revision and prepares and commits a file mutation in
  the owning callback. A successful mutation is one undo entry attributed to
  `source`, with one patch per changed region; errors leave content, version
  and undo history unchanged.

  A file buffer also writes its file before it replies (ADR-0012, decision 7), so
  the change is on disk when the call returns. `{:create, text}` creates the file
  and `:delete` deletes it; the buffer keeps holding the deleted file, empty,
  until the deletion is kept or rejected. The write is the buffer's text as it
  is, with no format on save and no whitespace transforms. In order, inside the
  one call:

    1. A buffer holding recovered text nobody restored or discarded refuses with
       `:recovered_unsaved_text`.
    2. The revision is checked against the buffer.
    3. A buffer with your unsaved edits holds the request until you save it
       (ADR-0012, decisions 4 and 5), with no time limit. It calls `on_wait` with
       the buffer's pid once, when it starts waiting. After every save, the buffer
       retries its waiting requests in arrival order, each prepared again against
       the text now (`FileMutation.rebase/3`): an `{:edit, pairs}` applies when each
       old text still matches exactly once, and a whole-file operation only when the
       text is still the text the revision was checked against. Otherwise it refuses
       with `:changed_while_waiting`. A wait ends with `:stopped_while_waiting` when
       the task's stop drops it (`drop_minga_waits/2`), and with `:buffer_stopped`
       when the buffer stops. A successful write after a wait has a receipt with
       `waited?: true`.
    4. The file on disk is compared with the last saved text by content digest.
       When it changed outside Minga, the buffer reloads it as a history edit
       (`UndoHistory.reload/3`) and tries once more, against the reloaded text
       (see `FileMutation.rebase/3`). It refuses when the reload fails, or with
       `:file_changed` when the file changed again. The reload stays either way.
    5. The next state is computed, history checkpoint included. With a review
       record, the checkpoint is written as pending; a failed record write
       refuses and leaves the file alone.
    6. The file is written atomically (or deleted), then the pending checkpoint
       becomes the committed one. A failed file write drops the pending checkpoint.

  Any refusal replies with the buffer as it was. A buffer with no file mutates
  its text only and cannot create or delete.
  """
  @spec conditional_mutate(
          GenServer.server(),
          FileMutation.expectation(),
          FileMutation.operation(),
          FileMutation.identity(),
          BufState.edit_source(),
          [conditional_mutate_opt()]
        ) :: {:ok, FileMutation.Receipt.t()} | {:error, term()}
  def conditional_mutate(server, expected, operation, identity, source, opts \\ [])
      when is_undo_source(source) and is_list(opts) do
    on_wait = Keyword.get(opts, :on_wait, fn _buffer -> :ok end)
    buffer = whereis!(server, :conditional_mutate)
    register = Keyword.get(opts, :admission)

    with {:ok, admission} <- if(register, do: register.(buffer), else: {:ok, nil}) do
      # The reply alias doubles as the monitor of the buffer.
      reply_to = Process.monitor(buffer, alias: :demonitor)
      checked = {Keyword.get(opts, :target), admission}
      request = {:conditional_mutate, expected, operation, identity, source, reply_to, checked}

      case call_releasing(buffer, request, reply_to, admission) do
        :waiting ->
          on_wait.(buffer)
          await_minga_write(reply_to, admission)

        reply ->
          Process.demonitor(reply_to, [:flush])
          reply
      end
    end
  end

  @typedoc "Options for `conditional_mutate/6`."
  @type conditional_mutate_opt ::
          {:on_wait, (pid() -> term())}
          | {:admission, (pid() -> {:ok, Admission.t()} | {:error, :stale_invocation})}
          | {:target, FileMutation.target()}

  @doc """
  Drops every Minga edit of the task `task_id` that waits for you to save this buffer, at once.

  Each dropped call returns `{:error, :stopped_while_waiting}`, and its edit is never made. Returns the steps of the dropped edits, oldest first, so the task knows which of its calls ended here rather than in a write.
  """
  @spec drop_minga_waits(GenServer.server(), Author.id()) :: [Author.step()]
  def drop_minga_waits(server, task_id) when is_binary(task_id),
    do: GenServer.call(server, {:drop_minga_waits, task_id})

  @doc """
  Takes a lease on this buffer for a Minga edit, held by `holder` until that process ends (ADR-0012, decision 8).

  The buffer monitors `holder`. A buffer a Minga edit started closes when its last lease ends, unless the editor showed it; a buffer you have open is never closed by a lease. Taking a lease the holder already holds changes nothing.
  """
  @spec lease(GenServer.server(), pid()) :: :ok
  def lease(server, holder) when is_pid(holder), do: GenServer.call(server, {:lease, holder})

  @doc """
  Tells a buffer that you have it open, because the editor shows or keeps it.

  From then on no lease closes it. A buffer that a Minga edit started first takes what its file holds now, if it is clean, then announces `:buffer_opened` again, as yours, so the listeners that skipped its Minga-only open (language servers, git, recent files) attach to it now. A call, so a buffer whose last lease ended just before exits instead of being handed to you as it closes.
  """
  @spec opened_by_you(GenServer.server()) :: :ok
  def opened_by_you(server), do: GenServer.call(server, :opened_by_you)

  @doc "True while the buffer is open only for Minga's edits: a Minga edit started it and the editor never showed it."
  @spec minga_only?(GenServer.server()) :: boolean()
  def minga_only?(server), do: GenServer.call(server, :minga_only?)

  @spec whereis!(GenServer.server(), atom()) :: pid() | {atom(), node()}
  defp whereis!(server, request) do
    case GenServer.whereis(server) do
      nil -> exit({:noproc, {GenServer, :call, [server, request, :infinity]}})
      buffer -> buffer
    end
  end

  @spec call_releasing(pid() | {atom(), node()}, tuple(), reference(), Admission.t() | nil) ::
          term()
  defp call_releasing(buffer, request, reply_to, admission) do
    GenServer.call(buffer, request, :infinity)
  catch
    :exit, reason ->
      Process.demonitor(reply_to, [:flush])

      if EffectAdmission.claimed?(admission),
        do: {:error, :write_outcome_unconfirmed},
        else: exit(reason)
  end

  # No time limit: the wait ends with the buffer's reply, a stop, or the buffer going away.
  @spec await_minga_write(reference(), Admission.t() | nil) ::
          {:ok, FileMutation.Receipt.t()} | {:error, term()}
  defp await_minga_write(reply_to, admission) do
    receive do
      {^reply_to, reply} ->
        Process.demonitor(reply_to, [:flush])
        reply

      {:DOWN, ^reply_to, :process, _buffer, _reason} ->
        if EffectAdmission.claimed?(admission),
          do: {:error, :write_outcome_unconfirmed},
          else: {:error, :buffer_stopped}
    end
  end

  @doc """
  Merges fork content against the current parent, optionally staging the raw fork
  draft before installing the merge. Staging runs under parent ownership and
  failure leaves the parent unchanged. The merge is one undo entry attributed
  to `source`, with one patch per changed region.
  """
  @spec merge_fork(
          GenServer.server(),
          Document.t(),
          {Document.t(), DraftOrigins.t()},
          :agent | Author.key(),
          (String.t() -> :ok | {:conflict, term()} | {:error, term()}) | nil
        ) :: {:ok, String.t()} | {:conflict, term()} | {:error, term()}
  def merge_fork(server, ancestor, {fork, origins}, source, staging \\ nil)
      when (source == :agent or Author.is_key(source)) and
             (is_nil(staging) or is_function(staging, 1)) do
    GenServer.call(server, {:merge_fork, ancestor, fork, origins, staging, source}, :infinity)
  end

  @doc """
  Installs a resolved fork only at the reviewed parent revision, after staging succeeds.

  The installation is one undo entry attributed to `source`, with one patch per changed region.
  """
  @spec install_fork_resolution(
          GenServer.server(),
          non_neg_integer(),
          {String.t(), [FileMutation.splice()], [DraftOrigins.range()]},
          String.t(),
          (String.t() -> :ok | {:conflict, term()} | {:error, term()}),
          :agent | Author.key()
        ) :: {:ok, String.t()} | {:conflict, term()} | {:error, term()}
  def install_fork_resolution(server, version, merged, fork_content, staging, source)
      when source == :agent or Author.is_key(source) do
    GenServer.call(
      server,
      {:install_fork_resolution, version, merged, fork_content, staging, source},
      :infinity
    )
  end

  @doc "Publishes deletion under parent ownership without discarding the open buffer's bytes."
  @spec publish_fork_deletion(
          GenServer.server(),
          String.t(),
          (-> :ok | {:conflict, term()} | {:error, term()})
        ) :: :ok | {:conflict, term()} | {:error, term()}
  def publish_fork_deletion(server, ancestor, publication) when is_function(publication, 0) do
    GenServer.call(server, {:publish_fork_deletion, ancestor, publication}, :infinity)
  end

  @doc "Deletes the character before the cursor (backspace)."
  @spec delete_before(GenServer.server()) :: :ok
  def delete_before(server) do
    GenServer.call(server, :delete_before)
  end

  @doc "Deletes the character at the cursor (delete forward)."
  @spec delete_at(GenServer.server()) :: :ok
  def delete_at(server) do
    GenServer.call(server, :delete_at)
  end

  @doc "Moves the cursor in the given direction."
  @spec move(GenServer.server(), Document.direction()) :: :ok
  def move(server, direction) when direction in [:left, :right, :up, :down] do
    GenServer.call(server, {:move, direction})
  end

  @doc "Moves the cursor to an exact position."
  @spec move_to(GenServer.server(), Document.position()) :: :ok
  def move_to(server, {line, col} = pos) when line >= 0 and col >= 0 do
    GenServer.call(server, {:move_to, pos})
  end

  @doc "Restores a saved cursor, following intervening line edits before placing it."
  @spec restore_cursor(GenServer.server(), Cursor.checkpoint()) :: :ok
  def restore_cursor(server, checkpoint),
    do: GenServer.call(server, {:restore_cursor, checkpoint})

  @doc "Moves to an exact byte position only while the expected content revision is current."
  @spec move_to_if_version(GenServer.server(), non_neg_integer(), Document.position()) ::
          {:ok, Document.position()} | {:error, :stale | :position_out_of_range}
  def move_to_if_version(server, version, {line, col} = position)
      when is_integer(version) and version >= 0 and is_integer(line) and line >= 0 and
             is_integer(col) and col >= 0 do
    GenServer.call(server, {:move_to_if_version, version, position})
  end

  @doc "Validates an exact byte position without moving the cursor."
  @spec resolve_position_if_version(GenServer.server(), non_neg_integer(), Document.position()) ::
          {:ok, Document.position()} | {:error, :stale | :position_out_of_range}
  def resolve_position_if_version(server, version, {line, col} = position)
      when is_integer(version) and version >= 0 and is_integer(line) and line >= 0 and
             is_integer(col) and col >= 0 do
    GenServer.call(server, {:resolve_position_if_version, version, position})
  end

  @doc "Moves to an exact external UTF-16 position only while the expected content revision is current."
  @spec move_to_utf16_if_version(
          GenServer.server(),
          non_neg_integer(),
          pos_integer(),
          non_neg_integer()
        ) ::
          {:ok, Document.position()}
          | {:error, :stale | :line_out_of_range | :column_out_of_range | :column_not_boundary}
  def move_to_utf16_if_version(server, version, line, column)
      when is_integer(version) and version >= 0 and is_integer(line) and line > 0 and
             is_integer(column) and column >= 0 do
    GenServer.call(server, {:move_to_utf16_if_version, version, line, column})
  end

  @doc "Resolves an exact external UTF-16 position without moving the cursor."
  @spec resolve_utf16_position_if_version(
          GenServer.server(),
          non_neg_integer(),
          pos_integer(),
          non_neg_integer()
        ) ::
          {:ok, Document.position()}
          | {:error, :stale | :line_out_of_range | :column_out_of_range | :column_not_boundary}
  def resolve_utf16_position_if_version(server, version, line, column)
      when is_integer(version) and version >= 0 and is_integer(line) and line > 0 and
             is_integer(column) and column >= 0 do
    GenServer.call(server, {:resolve_utf16_position_if_version, version, line, column})
  end

  @doc "Applies a cursor motion inside the buffer process."
  @spec apply_motion(GenServer.server(), motion_fun()) :: :ok
  def apply_motion(server, motion_fn) when is_function(motion_fn, 2) do
    GenServer.call(server, {:apply_motion, motion_fn})
  end

  @file_io_call_timeout 30_000

  # The change log and its consumers keep a described edit's inserted text. Past this size a change resets them:
  # a full resync then costs less than following an edit that replaces most of a large file.
  @max_described_bytes 262_144

  @doc "Saves the buffer content to the associated file."
  @spec save(GenServer.server()) :: :ok | {:error, term()}
  def save(server) do
    GenServer.call(server, :save, @file_io_call_timeout)
  end

  @doc """
  Saves the buffer content to the associated file only when the version matches.

  Option `:expected_path` also requires the buffer's file path to match, in the same mailbox turn as the save.

  Option `:drop_minga_waits`, a list of task ids, first drops those tasks' Minga edits waiting for this save, in the same call, as `drop_minga_waits/2` does. A reject that saves first passes it (ADR-0012, decision 6).
  """
  @spec save_if_version(GenServer.server(), non_neg_integer(), keyword()) ::
          :ok | {:error, term()}
  def save_if_version(server, expected_version, opts \\ [])
      when is_integer(expected_version) and expected_version >= 0 and is_list(opts) do
    GenServer.call(server, {:save_if_version, expected_version, opts}, @file_io_call_timeout)
  end

  @doc "Force-saves the buffer, skipping mtime conflict detection."
  @spec force_save(GenServer.server()) :: :ok | {:error, term()}
  def force_save(server) do
    GenServer.call(server, :force_save, @file_io_call_timeout)
  end

  @doc "Captures the target and overwrite policy for an explicit-path save."
  @spec prepare_save_as(GenServer.server(), String.t(), boolean()) ::
          {:ok, SaveIntent.t()} | {:error, term()}
  def prepare_save_as(server, file_path, overwrite)
      when is_binary(file_path) and is_boolean(overwrite) do
    GenServer.call(server, {:prepare_save_as, file_path, overwrite}, @file_io_call_timeout)
  end

  @doc "Reloads the buffer from disk, preserving cursor position (clamped). Clears undo/redo history."
  @spec reload(GenServer.server()) :: :ok | {:error, term()}
  def reload(server) do
    GenServer.call(server, :reload, @file_io_call_timeout)
  end

  @doc "Reconciles one external disk hint against current buffer state."
  @spec reconcile_disk_change(GenServer.server(), String.t(), :native | :bulk) ::
          :ignored | :unchanged | :reloaded | :conflict | {:error, term()}
  def reconcile_disk_change(server, path, source) when source in [:native, :bulk] do
    GenServer.call(server, {:external_change, path, source}, @file_io_call_timeout)
  end

  @doc "Saves the buffer content to a specific file path."
  @spec save_as(GenServer.server(), String.t()) :: :ok | {:error, term()}
  def save_as(server, file_path) do
    GenServer.call(server, {:save_as, file_path}, @file_io_call_timeout)
  end

  @doc "Saves the buffer to a specific file path only when the version matches."
  @spec save_as_if_version(
          GenServer.server(),
          non_neg_integer(),
          SaveIntent.t(),
          keyword()
        ) ::
          :ok | {:error, term()}
  def save_as_if_version(server, expected_version, %SaveIntent{} = intent, opts \\ [])
      when is_integer(expected_version) and expected_version >= 0 and
             is_list(opts) do
    GenServer.call(
      server,
      {:save_as_if_version, expected_version, intent, opts},
      @file_io_call_timeout
    )
  end

  @doc "Retargets the buffer without writing content. Refuses a path open in another buffer."
  @spec retarget_path(GenServer.server(), String.t()) :: :ok | {:error, term()}
  def retarget_path(server, file_path) do
    GenServer.call(server, {:retarget_path, file_path}, @file_io_call_timeout)
  end

  @doc "Replaces the entire buffer content, pushing the old content onto the undo stack."
  @spec replace_content(GenServer.server(), String.t(), BufState.edit_source()) ::
          :ok | {:error, :read_only}
  def replace_content(server, new_content, source \\ :user)
      when is_binary(new_content) and source in [:user, :agent, :lsp, :recovery] do
    GenServer.call(server, {:replace_content, new_content, source})
  end

  @doc """
  Takes unsaved text from the exact swap publication read by recovery.

  A superseded or discarded publication returns `{:error, :stale_swap}`. A buffer with newer
  unsaved text returns `{:error, :modified}`. A successful takeover publishes the buffer's own
  swap before removing the source. A failed publication leaves the original available.
  Automatic adoption refuses if the disk baseline changed after the read.
  """
  @spec adopt_recovered_text(
          GenServer.server(),
          String.t(),
          Swap.identity(),
          :explicit | :automatic
        ) ::
          :ok | {:error, :read_only | :modified | :binary_file | :stale_swap}
  def adopt_recovered_text(server, content, %{swap_path: _} = source, mode \\ :explicit)
      when is_binary(content) and mode in [:explicit, :automatic] do
    GenServer.call(server, {:adopt_recovered_text, content, source, mode}, @file_io_call_timeout)
  end

  # A quit must not wait long on a buffer that is busy with slow file work.
  @swap_release_timeout 2_000

  @doc """
  Stops swap writes and removes this buffer's swap file in `swap_dir`, because the user is quitting on purpose.

  The caller waits up to `timeout` (2 seconds by default). If the request is still queued when that deadline passes, the buffer leaves the swap available for recovery.

  A successful release keeps the saved review checkpoint, if any, and stops further swap writes. If publication fails, the previous generation remains recoverable and the call returns the failure. A buffer that writes into another directory, or writes no swap files, is left as it is.
  """
  @spec release_swap(GenServer.server(), String.t(), timeout()) :: :ok | {:error, term()}
  def release_swap(server, swap_dir, timeout \\ @swap_release_timeout) when is_binary(swap_dir) do
    GenServer.call(server, {:release_swap, swap_dir, swap_discard_deadline(timeout)}, timeout)
  end

  @doc "Completes the deliberate discard boundary before an editor closes a buffer."
  @spec prepare_close(GenServer.server()) :: :ok | {:error, term()}
  def prepare_close(server) do
    deadline = swap_discard_deadline(@file_io_call_timeout)
    GenServer.call(server, {:prepare_close, deadline}, @file_io_call_timeout)
  catch
    :exit, {:noproc, _call} -> :ok
    :exit, reason -> {:error, reason}
  end

  @doc "Stops a clean, nonpersistent buffer after releasing its swap in the same mailbox turn."
  @spec close_if_clean(GenServer.server()) ::
          {:ok, String.t() | :scratch} | :already_closed | {:error, term()}
  @spec close_if_clean(GenServer.server(), GenServer.server()) ::
          {:ok, String.t() | :scratch} | :already_closed | {:error, term()}
  def close_if_clean(server, wait_tracker \\ Minga.Frontend.WaitRequests) do
    deadline = swap_discard_deadline(@file_io_call_timeout)
    GenServer.call(server, {:close_if_clean, deadline, wait_tracker}, @file_io_call_timeout)
  catch
    :exit, {:noproc, _call} -> :already_closed
    :exit, reason -> {:error, reason}
  end

  @doc "Atomically replaces content at `expected_version`, preserving the nearest valid cursor position."
  @spec replace_content_if_version(
          GenServer.server(),
          non_neg_integer(),
          String.t(),
          BufState.edit_source()
        ) :: {:ok, non_neg_integer()} | {:error, :read_only | :stale}
  def replace_content_if_version(server, expected_version, new_content, source \\ :user)
      when is_integer(expected_version) and expected_version >= 0 and is_binary(new_content) and
             is_undo_source(source) do
    GenServer.call(server, {:replace_content_if_version, expected_version, new_content, source})
  end

  @doc "Replaces content only while the exact file and snapshot revision still match."
  @spec replace_content_if_snapshot(
          GenServer.server(),
          Minga.Buffer.TextSnapshot.identity(),
          String.t(),
          BufState.edit_source()
        ) :: {:ok, non_neg_integer()} | {:error, :read_only | :stale}
  def replace_content_if_snapshot(server, {path, version, sequence} = identity, content, source)
      when (is_nil(path) or is_binary(path)) and is_integer(version) and version >= 0 and
             is_integer(sequence) and sequence >= 0 and is_binary(content) and
             is_undo_source(source) do
    GenServer.call(server, {:replace_content_if_snapshot, identity, content, source})
  end

  @doc "Replaces buffer content bypassing read-only. For programmatic panel updates."
  @spec replace_generated_content(GenServer.server(), String.t()) :: :ok
  def replace_generated_content(server, new_content) do
    GenServer.call(server, {:replace_generated_content, new_content})
  end

  @doc "Accepts content as the saved base revision and clears dirty state."
  @spec accept_saved_content(GenServer.server(), String.t()) :: :ok
  def accept_saved_content(server, new_content) do
    GenServer.call(server, {:accept_saved_content, new_content}, @file_io_call_timeout)
  end

  @doc "Conditionally reloads an offered file after rechecking the buffer and disk in one buffer call."
  @spec reload_if_offered(GenServer.server(), Minga.Buffer.TextSnapshot.identity(), binary()) ::
          :ok | {:error, term()}
  def reload_if_offered(server, identity, offered) do
    GenServer.call(server, {:reload_if_offered, identity, offered}, @file_io_call_timeout)
  end

  @doc """
  Marks the buffer saved when its content already equals the file on disk.

  Used after another owner (for example, an agent edit publication) wrote the buffer's exact content to its file. Content, cursor, and undo history are untouched. Returns `{:error, :content_differs}` and leaves the buffer dirty when disk and buffer disagree, so unsaved user edits are never hidden.
  """
  @spec mark_saved_if_disk_matches(GenServer.server()) ::
          :ok | {:error, :content_differs | :no_file_path | term()}
  def mark_saved_if_disk_matches(server) do
    GenServer.call(server, :mark_saved_if_disk_matches, @file_io_call_timeout)
  end

  @doc "Acknowledges the current disk metadata after the user chooses to keep local edits."
  @spec acknowledge_disk_change(GenServer.server()) :: :ok
  def acknowledge_disk_change(server) do
    GenServer.call(server, :acknowledge_disk_change, @file_io_call_timeout)
  end

  @doc "Returns the full text content of the buffer."
  @spec content(GenServer.server()) :: String.t()
  def content(server) do
    GenServer.call(server, :content)
  end

  @doc "Returns content and mutation version atomically in one call."
  @spec content_with_version(GenServer.server()) :: {String.t(), non_neg_integer()}
  def content_with_version(server) do
    GenServer.call(server, :content_with_version)
  end

  @doc "Returns the whole text with its content version and change sequence, read in one turn."
  @spec text_snapshot(GenServer.server()) :: Minga.Buffer.TextSnapshot.t()
  def text_snapshot(server), do: GenServer.call(server, :text_snapshot)

  @doc "Returns the version if it still names the observed buffer content."
  @spec version_for_content(GenServer.server(), binary(), non_neg_integer() | nil) ::
          {:ok, non_neg_integer()} | {:error, :stale}
  def version_for_content(server, fingerprint, observed_version) do
    GenServer.call(server, {:version_for_content, fingerprint, observed_version})
  end

  @doc "Returns path, text, cursor, and edit version in one buffer observation."
  @spec file_observation(GenServer.server()) ::
          {String.t() | nil, String.t(), Document.position(), non_neg_integer()}
  def file_observation(server), do: GenServer.call(server, :file_observation)

  @doc "Returns the complete text and file path from one buffer state only if the text fits."
  @spec bounded_content_with_path(GenServer.server(), non_neg_integer()) ::
          {:ok, String.t(), String.t() | nil} | {:error, :too_large}
  def bounded_content_with_path(server, max_bytes)
      when is_integer(max_bytes) and max_bytes >= 0 do
    GenServer.call(server, {:bounded_content_with_path, max_bytes})
  end

  @doc "Returns a byte-bounded prefix, mutation version, and whether it is the whole buffer."
  @spec content_prefix_with_version(GenServer.server(), non_neg_integer()) ::
          {binary(), non_neg_integer(), boolean()}
  def content_prefix_with_version(server, max_bytes) when max_bytes >= 0 do
    GenServer.call(server, {:content_prefix_with_version, max_bytes})
  end

  @doc "Returns the buffer-owned merge conflict entries."
  @spec conflicts(GenServer.server()) :: [Minga.Git.MergeConflict.Entry.t()]
  def conflicts(server), do: GenServer.call(server, :conflicts)

  @doc "Returns the buffer-owned merge conflict count."
  @spec conflict_count(GenServer.server()) :: non_neg_integer()
  def conflict_count(server), do: GenServer.call(server, :conflict_count)

  @doc "Returns content, cursor, and merge conflict entries from one buffer state."
  @spec conflict_snapshot(GenServer.server()) ::
          {String.t(), Document.position(), [Minga.Git.MergeConflict.Entry.t()]}
  def conflict_snapshot(server), do: GenServer.call(server, :conflict_snapshot)

  @doc "Returns the current version and conflict markers used by the renderer."
  @spec conflict_render_snapshot(GenServer.server()) :: {non_neg_integer(), [Entry.t()]}
  def conflict_render_snapshot(server), do: GenServer.call(server, :conflict_render_snapshot)

  @doc "Returns the cursor, public conflict regions, and version from one buffer state."
  @spec conflict_view(GenServer.server()) :: Conflict.view()
  def conflict_view(server), do: GenServer.call(server, :conflict_view)

  @doc "Resolves one indexed conflict when its observed buffer version still matches."
  @spec resolve_conflict(
          GenServer.server(),
          non_neg_integer(),
          Conflict.target(),
          Conflict.choice()
        ) :: {:ok, Conflict.resolution()} | {:error, Conflict.rejection()}
  def resolve_conflict(server, expected_version, target, choice)
      when is_integer(expected_version) and expected_version >= 0 and
             choice in [:current, :incoming, :both] do
    case target do
      {:cursor, line} when is_integer(line) and line >= 0 ->
        GenServer.call(server, {:resolve_conflict, expected_version, target, choice})

      {:region, %{start_line: start_line, end_line: end_line}}
      when is_integer(start_line) and is_integer(end_line) and start_line >= 0 and
             end_line >= start_line ->
        GenServer.call(server, {:resolve_conflict, expected_version, target, choice})
    end
  end

  @doc "Returns bounded semantic inspection data from one coherent buffer state."
  @spec inspection_snapshot(GenServer.server(), non_neg_integer(), pos_integer()) ::
          InspectionSnapshot.t()
  def inspection_snapshot(server, viewport_start, viewport_count)
      when is_integer(viewport_start) and viewport_start >= 0 and is_integer(viewport_count) and
             viewport_count > 0 do
    GenServer.call(server, {:inspection_snapshot, viewport_start, viewport_count})
  end

  @doc "Returns one coherent inspection snapshot using the live or supplied window cursor."
  @spec inspection_snapshot(
          GenServer.server(),
          non_neg_integer(),
          pos_integer(),
          :live | Document.position()
        ) :: InspectionSnapshot.t()
  def inspection_snapshot(server, viewport_start, viewport_count, :live)
      when is_integer(viewport_start) and viewport_start >= 0 and is_integer(viewport_count) and
             viewport_count > 0 do
    GenServer.call(server, {:inspection_snapshot, viewport_start, viewport_count, :live})
  end

  def inspection_snapshot(server, viewport_start, viewport_count, {line, column} = cursor)
      when is_integer(viewport_start) and viewport_start >= 0 and is_integer(viewport_count) and
             viewport_count > 0 and is_integer(line) and line >= 0 and is_integer(column) and
             column >= 0 do
    GenServer.call(server, {:inspection_snapshot, viewport_start, viewport_count, cursor})
  end

  @doc "Returns a coherent content revision and cursor marker for semantic inspection freshness."
  @spec inspection_marker(GenServer.server()) :: {non_neg_integer(), Document.position()}
  def inspection_marker(server), do: GenServer.call(server, :inspection_marker)

  @doc """
  Returns the innermost embedded language at the start of line `line` of the current text, or `nil` when it lies in no injected region.

  The buffer keeps the injection ranges of its last parse and maps the position back through the edits since, so the answer follows the text even before the next parse arrives.
  """
  @spec language_at_line(GenServer.server(), non_neg_integer()) :: String.t() | nil
  def language_at_line(server, line) when is_integer(line) and line >= 0,
    do: GenServer.call(server, {:language_at_line, line})

  @doc "Returns the byte offset for the start of a given line."
  @spec byte_offset_for_line(GenServer.server(), non_neg_integer()) :: non_neg_integer()
  def byte_offset_for_line(server, line) when line >= 0 do
    GenServer.call(server, {:byte_offset_for_line, line})
  end

  @doc "Returns a range of lines from the buffer."
  @spec lines(GenServer.server(), non_neg_integer(), non_neg_integer()) :: [String.t()]
  def lines(server, start, count) when start >= 0 and count >= 0 do
    GenServer.call(server, {:lines, start, count})
  end

  @doc "Returns the separator to use when inserting a line at the given line."
  @spec line_separator_for_insert(GenServer.server(), non_neg_integer()) :: String.t()
  def line_separator_for_insert(server, line),
    do: GenServer.call(server, {:line_separator_for_insert, line})

  @doc "Fetches a sparse set of lines from one document state. Invalid indices raise in the caller."
  @spec lines_at(GenServer.server(), [non_neg_integer()]) :: %{non_neg_integer() => String.t()}
  def lines_at(server, line_numbers) when is_list(line_numbers) do
    unless Enum.all?(line_numbers, &(is_integer(&1) and &1 >= 0)) do
      raise ArgumentError, "expected non-negative integer line numbers"
    end

    GenServer.call(server, {:lines_at, line_numbers})
  end

  @doc "Returns the current cursor position."
  @spec cursor(GenServer.server()) :: Document.position()
  def cursor(server) do
    GenServer.call(server, :cursor)
  end

  @doc "Sets a local named mark at the current document cursor."
  @spec set_local_mark(GenServer.server(), String.t()) :: :ok
  def set_local_mark(server, name), do: GenServer.call(server, {:set_local_mark, name})

  @doc "Moves atomically to a local mark, reporting both ends of the jump."
  @spec jump_to_local_mark(GenServer.server(), String.t(), :line | :exact) ::
          {:ok, Document.position(), Document.position()} | :unset
  def jump_to_local_mark(server, name, kind),
    do: GenServer.call(server, {:jump_to_local_mark, name, kind})

  @spec start_line_traversal(GenServer.server(), ChangeLog.sequence(), [non_neg_integer()]) ::
          {:ok, reference()} | :stale
  def start_line_traversal(server, sequence, lines),
    do: GenServer.call(server, {:start_line_traversal, sequence, lines})

  @spec visit_next_line(GenServer.server(), reference()) :: :ok | :done
  def visit_next_line(server, traversal),
    do: GenServer.call(server, {:visit_next_line, traversal})

  @spec end_line_traversal(GenServer.server(), reference()) :: :ok
  def end_line_traversal(server, traversal),
    do: GenServer.cast(server, {:end_line_traversal, traversal})

  @doc "Returns the cursor and the change sequence it belongs to in one observation."
  @spec cursor_checkpoint(GenServer.server()) :: Cursor.checkpoint()
  def cursor_checkpoint(server), do: GenServer.call(server, :cursor_checkpoint)

  @doc "Returns one coherent cursor-local snapshot for completion and movement work."
  @spec cursor_context(GenServer.server()) :: CursorContext.t()
  def cursor_context(server) do
    GenServer.call(server, :cursor_context)
  end

  @doc """
  Moves the cursor left or right if the move is valid, performing the boundary
  check inside the buffer process. Returns `{:ok, new_position}` if the cursor
  moved, or `:at_boundary` if the cursor was already at the boundary.

  For `:left`, the boundary is column 0.
  For `:right`, the boundary is the last grapheme position on the current line.

  This avoids copying the entire `Document.t()` across the process boundary
  just to check whether the cursor is at a line boundary.
  """
  @spec move_if_possible(GenServer.server(), :left | :right) ::
          {:ok, Document.position()} | :at_boundary
  def move_if_possible(server, direction) when direction in [:left, :right] do
    GenServer.call(server, {:move_if_possible, direction})
  end

  @doc "Seeks and places the cursor while one buffer version owns both the text and review sites."
  @spec move_to_review_change(GenServer.server(), :next | :previous, pos_integer()) ::
          {:ok, Document.position()} | :at_boundary
  def move_to_review_change(server, direction, count)
      when direction in [:next, :previous] and is_integer(count) and count > 0 do
    GenServer.call(server, {:move_to_review_change, direction, count})
  end

  @doc "Reads the cursor and rank from the same review observation."
  @spec cursor_with_review_position(GenServer.server()) ::
          {Document.position(),
           {ReviewPosition.rank(), non_neg_integer(), pos_integer(), non_neg_integer()} | nil}
  def cursor_with_review_position(server),
    do: GenServer.call(server, :cursor_with_review_position)

  @doc "Moves only when the displayed text, review revision, and cursor still match."
  @spec move_to_presented_review_change(
          GenServer.server(),
          non_neg_integer(),
          pos_integer(),
          non_neg_integer()
        ) :: {:ok, Document.position()} | :at_boundary | :stale
  def move_to_presented_review_change(server, version, revision, point),
    do: GenServer.call(server, {:move_to_presented_review_change, version, revision, point})

  @doc "Resolves and acts on one pending change at the live cursor in the same buffer version."
  @spec review_text_object(GenServer.server(), :inner | :around, review_object_action()) ::
          review_object_result()
  def review_text_object(server, modifier, action) do
    GenServer.call(server, {:review_text_object, modifier, action})
  end

  @doc "Returns the total line count."
  @spec line_count(GenServer.server()) :: pos_integer()
  def line_count(server), do: GenServer.call(server, :line_count)

  @doc "Returns the last editable row and the content version observed with it."
  @spec text_row_extent(GenServer.server()) :: {non_neg_integer(), non_neg_integer()}
  def text_row_extent(server), do: GenServer.call(server, :text_row_extent)

  @doc "Returns the buffer content size in bytes (gap-buffer halves summed, O(1))."
  @spec content_byte_size(GenServer.server()) :: non_neg_integer()
  def content_byte_size(server), do: GenServer.call(server, :content_byte_size)

  @doc "Returns whether the buffer has unsaved changes."
  @spec dirty?(GenServer.server()) :: boolean()
  def dirty?(server), do: GenServer.call(server, :dirty?)

  @doc "Returns the buffer's mutation version counter (increments on every content change)."
  @spec version(GenServer.server()) :: non_neg_integer()
  def version(server), do: GenServer.call(server, :version)

  @doc "Marks the matching scratch revision saved without replacing text or undo history."
  @spec confirm_scratch_save(GenServer.server(), non_neg_integer()) :: :ok | :stale
  def confirm_scratch_save(server, version),
    do: GenServer.call(server, {:confirm_scratch_save, version})

  @doc "Returns a non-mutating sequence-qualified change query."
  @spec changes_since(GenServer.server(), Minga.Buffer.ChangeLog.sequence()) ::
          Minga.Buffer.ChangeLog.sequence_changes()
  def changes_since(server, sequence) do
    GenServer.call(server, {:changes_since, sequence})
  end

  @doc "Returns the atomic content version and monotonic change sequence."
  @spec sync_revision(GenServer.server()) ::
          {non_neg_integer(), Minga.Buffer.ChangeLog.sequence()}
  def sync_revision(server), do: GenServer.call(server, :sync_revision)

  @doc "Returns the exact file and snapshot identity, without copying the text."
  @spec file_sync_revision(GenServer.server()) :: Minga.Buffer.TextSnapshot.identity()
  def file_sync_revision(server), do: GenServer.call(server, :file_sync_revision)

  @typedoc "Reads the text of a line, without its line break, or returns `nil` past the last line."
  @type line_reader :: (non_neg_integer() -> String.t() | nil)

  @typedoc "Reads lines in the buffer process: receives the line count and a line reader, and returns what crosses back."
  @type lines_reader :: (non_neg_integer(), line_reader() -> term())

  @doc """
  Runs `fun` in the buffer process on the text at change sequence `sequence`, and sends the result to `reply_to` as `{:buffer_lines, tag, {:ok, result}}`, or `{:buffer_lines, tag, :stale}` without running `fun` when the buffer is at another sequence.

  `fun` receives the line count and a reader of each line. A caller that needs a few columns of many lines converts them here instead of copying the whole text into its own process, and does not wait for it: only the result crosses back, as a message. A change sequence never repeats, so a result names exactly one text; a change that left the text as it was still moves the sequence and makes the request stale. The reply is sent before any change the buffer publishes after it, so a subscriber to `:buffer_changed` receives it before the change that follows the text it describes. `fun` runs inside the buffer's process, so it must not raise or block.
  """
  @spec request_lines(
          GenServer.server(),
          Minga.Buffer.ChangeLog.sequence(),
          lines_reader(),
          pid(),
          term()
        ) :: :ok
  def request_lines(server, sequence, fun, reply_to, tag)
      when is_integer(sequence) and sequence >= 0 and is_function(fun, 2) and is_pid(reply_to) do
    send(server, {:request_lines, sequence, fun, reply_to, tag})
    :ok
  end

  @doc "Requests an atomic synchronization snapshot and replies asynchronously to `reply_to`."
  @spec request_sync_snapshot(
          GenServer.server(),
          :full | Minga.Buffer.ChangeLog.sequence(),
          pid(),
          reference()
        ) :: :ok
  def request_sync_snapshot(server, cursor, reply_to, token)
      when (cursor == :full or (is_integer(cursor) and cursor >= 0)) and is_pid(reply_to) and
             is_reference(token) do
    send(server, {:request_sync_snapshot, cursor, reply_to, token})
    :ok
  end

  @typedoc "A tree-sitter conceal: the bytes `start_byte` up to `end_byte` of the parsed text show as `replacement`, or not at all when it is empty."
  @type conceal :: %{
          start_byte: non_neg_integer(),
          end_byte: non_neg_integer(),
          replacement: String.t()
        }

  @typedoc """
  What the parser tells a buffer about its syntax, as plain data (`Syntax.parse()` names a parse):

    * `{:registered, generation}`: a new parser registration; the syntax starts over empty.
    * `{:result, parse, {:names, names}}`, `{:result, parse, {:line_spans, lines}}`, `{:result, parse, {:injections, ranges}}`, `{:result, parse, {:conceals, conceals}}`, `{:result, parse, {:folds, ranges}}`, `{:result, parse, :parse_complete}`: output of one parse. Line spans come first; a parse that sends no injection ranges, no conceals or no fold ranges has none.
    * `{:unavailable, generation}`: the parser turned the registration's syntax off.
    * `:parser_restarted`: a new parser program counts versions from 1 again.
    * `:unregistered`: the parser forgot the buffer.
  """
  @type syntax_delivery ::
          {:registered, reference()}
          | {:result, Syntax.parse(),
             {:names, [String.t()]}
             | {:line_spans, Minga.Language.Highlight.LineSpans.lines()}
             | {:injections, [Minga.Language.Highlight.InjectionRange.t()]}
             | {:conceals, [conceal()]}
             | {:folds, [Minga.Editing.Fold.Range.t()]}
             | :parse_complete}
          | {:unavailable, reference()}
          | :parser_restarted
          | :unregistered

  @doc """
  Delivers parser output for the buffer's syntax. The buffer decides what is current and publishes `:buffer_syntax_changed` when its syntax changes.

  Injection ranges stay with the buffer and publish nothing. Tree-sitter conceals go to the buffer's own `:ts_conceal` decorations, and a change to them publishes `:buffer_conceals_changed` so a frame shows it. Fold ranges are published with the syntax, but taking them publishes nothing at once: the parse's completion, which follows them, publishes them.

  One sender delivers in order, so a registration reaches the buffer before the results of the parse it schedules.
  """
  @spec deliver_syntax(GenServer.server(), syntax_delivery()) :: :ok
  def deliver_syntax(server, delivery) do
    send(server, {:deliver_syntax, delivery})
    :ok
  end

  @doc "Returns the buffer's accepted syntax, its records at the sequence they were parsed from."
  @spec syntax(GenServer.server()) :: Syntax.t()
  def syntax(server), do: GenServer.call(server, :syntax)

  @doc """
  Returns edit deltas accumulated since the given consumer's last read.

  Each consumer is identified by an atom (e.g., `:lsp`, `:highlight`).
  The buffer tracks a per-consumer cursor (sequence number). On each call,
  deltas since that cursor are returned and the cursor advances. The buffer
  trims deltas that all registered consumers have read. Returns `:reset_required`
  if older retained deltas were compacted before the consumer caught up.

  This avoids the data race where two consumers calling `consume_edit_deltas/1`
  would each miss the other's deltas.

  Deprecated: prefer consuming deltas from `BufferChangedEvent` payloads
  on the event bus. LSP SyncServer already accumulates deltas from events.
  HighlightSync still uses this during the migration period since it runs
  synchronously inside the Editor GenServer before the deferred broadcast fires.
  """
  @spec consume_edit_deltas(GenServer.server(), Minga.Buffer.ChangeLog.consumer()) ::
          edit_delta_update()
  def consume_edit_deltas(server, consumer_id) do
    GenServer.call(server, {:consume_edit_deltas, consumer_id})
  end

  @doc """
  Looks up a local buffer pid by its expanded file path via `Minga.Buffer.Registry`.

  Remote buffers are identified by their server and path in the remote owner, not by a local path.
  This lookup uses ETS and does not call a buffer.
  """
  @spec pid_for_path(String.t()) :: {:ok, pid()} | :not_found
  def pid_for_path(path) do
    abs_path = Path.expand(path)

    case Registry.lookup(Minga.Buffer.Registry, abs_path) do
      [{pid, _value}] -> live(pid)
      [] -> :not_found
    end
  end

  # The registry drops a buffer's entry a moment after the buffer exits, so a lookup right after a crash
  # can still name the dead process. A dead buffer is not a buffer for the path.
  @spec live(pid()) :: {:ok, pid()} | :not_found
  defp live(pid), do: if(Process.alive?(pid), do: {:ok, pid}, else: :not_found)

  @doc """
  Looks up the local buffer visiting the same file as `path` via `Minga.Buffer.FileRegistry`.

  Both the buffer's registered path and `path` are resolved through every symlink, so a buffer opened as `lib/link.ex` is found by the path of the file the link names, and the reverse. A path whose tail does not exist yet resolves its existing parent directories. When several buffers visit the same file, every caller selects the same one (the lowest pid). Returns `:not_found` if no buffer visits the file.

  A buffer whose path went through a symlink, or did not fully exist, when it registered is resolved again at lookup, so it follows a link that was retargeted or a dangling link whose target was created since. Each lookup resolves only those buffers; a buffer whose path was already its real path is matched by its registered key.
  """
  @spec pid_for_file(String.t()) :: {:ok, pid()} | :not_found
  def pid_for_file(path) do
    case Enum.filter(registered_file_pids(file_key(path), :_), &Process.alive?/1) do
      [] -> :not_found
      pids -> {:ok, Enum.min(pids)}
    end
  end

  @doc "Returns live disk-backed file buffers registered for a canonical local identity."
  @spec local_file_pids(String.t()) :: [pid()]
  def local_file_pids(identity) do
    identity
    |> registered_file_pids(:file)
    |> Enum.filter(&Process.alive?/1)
  end

  @opaque local_file_visit :: {key :: String.t(), indirect_path :: String.t() | nil}

  @doc "Checks the exact local backing file and captures its registry entry without changing it."
  @spec validate_local_file_navigation(GenServer.server(), String.t()) ::
          {:ok, String.t(), local_file_visit()} | {:error, :file_changed | :buffer_unavailable}
  def validate_local_file_navigation(server, identity) do
    GenServer.call(server, {:validate_local_file_navigation, identity})
  catch
    :exit, _reason -> {:error, :buffer_unavailable}
  end

  @doc "Checks the captured local visit in ETS without calling the buffer or the filesystem."
  @spec local_file_visit_current?(pid(), local_file_visit()) :: boolean()
  def local_file_visit_current?(buffer, {key, indirection}) do
    Process.alive?(buffer) and
      Enum.any?(
        Registry.match(Minga.Buffer.FileRegistry, key, {:file, indirection}),
        &match?({^buffer, _}, &1)
      )
  end

  @doc "Restores the accepted pane cursor if the buffer still has that backing file."
  @spec restore_local_file_navigation_cursor(pid(), String.t(), Document.position()) :: :ok
  def restore_local_file_navigation_cursor(buffer, backing_path, cursor) do
    send(buffer, {:restore_local_file_navigation_cursor, backing_path, cursor})
    :ok
  end

  @spec registered_file_pids(String.t(), BufState.buffer_type() | :_) :: [pid()]
  defp registered_file_pids(key, kind) do
    direct =
      Minga.Buffer.FileRegistry
      |> Registry.match(key, {kind, nil})
      |> Enum.map(&elem(&1, 0))

    direct ++ resolved_indirect_pids(key, kind)
  end

  @doc """
  Returns the identity of the file at `path`: the key `Minga.Buffer.FileRegistry` registers a buffer visiting it under.

  The path is resolved through every symlink, and a missing tail keeps its names under its resolved parent, so every spelling of one file has one identity. It reads the file system; compute it once, off the render path.
  """
  @spec file_identity(String.t()) :: String.t()
  def file_identity(path) when is_binary(path), do: file_key(path)

  @doc """
  Returns the identities `buffer` is registered under for its file, or `[]` for a buffer with no file.

  It reads `Minga.Buffer.FileRegistry` only, without calling the buffer or the file system, so it is cheap enough for render. Compare with `file_identity/1`.
  """
  @spec file_identities(pid()) :: [String.t()]
  def file_identities(buffer) when is_pid(buffer),
    do: Registry.keys(Minga.Buffer.FileRegistry, buffer)

  # Buffers registered through a symlink or a missing tail store their path
  # alongside their kind; the canonical key may have changed since registration.
  @spec resolved_indirect_pids(String.t(), BufState.buffer_type() | :_) :: [pid()]
  defp resolved_indirect_pids(key, kind) do
    Minga.Buffer.FileRegistry
    |> Registry.select([{{:_, :"$1", {kind, :"$2"}}, [{:is_binary, :"$2"}], [{{:"$1", :"$2"}}]}])
    |> Enum.flat_map(fn {pid, registered_path} ->
      if file_key(registered_path) == key, do: [pid], else: []
    end)
  end

  @doc "Returns the metadata needed to list this buffer, without reading its content."
  @spec listing_info(GenServer.server()) :: listing_info()
  def listing_info(server), do: GenServer.call(server, :listing_info)

  @doc "Returns the file path associated with this buffer, if any."
  @spec file_path(GenServer.server()) :: String.t() | nil
  def file_path(server) do
    GenServer.call(server, :file_path)
  end

  @doc "Returns the detected filetype atom for this buffer."
  @spec filetype(GenServer.server()) :: atom()
  def filetype(server) do
    GenServer.call(server, :filetype)
  end

  @doc """
  Returns the buffer-local face overrides map.

  Face overrides are `%{face_name => [attr: value, ...]}` pairs that
  are merged on top of the theme's face registry when rendering this
  buffer. Used for filetype-specific styling (e.g., Markdown uses a
  different default font) and buffer-local customization.
  """
  @spec face_overrides(GenServer.server()) :: %{String.t() => keyword()}
  def face_overrides(server) do
    GenServer.call(server, :face_overrides)
  end

  @doc """
  Sets a buffer-local face override.

  Merges the given attributes on top of the named face for this buffer
  only. Other buffers are unaffected. The override persists until
  cleared with `clear_face_override/2`.

  ## Examples

      Buffer.Process.remap_face(buf, "default", fg: 0x000000, bg: 0xFFFFFF)
      Buffer.Process.remap_face(buf, "comment", italic: false)
  """
  @spec remap_face(GenServer.server(), String.t(), keyword()) :: :ok
  def remap_face(server, face_name, attrs) when is_list(attrs) do
    GenServer.call(server, {:remap_face, face_name, attrs})
  end

  @doc """
  Clears a buffer-local face override, restoring the theme default.
  """
  @spec clear_face_override(GenServer.server(), String.t()) :: :ok
  def clear_face_override(server, face_name) do
    GenServer.call(server, {:clear_face_override, face_name})
  end

  @doc """
  Changes the buffer's filetype and re-seeds per-filetype options.

  The buffer content is not modified; only metadata (filetype, tab_width,
  indent_with, etc.) changes. The caller is responsible for triggering
  a highlight reparse after this call.
  """
  @spec set_filetype(GenServer.server(), atom()) :: :ok
  def set_filetype(server, filetype) do
    GenServer.call(server, {:set_filetype, filetype})
  end

  @doc "Returns the buffer name (e.g. `*Messages*`), or `nil` for file buffers."
  @spec buffer_name(GenServer.server()) :: String.t() | nil
  def buffer_name(server), do: GenServer.call(server, :buffer_name)

  @doc """
  Returns the display name for use in the status bar and modeline.

  For named buffers (e.g. `*Messages*`), returns the name directly with a
  `[RO]` suffix when read-only. For file buffers, returns `Path.basename(file_path)`
  with a `[RO]` suffix when read-only, or `"[no file]"` when no path is set.

  Single GenServer round-trip; prefer over combining `buffer_name/1`,
  `file_path/1`, and `read_only?/1` separately.
  """
  @spec display_name(GenServer.server()) :: String.t()
  def display_name(server) do
    GenServer.call(server, :display_name)
  end

  @doc "Returns whether the buffer is read-only."
  @spec read_only?(GenServer.server()) :: boolean()
  def read_only?(server) do
    GenServer.call(server, :read_only?)
  end

  @doc "Sets the read-only flag at runtime (e.g. when the backing volume unmounts)."
  @spec set_read_only(GenServer.server(), boolean()) :: :ok
  def set_read_only(server, read_only?) do
    GenServer.call(server, {:set_read_only, read_only?})
  end

  @doc "Returns the buffer storage backend."
  @spec storage(GenServer.server()) :: BufState.storage()
  def storage(server) do
    GenServer.call(server, :storage)
  end

  @doc "Returns whether the buffer is unlisted (hidden from buffer picker)."
  @spec unlisted?(GenServer.server()) :: boolean()
  def unlisted?(server) do
    GenServer.call(server, :unlisted?)
  end

  @doc "Returns whether the buffer is persistent (auto-recreated on kill)."
  @spec persistent?(GenServer.server()) :: boolean()
  def persistent?(server) do
    GenServer.call(server, :persistent?)
  end

  @doc "Returns the buffer's type (`:file`, `:nofile`, `:nowrite`, `:prompt`, `:terminal`)."
  @spec buffer_type(GenServer.server()) :: BufState.buffer_type()
  def buffer_type(server) do
    GenServer.call(server, :buffer_type)
  end

  # ── Buffer-local options ──

  @doc """
  Returns a buffer-local option value using the resolution chain:
  buffer-local → filetype override → global default.

  Buffer-local options take highest priority. If no local override
  exists, the filetype default from `Config.Options` is checked, then
  the global default. This gives each buffer its own isolated option
  state while inheriting sensible defaults.
  """
  @spec get_option(GenServer.server(), atom()) :: term()
  def get_option(server, name) when is_atom(name) do
    GenServer.call(server, {:get_option, name})
  end

  @doc """
  Sets a buffer-local option override. Only affects this buffer.

  The value is validated against the same type rules as
  `Config.Options.set/2`. Returns `{:ok, value}` on success or
  `{:error, reason}` if the value is invalid.
  """
  @spec set_option(GenServer.server(), atom(), term()) ::
          {:ok, term()} | {:error, String.t()}
  def set_option(server, name, value) do
    GenServer.call(server, {:set_option, name, value})
  end

  @doc """
  Returns all buffer option values currently cached on this buffer.
  """
  @spec local_options(GenServer.server()) :: %{atom() => term()}
  def local_options(server) do
    GenServer.call(server, :local_options)
  end

  @doc """
  Returns only options explicitly overridden on this buffer.
  """
  @spec local_option_overrides(GenServer.server()) :: %{atom() => term()}
  def local_option_overrides(server) do
    GenServer.call(server, :local_option_overrides)
  end

  @doc "Appends text to the end of the buffer, bypassing read-only. For programmatic writes."
  @spec append(GenServer.server(), String.t()) :: :ok
  def append(server, text) do
    GenServer.call(server, {:append, text})
  end

  @doc """
  Appends text at the end of the buffer, then trims the oldest lines
  to stay within `max_lines` and `max_bytes` limits.

  Bypasses read-only. The text lands at the end wherever the cursor is. A cursor at the end follows the new text; any other cursor stays on its line, shifted up by the trimmed lines, or moves to `{0, 0}` when its line is trimmed. Each call at capacity still rebuilds the retained line index, so its cost grows with the retained line count.

  Designed for bounded log buffers like `*Messages*`.
  """
  @spec bounded_append(GenServer.server(), String.t(), pos_integer(), pos_integer()) :: :ok
  def bounded_append(server, text, max_lines, max_bytes)
      when is_binary(text) and max_lines > 0 and max_bytes > 0 do
    GenServer.call(server, {:bounded_append, text, max_lines, max_bytes})
  end

  alias Minga.Buffer.RenderRevision
  alias Minga.Buffer.RenderSnapshot
  alias Minga.Buffer.RendererConsume
  alias Minga.Buffer.SyncSnapshot

  @doc "Returns bounded render metadata and only the requested lines."
  @spec render_snapshot(GenServer.server(), non_neg_integer(), non_neg_integer()) ::
          RenderSnapshot.t()
  def render_snapshot(server, first_line, count) when first_line >= 0 and count >= 0 do
    GenServer.call(server, {:render_snapshot, first_line, count})
  end

  @doc """
  Atomically consumes renderer changes and snapshots the line ranges they changed.

  `prior_affected_ranges` are ranges still pending from an earlier consume. Each changed range is read
  separately, so two edits far apart do not copy the lines between them.
  """
  @spec renderer_consume(GenServer.server(), [{non_neg_integer(), non_neg_integer()}]) ::
          RendererConsume.t()
  def renderer_consume(server, prior_affected_ranges \\ []) when is_list(prior_affected_ranges) do
    GenServer.call(server, {:renderer_consume, prior_affected_ranges})
  end

  @doc "Fetches only a requested line range when the buffer is still at `expected_version`."
  @spec render_lines(GenServer.server(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          {:ok, RenderSnapshot.t()} | :stale
  def render_lines(server, expected_version, first_line, count)
      when expected_version >= 0 and first_line >= 0 and count >= 0 do
    GenServer.call(server, {:render_lines, expected_version, first_line, count})
  end

  @doc "Fetches pending review regions for the requested source-line ranges without fetching text."
  @spec render_review_regions(
          GenServer.server(),
          RendererConsume.review_lease(),
          [RendererConsume.line_range()]
        ) :: {:ok, [RendererConsume.review_region()]} | :stale
  def render_review_regions(server, lease, ranges) when is_list(ranges) do
    GenServer.call(server, {:render_review_regions, lease, ranges})
  end

  @doc "Deletes the text between two positions (from_pos inclusive, to_pos exclusive), placing the cursor at the start of the range."
  @spec delete_range(GenServer.server(), Document.position(), Document.position()) :: :ok
  def delete_range(server, from_pos, to_pos) do
    GenServer.call(server, {:delete_range, from_pos, to_pos})
  end

  @doc "Resolves, captures, and applies a character-search operator in the buffer owner."
  @spec apply_char_operator(
          GenServer.server(),
          Char.direction(),
          String.t(),
          pos_integer(),
          Char.search_kind(),
          :delete | :change | :yank
        ) :: char_operator_result()
  def apply_char_operator(server, direction, char, count, kind, action) do
    GenServer.call(server, {:apply_char_operator, direction, char, count, kind, action})
  end

  @doc "Resolves and applies an exclusive line-origin operator in the buffer owner."
  @spec apply_line_origin_operator(
          GenServer.server(),
          Line.origin_motion(),
          :delete | :change | :yank
        ) ::
          char_operator_result()
  def apply_line_origin_operator(server, motion, action) do
    GenServer.call(server, {:apply_line_origin_operator, motion, action})
  end

  @doc "Resolves and applies an around-word operator against the current document."
  @spec apply_around_word_operator(
          GenServer.server(),
          pos_integer(),
          :delete | :change | :yank,
          Minga.Core.WidthOracle.t()
        ) ::
          around_word_operator_result()
  def apply_around_word_operator(server, count, action, oracle) do
    GenServer.call(server, {:apply_around_word_operator, count, action, oracle})
  end

  @doc "Resolves and operates on the addressed file lines using the buffer's current document."
  @spec apply_file_jump_operator(
          GenServer.server(),
          Operation.file_jump_motion(),
          :delete | :change | :yank,
          Minga.Core.WidthOracle.t()
        ) :: file_jump_operator_result()
  def apply_file_jump_operator(server, motion, action, oracle) do
    GenServer.call(server, {:apply_file_jump_operator, motion, action, oracle})
  end

  @doc "Finds a character-search line target and captures the checked edit identity and text."
  @spec capture_char_line_target(
          GenServer.server(),
          Char.direction(),
          String.t(),
          pos_integer(),
          Char.search_kind()
        ) ::
          {:ok, char_line_target(), Document.position(), String.t()}
          | :no_motion
          | {:error, :read_only}
  def capture_char_line_target(server, direction, char, count, kind) do
    GenServer.call(server, {:capture_char_line_target, direction, char, count, kind})
  end

  @doc "Applies the complete line edit only if its captured document and caret remain current."
  @spec commit_char_line_edit(GenServer.server(), char_line_target(), char_line_edit()) ::
          :ok | {:error, :stale | :read_only | :invalid_range}
  def commit_char_line_edit(server, target, edit) do
    GenServer.call(server, {:commit_char_line_edit, target, edit})
  end

  @doc """
  Returns the text in the range [start_pos, end_pos] inclusive.
  Positions are sorted automatically.
  """
  @spec text_between_inclusive(GenServer.server(), Document.position(), Document.position()) ::
          String.t()
  def text_between_inclusive(server, start_pos, end_pos) do
    GenServer.call(server, {:text_between_inclusive, start_pos, end_pos})
  end

  @doc """
  Returns the grapheme count in the range [start_pos, end_pos] inclusive.
  Positions are sorted automatically.
  """
  @spec content_range_length(GenServer.server(), Document.position(), Document.position()) ::
          non_neg_integer()
  def content_range_length(server, start_pos, end_pos) do
    GenServer.call(server, {:content_range_length, start_pos, end_pos})
  end

  @doc """
  Returns the joined text of lines [start_line, end_line] inclusive (no trailing newline).
  """
  @spec content_on_lines(GenServer.server(), non_neg_integer(), non_neg_integer()) :: String.t()
  def content_on_lines(server, start_line, end_line)
      when start_line >= 0 and end_line >= 0 do
    GenServer.call(server, {:content_on_lines, start_line, end_line})
  end

  @doc "Returns logical rows for a linewise register, each followed by LF."
  @spec linewise_register_text(GenServer.server(), non_neg_integer(), non_neg_integer()) ::
          String.t()
  def linewise_register_text(server, start_line, end_line)
      when start_line >= 0 and end_line >= 0 do
    GenServer.call(server, {:linewise_register_text, start_line, end_line})
  end

  @doc "Returns a byte-bounded line range, total lines, and mutation version atomically."
  @spec content_on_lines_with_version(
          GenServer.server(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {String.t(), non_neg_integer(), pos_integer(), non_neg_integer(), boolean()}
  def content_on_lines_with_version(server, start_line, line_count, max_bytes)
      when start_line >= 0 and line_count >= 0 and max_bytes >= 0 do
    GenServer.call(
      server,
      {:content_on_lines_with_version, start_line, line_count, max_bytes}
    )
  end

  @doc "Returns the content and cursor position in a single GenServer call."
  @spec content_and_cursor(GenServer.server()) :: {String.t(), Document.position()}
  def content_and_cursor(server) do
    GenServer.call(server, :content_and_cursor)
  end

  @doc "Clears all content on the given line. Returns `{:ok, yanked_text}`."
  @spec clear_line(GenServer.server(), non_neg_integer()) :: {:ok, String.t()}
  def clear_line(server, line) when line >= 0 do
    GenServer.call(server, {:clear_line, line})
  end

  @doc "Clears selected lines as one edit and returns their linewise register text."
  @spec change_lines(GenServer.server(), non_neg_integer(), non_neg_integer()) ::
          {:ok, String.t()} | {:error, :read_only}
  def change_lines(server, first_line, last_line) when first_line >= 0 and last_line >= 0 do
    GenServer.call(server, {:change_lines, first_line, last_line})
  end

  @doc """
  Undoes your most recent edit group. Minga's edits are never undone this way.

  Returns `{:blocked, {:overlaps, minga_group}}`, with content and history unchanged, when a later Minga step rewrote text the group wrote or removed. Returns an error, with content and history unchanged, when the group no longer applies.
  """
  @spec undo(GenServer.server()) ::
          :ok | UndoHistory.blocked() | {:error, history_error()}
  def undo(server) do
    GenServer.call(server, :undo)
  end

  @doc "Redoes your most recently undone edit group. Returns the same outcomes as `undo/1`."
  @spec redo(GenServer.server()) ::
          :ok | UndoHistory.blocked() | {:error, history_error()}
  def redo(server) do
    GenServer.call(server, :redo)
  end

  @doc "Runs your undo or redo and, if blocked, prepares review of the blocker in the same revision."
  @spec move_history(GenServer.server(), :undo | :redo) ::
          :ok | blocked_review() | {:error, history_error()}
  def move_history(server, operation) when operation in [:undo, :redo] do
    GenServer.call(server, {:move_history, operation})
  end

  @doc """
  Reverts every remaining step of the Minga task that edited this buffer most recently, keeping your edits. Returns how many steps it reverted.

  When a task that started later rewrote that task's text, it reverts the newer task first; tasks that edited inside each other's changes revert together. *Messages* names the tasks it reverted. When your own edit inside a task's change keeps every such task from being reverted exactly, it changes nothing, returns `{:blocked, {:overlaps, :you}}`, and *Messages* names the file, the task, and the line of your edit. See `Minga.Buffer.UndoHistory.next_reject/1`.
  """
  @spec undo_agent_session(GenServer.server()) ::
          {:ok, non_neg_integer()}
          | :empty
          | UndoHistory.blocked()
          | {:error, history_error()}
  def undo_agent_session(server) do
    GenServer.call(server, :undo_agent_session)
  end

  @doc """
  Reverts every remaining step of `task` in this buffer the way `undo_agent_session/1` reverts the latest task, whichever task edited the buffer last. `SPC a u` calls it in each file the task edited.

  In a file buffer with nothing unsaved, the reverted text is written to the file in the same order as a Minga edit (ADR-0012, decisions 6 and 7), and so is every other reject. Returns `:empty` when the task has nothing left here.
  """
  @spec undo_agent_session(GenServer.server(), UndoHistory.task()) ::
          {:ok, non_neg_integer()}
          | :empty
          | UndoHistory.blocked()
          | {:error, history_error() | term()}
  def undo_agent_session(server, {:minga, _task} = task) do
    GenServer.call(server, {:undo_agent_session, task}, :infinity)
  end

  @doc "The Minga tasks whose changes a prepared review target covers. Rejecting them drops those tasks' parked edits first."
  @spec review_target_tasks(review_target()) :: [Author.id()]
  def review_target_tasks({_owner, target}) do
    for {:minga, id} when is_binary(id) <- UndoHistory.review_target_tasks(target), do: id
  end

  @doc "Names the selected scope and exact unit count, and returns one single-buffer decision target."
  @spec prepare_review(GenServer.server(), review_selection()) ::
          {:ok, review_target(), UndoHistory.review_scope(), pos_integer()}
          | :empty
          | {:error, review_selection_error()}
  def prepare_review(server, selection) do
    GenServer.call(server, {:prepare_review, selection, :target_only})
  end

  @doc "Captures pending task units, identity and dirty state in one Buffer observation."
  @spec prepare_task_reject(GenServer.server(), :latest | {:task, UndoHistory.task()}, boolean()) ::
          {:ok, task_reject_offer(), UndoHistory.task(), pos_integer()} | :empty
  def prepare_task_reject(server, selection, durable? \\ false),
    do: GenServer.call(server, {:prepare_task_reject, selection, durable?})

  @doc "Checks a live Reject offer without reselecting or changing the buffer."
  @spec task_reject_current?(GenServer.server(), task_reject_offer()) :: boolean()
  def task_reject_current?(server, offer),
    do: GenServer.call(server, {:task_reject_current?, offer})

  @doc "Saves the checked version and returns an offer for only the original units."
  @spec save_task_reject(GenServer.server(), non_neg_integer(), task_reject_offer(), keyword()) ::
          {:ok, task_reject_offer()} | {:error, term()}
  def save_task_reject(server, version, offer, opts),
    do: GenServer.call(server, {:save_task_reject, version, offer, opts}, @file_io_call_timeout)

  @doc "Rejects the offered units without authorizing edits after observation."
  @spec reject_task_offer(GenServer.server(), task_reject_offer()) ::
          {:ok, nonempty_list(UndoHistory.rejected_unit())}
          | UndoHistory.blocked()
          | {:error, term()}
  def reject_task_offer(server, offer),
    do: GenServer.call(server, {:reject_task_offer, offer}, @file_io_call_timeout)

  @doc "Prepares a decision with its source extent and the visible ribbon count for a visual selection."
  @spec prepare_review_with_extent(GenServer.server(), review_selection()) ::
          {:ok, review_target(), UndoHistory.review_scope(), pos_integer(), ReviewRibbon.extent()}
          | :empty
          | {:error, review_selection_error()}
  def prepare_review_with_extent(server, selection),
    do: GenServer.call(server, {:prepare_review, selection, :with_extent})

  @doc "Keeps the prepared units, or rejects all of them without dropping other history."
  @spec decide_review(
          GenServer.server(),
          review_target(),
          :keep | :reject | :reject_preserving_cursor
        ) ::
          :ok
          | {:ok, nonempty_list(UndoHistory.rejected_unit())}
          | UndoHistory.blocked()
          | {:error, review_error()}
  def decide_review(server, target, :keep),
    do: GenServer.call(server, {:decide_review, target, :keep}, :infinity)

  def decide_review(server, target, reject) when reject in [:reject, :reject_preserving_cursor],
    do: GenServer.call(server, {:decide_review, target, reject})

  @doc "Compares the exact offered unit's before and after text without mutating the buffer."
  @spec preview_review(GenServer.server(), review_target()) ::
          {:ok, String.t(), String.t()} | UndoHistory.blocked() | {:error, review_error()}
  def preview_review(server, target), do: GenServer.call(server, {:preview_review, target})

  @doc "Returns source-anchored hunks and their captured document version for an exact offer."
  @spec review_source_hunks(GenServer.server(), review_target()) :: review_source_result()
  def review_source_hunks(server, target),
    do: GenServer.call(server, {:review_source_hunks, target})

  @doc "Checks that a preview's exact history and document version are still current."
  @spec review_offer_current(GenServer.server(), non_neg_integer(), review_target()) ::
          :ok | :stale
  def review_offer_current(server, version, target),
    do: GenServer.call(server, {:review_offer_current, version, target})

  @doc "Matches a buffer-owned review offer to the history observed in a render snapshot."
  @spec review_offer_observed?(review_target(), pid(), RenderSnapshot.t()) :: boolean()
  def review_offer_observed?({buffer, {revision, _}}, buffer, %RenderSnapshot{
        review_revision: revision
      }),
      do: true

  def review_offer_observed?(_target, _buffer, %RenderSnapshot{}), do: false

  @doc "Moves to the current position of the same pending task unit, not its old coordinates."
  @spec move_to_review_unit(GenServer.server(), UndoHistory.review_location()) ::
          {:ok, Document.position()} | :unavailable
  def move_to_review_unit(server, unit), do: GenServer.call(server, {:move_to_review_unit, unit})

  @doc "Checks local backing and places the live review unit before the call deadline."
  @spec move_to_local_review_unit(
          GenServer.server(),
          UndoHistory.review_location(),
          String.t(),
          timeout()
        ) ::
          {:ok, Document.position()}
          | {:error, :review_source_unavailable | :review_source_timeout}
  def move_to_local_review_unit(server, unit, path, timeout) do
    deadline =
      if timeout == :infinity, do: :infinity, else: System.monotonic_time(:millisecond) + timeout

    GenServer.call(server, {:move_to_local_review_unit, unit, path, deadline}, timeout)
  catch
    :exit, {:timeout, _call} -> {:error, :review_source_timeout}
    :exit, _reason -> {:error, :review_source_unavailable}
  end

  @doc "Requests Keep without blocking the caller on a Git read or checkpoint."
  @spec request_keep(GenServer.server(), review_target()) :: :gen_server.request_id()
  def request_keep(server, target),
    do: :gen_server.send_request(server, {:decide_review, target, :keep})

  @doc "Requests Keep with an OTP request collection and caller-owned correlation label."
  @spec request_keep(
          GenServer.server(),
          review_target(),
          term(),
          :gen_server.request_id_collection()
        ) :: :gen_server.request_id_collection()
  def request_keep(server, target, label, requests) do
    :gen_server.send_request(server, {:decide_review, target, :keep}, label, requests)
  end

  @doc "Reapplies a previously rejected unit if its original anchors still permit exact restoration."
  @spec restore_review(GenServer.server(), UndoHistory.rejected_unit()) ::
          :ok | UndoHistory.blocked() | {:error, review_error()}
  def restore_review(server, receipt) do
    GenServer.call(server, {:restore_review, receipt})
  end

  @doc """
  Returns who wrote the byte at `position`: `:you`, Minga in a task (`{:minga, task_id}`), Minga without a task (`{:minga, :untasked}`), or `:unattributed` for text that predates tracking.

  The column is a byte offset in the line, and a line's newline counts as its last byte. Returns `nil` for a position past the end of its line or of the buffer.
  """
  @spec author_at(GenServer.server(), Document.position()) :: Provenance.author() | nil
  def author_at(server, {line, column} = position) when line >= 0 and column >= 0 do
    GenServer.call(server, {:author_at, position})
  end

  @doc "Reads the actual Minga writer of a document byte at the requested version."
  @spec attribution_at(GenServer.server(), Document.position(), non_neg_integer()) ::
          Provenance.attribution() | nil
  def attribution_at(server, {line, column} = position, version) when line >= 0 and column >= 0 do
    GenServer.call(server, {:attribution_at, position, version})
  end

  @doc """
  Returns the authors of each line from `first_line`, at most `count` lines, in line order.

  Each line lists the distinct authors of its bytes, including its newline, in the order they first appear. Costs O(log n + k) for n authorship runs and k runs in the lines.
  """
  @spec line_authors(GenServer.server(), non_neg_integer(), non_neg_integer()) ::
          [[Provenance.author()]]
  def line_authors(server, first_line, count) when first_line >= 0 and count >= 0 do
    GenServer.call(server, {:line_authors, first_line, count})
  end

  @doc "Returns the remaining Minga steps of task `task_id` in this buffer, oldest first, with the ranges each touched as `{start, end}` positions."
  @spec minga_changes(GenServer.server(), Author.id()) :: [
          {Author.key(), [{Document.position(), Document.position()}]}
        ]
  def minga_changes(server, task_id) when is_binary(task_id) do
    GenServer.call(server, {:minga_changes, task_id})
  end

  @doc "Reads individual and aggregate review offers with positions from one buffer observation."
  @spec task_review_entries(GenServer.server(), Author.id()) :: task_review_offer()
  def task_review_entries(server, task_id) when is_binary(task_id) do
    GenServer.call(server, {:task_review_entries, task_id})
  end

  @doc "Returns the edit source of the most recent undo entry, or `nil` if the undo stack is empty."
  @spec last_undo_source(GenServer.server()) :: Minga.Buffer.State.edit_source() | nil
  def last_undo_source(server) do
    GenServer.call(server, :last_undo_source)
  end

  @doc "Returns the edit source of the most recent redo entry, or `nil` if the redo stack is empty."
  @spec last_redo_source(GenServer.server()) :: Minga.Buffer.State.edit_source() | nil
  def last_redo_source(server) do
    GenServer.call(server, :last_redo_source)
  end

  @doc """
  Resets the undo coalescing timer so the next mutation starts a fresh
  undo entry. Call this at undo boundaries like mode transitions (e.g.,
  leaving insert mode).
  """
  @spec break_undo_coalescing(GenServer.server()) :: :ok
  def break_undo_coalescing(server) do
    GenServer.call(server, :break_undo_coalescing)
  end

  @doc "Deletes lines [start_line, end_line] inclusive. Cursor lands at the first remaining line."
  @spec delete_lines(GenServer.server(), non_neg_integer(), non_neg_integer()) :: :ok
  def delete_lines(server, start_line, end_line) when start_line >= 0 and end_line >= 0 do
    GenServer.call(server, {:delete_lines, start_line, end_line})
  end

  @doc """
  Returns the underlying `Document.t()` struct for pure computation.

  Use this to batch multiple reads into a single GenServer call. Perform
  all calculations on the returned struct, then apply the result with
  `move_to/2` (cursor-only changes) or `commit_snapshot/2` (content changes).
  """
  @spec snapshot(GenServer.server()) :: Document.t()
  def snapshot(server) do
    GenServer.call(server, :snapshot)
  end

  @doc "Captures the indexed document and its version in one buffer turn."
  @spec snapshot_with_version(GenServer.server()) :: {Document.t(), non_neg_integer()}
  def snapshot_with_version(server), do: GenServer.call(server, :snapshot_with_version)

  @doc """
  Replaces the internal gap buffer with a new one, pushing the old buffer
  onto the undo stack and marking the buffer dirty.

  Use this after performing a batch of pure `Document` operations on a
  snapshot. Only call this when content has actually changed; for cursor-only
  changes use `move_to/2` instead.
  """
  @spec commit_snapshot(GenServer.server(), Document.t()) :: :ok
  def commit_snapshot(server, %Document{} = new_buf) do
    GenServer.call(server, {:commit_snapshot, new_buf})
  end

  # ── Decoration API ──

  @doc """
  Adds a highlight range decoration to the buffer.

  Returns the decoration ID (a reference) for later removal.
  See `Minga.Core.Decorations.add_highlight/4` for options.
  """
  @spec add_highlight(
          GenServer.server(),
          Decorations.highlight_range_pos(),
          Decorations.highlight_range_pos(),
          keyword()
        ) :: reference()
  def add_highlight(server, start_pos, end_pos, opts) do
    GenServer.call(server, {:add_highlight, start_pos, end_pos, opts})
  end

  @doc "Removes a highlight range by ID."
  @spec remove_highlight(GenServer.server(), reference()) :: :ok
  def remove_highlight(server, id) do
    GenServer.call(server, {:remove_highlight, id})
  end

  @doc "Removes all highlight ranges in a group."
  @spec remove_highlight_group(GenServer.server(), atom()) :: :ok
  def remove_highlight_group(server, group) do
    GenServer.call(server, {:remove_highlight_group, group})
  end

  @doc "Removes every conceal range in a group atomically."
  @spec remove_conceal_group(GenServer.server(), atom()) :: :ok
  def remove_conceal_group(server, group) when is_atom(group) do
    GenServer.call(server, {:remove_conceal_group, group})
  end

  @doc """
  Executes a batch of decoration operations. The function receives and
  returns a `Decorations` struct. All operations are applied with a
  single tree rebuild.
  """
  @spec batch_decorations(GenServer.server(), (Decorations.t() -> Decorations.t())) :: :ok
  def batch_decorations(server, fun) when is_function(fun, 1) do
    GenServer.call(server, {:batch_decorations, fun})
  end

  @doc "Opens the shared decoration folds at the given buffer line."
  @spec open_decoration_folds_at(GenServer.server(), non_neg_integer()) :: :ok
  def open_decoration_folds_at(server, line) when is_integer(line) and line >= 0 do
    GenServer.call(server, {:open_decoration_folds_at, line})
  end

  @doc """
  Atomically replaces buffer content and rebuilds decorations in a single GenServer call.

  The `decoration_fn` receives a fresh `Decorations.new()` and returns
  the new decorations. Optional `cursor` clamps the cursor position.
  This prevents a render frame from seeing new content with zero decorations.
  """
  @spec replace_content_with_decorations(
          GenServer.server(),
          String.t(),
          (Decorations.t() -> Decorations.t()),
          keyword()
        ) :: :ok
  def replace_content_with_decorations(server, content, decoration_fn, opts \\ [])
      when is_function(decoration_fn, 1) do
    GenServer.call(server, {:replace_content_with_decorations, content, decoration_fn, opts})
  end

  @doc """
  Adds a virtual text decoration to the buffer.

  Returns the decoration ID (a reference) for later removal.
  See `Minga.Core.Decorations.add_virtual_text/3` for options.
  """
  @spec add_virtual_text(GenServer.server(), Decorations.highlight_range_pos(), keyword()) ::
          reference()
  def add_virtual_text(server, anchor, opts) do
    GenServer.call(server, {:add_virtual_text, anchor, opts})
  end

  @doc "Removes a virtual text decoration by ID."
  @spec remove_virtual_text(GenServer.server(), reference()) :: :ok
  def remove_virtual_text(server, id) do
    GenServer.call(server, {:remove_virtual_text, id})
  end

  @doc """
  Adds a block decoration to the buffer.

  Returns the decoration ID for later removal.
  See `Minga.Core.Decorations.add_block_decoration/3` for options.
  """
  @spec add_block_decoration(GenServer.server(), non_neg_integer(), keyword()) :: reference()
  def add_block_decoration(server, anchor_line, opts) do
    GenServer.call(server, {:add_block_decoration, anchor_line, opts})
  end

  @doc "Removes a block decoration by ID."
  @spec remove_block_decoration(GenServer.server(), reference()) :: :ok
  def remove_block_decoration(server, id) do
    GenServer.call(server, {:remove_block_decoration, id})
  end

  @doc "Returns the decorations struct for read-only access (e.g., by the render pipeline)."
  @spec decorations(GenServer.server()) :: Decorations.t()
  def decorations(server) do
    GenServer.call(server, :decorations)
  end

  @doc "Returns the decorations version for cheap change detection."
  @spec decorations_version(GenServer.server()) :: non_neg_integer()
  def decorations_version(server) do
    GenServer.call(server, :decorations_version)
  end

  # ── Server Callbacks ──

  # Runs one compaction slice examines at most, measured to keep a slice near 10 ms; see `UndoHistory.compact_slice/2`.
  @compaction_slice_runs 500

  @impl true
  @spec init(keyword()) :: {:ok, state(), {:continue, :take_kept_swap}} | {:stop, term()}
  def init(opts) do
    # Tune GC for buffer processes: they churn binaries during edits and
    # content queries. Frequent full sweeps prevent binary ref buildup;
    # larger initial heap reduces grow-and-GC cycles for large files.
    Process.flag(:fullsweep_after, 20)
    Process.flag(:min_heap_size, 4096)

    file_path = Keyword.get(opts, :file_path)
    storage = Keyword.get(opts, :storage, :local)

    case with_path_admission(storage, file_path, fn ->
           init_admitted(opts, storage, file_path)
         end) do
      {:error, reason} -> {:stop, reason}
      result -> result
    end
  end

  @spec init_admitted(keyword(), BufState.storage(), String.t() | nil) ::
          {:ok, state(), {:continue, :take_kept_swap}} | {:stop, term()}
  defp init_admitted(opts, storage, file_path) do
    policy = Keyword.get(opts, :open_policy, :allow_duplicate)

    case existing_open_owner(storage, file_path, policy) do
      {:ok, pid} -> {:stop, {:already_open, pid}}
      :not_found -> init_content(opts, storage, file_path)
    end
  end

  @spec init_content(keyword(), BufState.storage(), String.t() | nil) ::
          {:ok, state(), {:continue, :take_kept_swap}} | {:stop, term()}
  defp init_content(opts, storage, file_path) do
    initial_content = Keyword.get(opts, :content, "")
    allow_missing? = Keyword.get(opts, :allow_missing, true)

    case Persistence.load_content(storage, file_path, initial_content, allow_missing?) do
      {:ok, text, path, {mtime, size}} ->
        filetype =
          case Keyword.get(opts, :filetype) do
            nil ->
              first_line = text |> String.split("\n", parts: 2) |> List.first("")
              Language.detect_filetype_from_content(path, first_line)

            ft when is_atom(ft) ->
              ft
          end

        buffer_type = Keyword.get(opts, :buffer_type, :file)

        # :nofile buffers are implicitly read-only unless explicitly overridden
        read_only =
          case {buffer_type, Keyword.get(opts, :read_only)} do
            {:nofile, nil} -> true
            {:nofile, explicit} -> explicit
            {_, nil} -> false
            {_, explicit} -> explicit
          end

        options_server = normalize_options_server(Keyword.get(opts, :options_server))

        document = Document.new(text)

        state = %BufState{
          document: document,
          undo_history: UndoHistory.new(document, history_options(opts)),
          render_revision: RenderRevision.new(),
          file_path: path,
          filetype: filetype,
          options_server: options_server,
          storage: storage,
          local_persistence: LocalPersistence.new(opts, SystemFileSystem),
          buffer_type: buffer_type,
          keep_observer: Keyword.get(opts, :keep_observer, &GitEvidence.capture/2),
          kept_proof_observer: Keyword.get(opts, :kept_proof_observer, &GitEvidence.prove/3),
          save_state: BufState.loaded_save_state(path, {mtime, size}, text),
          name: Keyword.get(opts, :buffer_name),
          read_only: read_only,
          unlisted: Keyword.get(opts, :unlisted, false),
          persistent: Keyword.get(opts, :persistent, false),
          conflict_index: ConflictIndex.new(document),
          options: seed_options(options_server, filetype),
          explicit_options: MapSet.new(),
          swap: opts |> swap_options(storage) |> SwapState.new(),
          leases: initial_leases(Keyword.get(opts, :minga_lease)),
          events_registry: Keyword.get(opts, :events_registry, Minga.Events.default_registry())
        }

        register_path(storage, buffer_type, path, state.swap.directory)
        {:ok, state, {:continue, :take_kept_swap}}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  # Runs before the buffer answers its first call, so whoever opened it sees the kept text.
  @impl true
  @spec handle_continue(
          :take_kept_swap | :retry_minga_waits | :close_unheld_minga_buffer,
          state()
        ) :: {:noreply, state()} | {:stop, {:shutdown, :lease_ended}, state()}
  def handle_continue(:take_kept_swap, state),
    do: {:noreply, state |> take_kept_swap() |> reconcile_kept()}

  # After a save, before any other message: the call that saved has its answer, then Minga's waiting edits run.
  # A Minga-only buffer that could not close when its last lease ended closes once its waits drain and it is clean.
  def handle_continue(:retry_minga_waits, state),
    do: state |> retry_minga_waits() |> close_unheld_minga_buffer()

  def handle_continue(:close_unheld_minga_buffer, state), do: close_unheld_minga_buffer(state)

  @impl true
  @spec handle_call(term(), GenServer.from(), state()) ::
          {:reply, term(), state()}
          | {:reply, term(), state(),
             {:continue, :retry_minga_waits | :close_unheld_minga_buffer}}
          | {:noreply, state()}
  def handle_call({:open, file_path}, _from, state) do
    admitted_reply(state, file_path, fn ->
      with :ok <- open_destination_available(state, file_path) do
        open_file_reply(state, file_path)
      end
    end)
  end

  def handle_call({:insert_text, _text, _source}, _from, %{read_only: true} = state) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:insert_text, text, source}, _from, state) do
    result = Operation.insert_at_cursor(state.document, text)
    {:reply, :ok, record_operation(state, result, source)}
  end

  def handle_call({:insert_lines_above, _lines}, _from, %{read_only: true} = state),
    do: {:reply, {:error, :read_only}, state}

  def handle_call({:insert_lines_above, lines}, _from, state) do
    {line, _} = Document.cursor(state.document)
    start = {line, 0}
    original = Cursor.place(state.document, start)
    {:edited, inserted, delta} = Operation.insert_at_cursor(original, lines)

    result = {:edited, Cursor.place(inserted, start), EditDelta.mark_whole_line_splice(delta)}

    {:reply, :ok, record_operation(%{state | document: original}, result, EditSource.user())}
  end

  def handle_call({:insert_lines_below, _lines}, _from, %{read_only: true} = state),
    do: {:reply, {:error, :read_only}, state}

  def handle_call({:insert_lines_below, lines}, _from, state) do
    {line, _} = Document.cursor(state.document)
    end_col = byte_size(Lines.fetch(state.document, line))
    original = Cursor.place(state.document, {line, end_col})
    {:edited, inserted, delta} = Operation.insert_at_cursor(original, lines)
    {new_line, _} = delta.new_end_position
    delta = %{delta | line_splice: {line + 1, 0, new_line - line}}
    result = {:edited, Cursor.place(inserted, {line + 1, 0}), delta}

    {:reply, :ok, record_operation(%{state | document: original}, result, EditSource.user())}
  end

  def handle_call(
        {:insert_file_lines_if_current, _checkpoint, _text},
        _from,
        %{read_only: true} = state
      ),
      do: {:reply, {:error, :read_only}, state}

  def handle_call({:insert_file_lines_if_current, checkpoint, text}, _from, state) do
    current = {Document.cursor(state.document), ChangeLog.sequence(state.change_log)}

    if checkpoint == current do
      case Operation.insert_file_lines_below(state.document, text) do
        :unchanged ->
          {:reply, :ok, state}

        {:edited, doc, delta} ->
          source = EditSource.user()

          new_state =
            apply_operation(
              state,
              {:delta, doc, delta},
              source,
              {:force_delta, EditSource.to_undo_source(source), :record_delta}
            )

          {:reply, :ok, new_state}

        {:error, :invalid_range} = error ->
          {:reply, error, state}
      end
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle_call(
        {:apply_edit, _from_pos, _to_pos, _text, _source},
        _from,
        %{read_only: true} = state
      ) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:apply_edit, from_pos, to_pos, new_text, source}, _from, state) do
    case Operation.replace_range(state.document, from_pos, to_pos, new_text) do
      {:error, _reason} = error -> {:reply, error, state}
      result -> {:reply, :ok, record_operation(state, result, source)}
    end
  end

  def handle_call({:overwrite_at_cursor, _text}, _from, %{read_only: true} = state),
    do: {:reply, {:error, :read_only}, state}

  def handle_call({:overwrite_at_cursor, text}, _from, state) do
    before = current_overwrite_marker(state)
    {receipt, result} = Operation.overwrite_at_cursor(state.document, text)
    new_state = record_operation(state, result, EditSource.user())
    {:reply, {:ok, before, current_overwrite_marker(new_state), receipt}, new_state}
  end

  def handle_call({:restore_overwrite, _marker, _receipt}, _from, %{read_only: true} = state),
    do: {:reply, {:error, :read_only}, state}

  def handle_call({:restore_overwrite, marker, receipt}, _from, state) do
    if current_overwrite_marker(state) == marker do
      case Operation.restore_overwrite(state.document, receipt) do
        {:edited, _doc, _delta} = result ->
          new_state = record_operation(state, result, EditSource.user())
          {:reply, {:ok, current_overwrite_marker(new_state)}, new_state}

        {:error, _reason} = error ->
          {:reply, error, state}
      end
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle_call(
        {:replace_lines, _start_line, _end_line, _text, _source},
        _from,
        %{read_only: true} = state
      ) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:replace_lines, start_line, end_line, new_text, source}, _from, state) do
    result = Operation.replace_lines(state.document, start_line, end_line, new_text)
    {:reply, :ok, record_operation(state, result, source)}
  end

  def handle_call(
        {:replace_byte_range_if_version, _version, _position, _length, _text, _source},
        _from,
        %{read_only: true} = state
      ) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call(
        {:replace_byte_range_if_version, expected_version, position, length, text, source},
        _from,
        state
      ) do
    if BufState.version(state) == expected_version do
      case Operation.replace_byte_range(state.document, position, length, text) do
        :unchanged ->
          {:reply, {:ok, expected_version}, state}

        {:edited, new_doc, delta} ->
          undo_source = EditSource.to_undo_source(source)

          new_state =
            apply_operation(
              state,
              {:delta, new_doc, delta},
              source,
              {:force_delta, undo_source, :record_delta}
            )

          {:reply, {:ok, BufState.version(new_state)}, new_state}

        {:error, :invalid_range} = error ->
          {:reply, error, state}
      end
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle_call({:apply_edits, _edits, _source}, _from, %{read_only: true} = state) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:apply_edits, [], _source}, _from, state) do
    {:reply, :ok, state}
  end

  def handle_call({:apply_edits, edits, source}, _from, state) do
    case Operation.replace_ranges_with_patches(state.document, edits) do
      {:ok, doc, patches} ->
        undo_source = EditSource.to_undo_source(source)

        state =
          apply_operation(state, {:batch, doc, patches}, source, {:batch, undo_source, :clear})

        {:reply, :ok, state}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  def handle_call(
        {:shift_lines, _start, _end, _shift, _source},
        _from,
        %{read_only: true} = state
      ) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:shift_lines, start_line, end_line, shift, source}, _from, state) do
    case Operation.shift_lines(state.document, start_line, end_line, shift) do
      :unchanged ->
        {:reply, :ok, state}

      {:shifted, new_doc, deltas, patch} ->
        {:reply, :ok, record_shift(state, new_doc, deltas, patch, source)}
    end
  end

  # ── Find and Replace ──

  def handle_call(
        {:find_and_replace, _old, _new, _boundary, _source},
        _from,
        %{read_only: true} = state
      ) do
    {:reply, {:error, "buffer is read-only"}, state}
  end

  def handle_call({:find_and_replace, old_text, new_text, boundary, source}, _from, state) do
    case Replace.apply_with_delta(state.document, old_text, new_text, boundary) do
      {:ok, new_doc, delta, msg} ->
        event_source = EditSource.from_undo_source(source)

        state =
          apply_operation(
            state,
            {:delta, new_doc, delta},
            event_source,
            {:force_delta, source, :clear}
          )

        {:reply, {:ok, msg}, state}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call(
        {:conditional_mutate, _expected, _operation, _identity, _source, _reply_to, _target},
        _from,
        %{read_only: true} = state
      ) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call(
        {:conditional_mutate, expected, operation, identity, source, reply_to, checked},
        {caller, _tag},
        %{buffer_type: :file, file_path: path} = state
      )
      when is_binary(path) do
    case minga_write(state, {expected, operation, identity, checked}, source) do
      {:wait, read} ->
        wait = %{
          reply_to: reply_to,
          monitor: Process.monitor(caller),
          read: read,
          operation: operation,
          source: source,
          path: path,
          checked: checked
        }

        # A clean buffer parks only behind earlier waits, which run now in arrival order.
        state = %{state | minga_waits: MingaWaits.park(state.minga_waits, wait)}
        {:reply, :waiting, state, {:continue, :retry_minga_waits}}

      {reply, state} ->
        {:reply, reply, state}
    end
  end

  def handle_call(
        {:conditional_mutate, _expected, operation, _identity, _source, _reply_to, _target},
        _from,
        state
      )
      when operation == :delete or elem(operation, 0) == :create do
    {:reply, {:error, :unsupported_operation}, state}
  end

  def handle_call(
        {:conditional_mutate, expected, operation, identity, source, _reply_to, _target},
        _from,
        state
      ) do
    content = Document.content(state.document)
    generation = mutation_generation(identity, state)

    case FileMutation.prepare({:ok, content}, generation, identity, expected, operation) do
      {:ok, new_content, geometry} when is_binary(new_content) ->
        receipt = FileMutation.Receipt.committed({:ok, content}, new_content)
        {:reply, {:ok, receipt}, replace_content_by_changes(state, new_content, source, geometry)}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:drop_minga_waits, task_id}, _from, state) do
    {dropped, parked} = MingaWaits.drop_task(state.minga_waits, task_id)
    Enum.each(dropped, &answer_minga_wait(&1, {:error, :stopped_while_waiting}))

    {:reply, Enum.map(dropped, &Author.step(&1.source)), %{state | minga_waits: parked},
     {:continue, :close_unheld_minga_buffer}}
  end

  def handle_call({:lease, holder}, _from, state) do
    if Leases.held_by?(state.leases, holder) do
      {:reply, :ok, state}
    else
      {:reply, :ok, %{state | leases: Leases.take(state.leases, holder, Process.monitor(holder))}}
    end
  end

  def handle_call(:minga_only?, _from, state),
    do: {:reply, Leases.minga_only?(state.leases), state}

  def handle_call(:opened_by_you, _from, state) do
    case Leases.opened_by_you(state.leases) do
      {:changed, leases} ->
        state = refresh_minga_only(state)
        announce_opened_by_you(state)
        {:reply, :ok, %{state | leases: leases}}

      :unchanged ->
        {:reply, :ok, state}
    end
  end

  def handle_call(
        {:merge_fork, _ancestor, _fork, _origins, _staging, _source},
        _from,
        %{read_only: true} = state
      ) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:merge_fork, ancestor, fork, origins, staging, source}, _from, state) do
    ancestor_content = Document.content(ancestor)
    parent_content = Document.content(state.document)
    fork_content = Document.content(fork)

    merge =
      if parent_content == ancestor_content do
        {:ok, :base}
      else
        Minga.Core.Diff.merge3_projected(
          String.split(ancestor_content, "\n"),
          String.split(fork_content, "\n"),
          String.split(parent_content, "\n"),
          DraftOrigins.base_lines(origins, ancestor, fork)
        )
      end

    with {:ok, selected} <- merge,
         :ok <- stage_fork_content(staging, fork_content) do
      {merged, geometry, attribution} =
        fork_publication(
          selected,
          {ancestor, ancestor_content},
          state.document,
          fork,
          fork_content,
          origins
        )

      next = replace_content_by_changes(state, merged, source, geometry, attribution)
      {:reply, {:ok, merged}, next}
    else
      failure -> {:reply, failure, state}
    end
  end

  def handle_call({:install_fork_resolution, _, _, _, _, _}, _from, %{read_only: true} = state) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call(
        {:install_fork_resolution, version, {merged, geometry, origins}, fork_content, staging,
         source},
        _from,
        state
      ) do
    with ^version <- BufState.version(state),
         :ok <- stage_fork_content(staging, fork_content) do
      {:reply, {:ok, merged},
       replace_content_by_changes(state, merged, source, geometry, origins)}
    else
      {:error, _} = error -> {:reply, error, state}
      {:conflict, _} = conflict -> {:reply, conflict, state}
      _version -> {:reply, {:error, :stale_parent}, state}
    end
  end

  def handle_call(
        {:publish_fork_deletion, _ancestor, _publication},
        _from,
        %{read_only: true} = state
      ) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:publish_fork_deletion, ancestor, publication}, _from, state) do
    if Document.content(state.document) == ancestor do
      result =
        try do
          publication.()
        catch
          :exit, reason -> {:error, {:deletion_publication_failed, reason}}
        end

      {:reply, result, state}
    else
      {:reply, {:conflict, :parent_changed}, state}
    end
  end

  def handle_call(:delete_before, _from, %{read_only: true} = state) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call(:delete_before, _from, state) do
    result = Operation.backspace(state.document)
    {:reply, :ok, record_operation(state, result, EditSource.user())}
  end

  def handle_call(:delete_at, _from, %{read_only: true} = state) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call(:delete_at, _from, state) do
    result = Operation.delete_forward(state.document)
    {:reply, :ok, record_operation(state, result, EditSource.user())}
  end

  def handle_call({:move, direction}, _from, state) do
    new_buf = Cursor.move(state.document, direction)
    {:reply, :ok, %{state | document: new_buf}}
  end

  def handle_call({:move_to, pos}, _from, state) do
    new_buf = Cursor.place(state.document, pos)
    {:reply, :ok, %{state | document: new_buf}}
  end

  def handle_call({:restore_cursor, {position, sequence}}, _from, state) do
    position = ChangeLog.restore_cursor(state.change_log, position, sequence)

    {:reply, :ok, %{state | document: Cursor.place(state.document, position)}}
  end

  def handle_call({:move_to_review_unit, unit}, _from, state),
    do: move_to_pending_review_unit(state, unit)

  def handle_call({:move_to_local_review_unit, unit, path, deadline}, _from, state) do
    with :ok <- review_move_before_deadline(deadline),
         {:ok, position} <- review_unit_position(state, unit),
         :ok <- validate_local_review_backing(state, path),
         document = Cursor.place(state.document, position),
         {line, _} = position = Document.cursor(document),
         decorations = Decorations.open_fold_regions_at(state.decorations, line),
         :ok <- review_move_before_deadline(deadline) do
      {:reply, {:ok, position}, %{state | document: document, decorations: decorations}}
    else
      :unavailable -> {:reply, {:error, :review_source_unavailable}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:move_to_review_change, direction, count}, _from, state),
    do: move_to_review_change_at_cursor(state, direction, count)

  def handle_call({:move_to_presented_review_change, version, revision, point}, _from, state) do
    current = Document.cursor_offset(state.document)

    if BufState.version(state) == version and current == point and
         UndoHistory.review_revision(state.undo_history) == revision do
      move_to_review_change_at_cursor(state, :next, 1)
    else
      {:reply, :stale, state}
    end
  end

  def handle_call({:review_text_object, modifier, action}, _from, state) do
    case review_object_at_cursor(state, modifier) do
      nil -> {:reply, :empty, state}
      object -> apply_review_object(state, action, object)
    end
  end

  def handle_call({:move_to_if_version, expected_version, position}, _from, state) do
    case resolve_byte_position(state, expected_version, position) do
      {:ok, resolved} ->
        new_buf = Cursor.place(state.document, resolved)
        {:reply, {:ok, resolved}, %{state | document: new_buf}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:resolve_position_if_version, expected_version, position}, _from, state) do
    {:reply, resolve_byte_position(state, expected_version, position), state}
  end

  def handle_call(
        {:move_to_utf16_if_version, expected_version, one_based_line, utf16_column},
        _from,
        state
      ) do
    move_to_utf16_reply(state, expected_version, one_based_line, utf16_column)
  end

  def handle_call(
        {:resolve_utf16_position_if_version, expected_version, one_based_line, utf16_column},
        _from,
        state
      ) do
    result = resolve_utf16_position(state, expected_version, one_based_line, utf16_column)
    {:reply, result, state}
  end

  def handle_call({:apply_motion, motion_fn}, _from, state) when is_function(motion_fn, 2) do
    cursor = Document.cursor(state.document)
    new_pos = motion_fn.(state.document, cursor)
    new_buf = Cursor.place(state.document, new_pos)
    {:reply, :ok, %{state | document: new_buf}}
  end

  def handle_call(:save, _from, state), do: save_current_reply(state)

  def handle_call({:save_if_version, expected_version, opts}, _from, state) do
    case check_expected_save_path(state, opts) do
      :ok ->
        # A reject that saves first drops the task's parked edits in the same call, so none can park in between and
        # land through this save (ADR-0012, decision 6).
        state = Enum.reduce(Keyword.get(opts, :drop_minga_waits, []), state, &drop_task_waits/2)
        save_if_current_version(state, expected_version, opts)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:save_task_reject, version, offer, opts}, _from, state) do
    with :ok <- check_expected_save_path(state, opts),
         :ok <- check_reject_save_version(state, version, offer),
         {:ok, _target} <- reissue_task_reject(state, offer) do
      save_task_reject_reply(state, offer, opts)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:force_save, _from, %{buffer_type: bt} = state)
      when bt in [:nofile, :nowrite] do
    {:reply, {:error, :buffer_not_saveable}, state}
  end

  def handle_call(:force_save, _from, %{file_path: nil} = state) do
    {:reply, {:error, :no_file_path}, state}
  end

  def handle_call(:force_save, _from, state), do: save_file_reply(state, state.file_path)

  def handle_call(:reload, _from, %{file_path: nil} = state) do
    {:reply, {:error, :no_file_path}, state}
  end

  # Reverting to the file drops your unsaved edits, so Minga's waiting edits can run.
  def handle_call(:reload, _from, state) do
    reload_disk_reply(state, Persistence.read_content(state, state.file_path), nil, :ok)
  end

  def handle_call({:reload_if_offered, _identity, _offered}, _from, %{file_path: nil} = state),
    do: {:reply, {:error, :no_file_path}, state}

  def handle_call({:reload_if_offered, _identity, _offered}, _from, %{read_only: true} = state),
    do: {:reply, {:error, :read_only}, state}

  def handle_call({:reload_if_offered, identity, offered}, _from, state) do
    if file_snapshot_identity(state) == identity do
      with {:ok, %{mtime: mtime, size: size}} when size == byte_size(offered) <-
             Persistence.file_info(state, state.file_path),
           {:ok, ^offered} <- Persistence.read_content(state, state.file_path) do
        reload_disk_reply(state, {:ok, offered}, {mtime, size}, :ok)
      else
        {:ok, _different} -> {:reply, {:error, :stale}, state}
        {:error, _reason} = error -> {:reply, error, state}
      end
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle_call({:external_change, path, source}, _from, state) do
    if not is_binary(state.file_path) or Path.expand(state.file_path) != Path.expand(path) or
         BufState.mtime(state) == nil do
      {:reply, :ignored, state}
    else
      baseline_metadata = {BufState.mtime(state), BufState.file_size(state)}
      disk_metadata = Persistence.file_metadata(state, state.file_path)

      cond do
        disk_metadata == {nil, nil} ->
          {:reply, :ignored, state}

        source == :bulk and disk_metadata == baseline_metadata ->
          {:reply, :unchanged, state}

        true ->
          external_change_reply(state, disk_metadata)
      end
    end
  end

  def handle_call({:prepare_save_as, file_path, overwrite}, _from, state) do
    target = Path.expand(file_path)
    {:reply, prepare_save_intent(state, target, overwrite), state}
  end

  def handle_call({:save_as, file_path}, _from, state) do
    intent = SaveIntent.overwrite(file_path, self(), state.file_path)

    case validate_save_intent(state, intent) do
      :ok -> save_as_if_current_version(state, BufState.version(state), intent, [])
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:save_as_if_version, expected_version, intent, opts}, _from, state) do
    case validate_save_intent(state, intent) do
      :ok -> save_as_if_current_version(state, expected_version, intent, opts)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:retarget_path, _file_path}, _from, %{file_path: nil} = state) do
    {:reply, {:error, :no_file_path}, state}
  end

  def handle_call({:retarget_path, file_path}, _from, state) do
    new_path = Path.expand(file_path)
    old_path = state.file_path && Path.expand(state.file_path)

    if old_path == new_path do
      {:reply, :ok, state}
    else
      admitted_reply(state, new_path, fn -> retarget_path_reply(state, old_path, new_path) end)
    end
  end

  def handle_call({:replace_content, _new_content, _source}, _from, %{read_only: true} = state) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:replace_content, new_content, source}, _from, state) do
    {:reply, :ok, replace_content_state(state, new_content, source)}
  end

  def handle_call(
        {:adopt_recovered_text, _content, _source, _mode},
        _from,
        %{read_only: true} = state
      ) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:adopt_recovered_text, content, %{path: path} = source, mode}, _from, state)
      when path == state.file_path do
    if state.swap.adopted == source and BufState.dirty?(state) do
      reply = if Document.content(state.document) == content, do: :ok, else: {:error, :modified}
      {:reply, reply, state}
    else
      read_recovery_publication(state, content, source, mode)
    end
  end

  def handle_call({:adopt_recovered_text, _content, _source, _mode}, _from, state) do
    {:reply, {:error, :stale_swap}, state}
  end

  def handle_call({:prepare_close, deadline}, _from, state),
    do: release_discarded_swap(state, deadline)

  def handle_call(
        {:close_if_clean, _deadline, _wait_tracker},
        _from,
        %{persistent: true} = state
      ),
      do: {:reply, {:error, :persistent}, state}

  def handle_call({:close_if_clean, deadline, wait_tracker}, _from, state) do
    if BufState.dirty?(state) do
      {:reply, {:error, :unsaved_changes}, state}
    else
      case release_discarded_swap(state, deadline) do
        {:reply, :ok, released} ->
          Minga.Frontend.WaitRequests.close_before_exit(state.file_path, wait_tracker)

          {:stop, :normal, {:ok, state.file_path || :scratch}, released}

        failure ->
          failure
      end
    end
  end

  def handle_call({:release_swap, swap_dir, deadline}, _from, state) do
    if SwapState.writes_into?(state.swap, swap_dir) do
      release_discarded_swap(state, deadline)
    else
      {:reply, :ok, state}
    end
  end

  def handle_call(
        {:replace_content_if_version, _expected_version, _new_content, _source},
        _from,
        %{read_only: true} = state
      ) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call(
        {:replace_content_if_version, expected_version, new_content, source},
        _from,
        state
      ) do
    case BufState.version(state) do
      ^expected_version ->
        new_state = replace_content_at_version(state, new_content, source)
        {:reply, {:ok, BufState.version(new_state)}, new_state}

      _other_version ->
        {:reply, {:error, :stale}, state}
    end
  end

  def handle_call(
        {:replace_content_if_snapshot, _identity, _content, _source},
        _from,
        %{read_only: true} = state
      ) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:replace_content_if_snapshot, identity, content, source}, _from, state) do
    if file_snapshot_identity(state) == identity do
      new_state = replace_content_at_version(state, content, source)
      {:reply, {:ok, BufState.version(new_state)}, new_state}
    else
      {:reply, {:error, :stale}, state}
    end
  end

  # Force replace bypasses read_only. Used by panel buffers (file tree, agent)
  # that are read-only to the user but need programmatic content updates.
  def handle_call({:replace_generated_content, new_content}, _from, state) do
    state = clear_swap(state)
    new_buf = Document.new(new_content)

    new_state = %{
      BufState.record_clean_change(state)
      | document: new_buf,
        undo_history: UndoHistory.reset(state.undo_history, new_buf),
        decorations: Decorations.new()
    }

    new_state = new_state |> rebuild_conflict_index() |> record_replacement(state)

    defer_content_replaced(new_state)
    {:reply, :ok, new_state}
  end

  def handle_call({:accept_saved_content, new_content}, _from, state) do
    new_buf = Document.new(new_content)
    {mtime, size} = Persistence.file_metadata(state, state.file_path)

    new_state = %{
      BufState.accept_saved_content(state, {mtime, size}, new_content)
      | document: new_buf,
        undo_history: reload_history(state, new_buf, new_content),
        decorations: Decorations.new()
    }

    new_state =
      new_state
      |> checkpoint_saved(new_content)
      |> rebuild_conflict_index()
      |> record_replacement(state)

    defer_content_replaced(new_state)
    {:reply, :ok, new_state, {:continue, :retry_minga_waits}}
  end

  def handle_call(:mark_saved_if_disk_matches, _from, %{file_path: nil} = state),
    do: {:reply, {:error, :no_file_path}, state}

  def handle_call(:mark_saved_if_disk_matches, _from, state) do
    content = Document.content(state.document)

    case Persistence.read_content(state, state.file_path) do
      {:ok, ^content} ->
        metadata = Persistence.file_metadata(state, state.file_path)
        {:reply, :ok, mark_saved(state, metadata, content), {:continue, :retry_minga_waits}}

      {:ok, _other} ->
        {:reply, {:error, :content_differs}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:acknowledge_disk_change, _from, %{file_path: nil} = state) do
    {:reply, :ok, state}
  end

  def handle_call(:acknowledge_disk_change, _from, state) do
    case Persistence.file_info(state, state.file_path) do
      {:ok, %{mtime: mtime, size: size}} ->
        {:reply, :ok, BufState.acknowledge_disk_metadata(state, {mtime, size})}

      {:error, _reason} ->
        {:reply, :ok, state}
    end
  end

  def handle_call(:content, _from, state) do
    state = refresh_minga_only(state)
    {:reply, Document.content(state.document), state}
  end

  def handle_call(:content_with_version, _from, state) do
    state = refresh_minga_only(state)
    {:reply, {Document.content(state.document), BufState.version(state)}, state}
  end

  def handle_call(:text_snapshot, _from, state) do
    state = refresh_minga_only(state)

    snapshot = %Minga.Buffer.TextSnapshot{
      content: Document.content(state.document),
      version: BufState.version(state),
      sequence: ChangeLog.sequence(state.change_log),
      file_path: state.file_path
    }

    {:reply, snapshot, state}
  end

  def handle_call({:version_for_content, fingerprint, observed_version}, _from, state) do
    version = BufState.version(state)

    matches? =
      case observed_version do
        ^version -> true
        nil -> current_fingerprint(state, version) == fingerprint
        _changed -> false
      end

    {:reply, if(matches?, do: {:ok, version}, else: {:error, :stale}), state}
  end

  def handle_call(:file_observation, _from, state) do
    {content, cursor} = Document.content_and_cursor(state.document)
    {:reply, {state.file_path, content, cursor, BufState.version(state)}, state}
  end

  def handle_call({:bounded_content_with_path, max_bytes}, _from, state) do
    if Document.content_byte_size(state.document) <= max_bytes do
      {:reply, {:ok, Document.content(state.document), state.file_path}, state}
    else
      {:reply, {:error, :too_large}, state}
    end
  end

  def handle_call({:content_prefix_with_version, max_bytes}, _from, state) do
    state = refresh_minga_only(state)
    total = Document.content_byte_size(state.document)
    count = min(total, max_bytes)
    prefix = Document.slice_byte_range(state.document, 0, count)
    {:reply, {prefix, BufState.version(state), count == total}, state}
  end

  def handle_call(:conflicts, _from, state) do
    {:reply, ConflictIndex.entries(state.conflict_index), state}
  end

  def handle_call(:conflict_count, _from, state) do
    {:reply, ConflictIndex.count(state.conflict_index), state}
  end

  def handle_call(:conflict_snapshot, _from, state) do
    snapshot = {
      Document.content(state.document),
      Document.cursor(state.document),
      ConflictIndex.entries(state.conflict_index)
    }

    {:reply, snapshot, state}
  end

  def handle_call(:conflict_render_snapshot, _from, state) do
    {:reply, {BufState.version(state), ConflictIndex.entries(state.conflict_index)}, state}
  end

  def handle_call(:conflict_view, _from, state) do
    entries = Enum.map(ConflictIndex.entries(state.conflict_index), &conflict_region/1)

    view = %{
      version: BufState.version(state),
      cursor: Document.cursor(state.document),
      entries: entries
    }

    {:reply, view, state}
  end

  def handle_call(
        {:resolve_conflict, _version, _target, _choice},
        _from,
        %{read_only: true} = state
      ) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:resolve_conflict, expected_version, target, choice}, _from, state) do
    if BufState.version(state) == expected_version do
      case find_conflict(ConflictIndex.entries(state.conflict_index), target) do
        {%Entry{} = entry, anchor_line} ->
          document =
            state.document
            |> Document.content()
            |> MergeConflict.replace_region(entry, choice)
            |> Document.new()
            |> Document.move_to({anchor_line, 0})

          resolved = replace_content_document_state(state, document, :user)

          receipt = %{
            version: BufState.version(resolved),
            remaining: ConflictIndex.count(resolved.conflict_index)
          }

          {:reply, {:ok, receipt}, resolved}

        nil ->
          {:reply, {:error, :not_found}, state}
      end
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle_call({:inspection_snapshot, viewport_start, viewport_count}, _from, state) do
    inspection_snapshot_reply(state, viewport_start, viewport_count, :live)
  end

  def handle_call(
        {:inspection_snapshot, viewport_start, viewport_count, cursor_source},
        _from,
        state
      ) do
    inspection_snapshot_reply(state, viewport_start, viewport_count, cursor_source)
  end

  def handle_call(:inspection_marker, _from, state) do
    {:reply, {BufState.version(state), Document.cursor(state.document)}, state}
  end

  def handle_call({:language_at_line, line}, _from, state) do
    offset = Position.point_for(state.document, {line, 0})
    log = state.change_log

    language =
      Syntax.injected_language_at(state.syntax, offset, ChangeLog.sequence(log), fn from, _to ->
        case ChangeLog.changes_since(log, from) do
          {:ok, _sequence, deltas} -> {:ok, deltas}
          {:reset_required, _sequence} -> :unavailable
        end
      end)

    {:reply, language, state}
  end

  def handle_call({:byte_offset_for_line, line}, _from, state) do
    offset = Position.point_for(state.document, {line, 0})
    {:reply, offset, state}
  end

  def handle_call({:lines, start, count}, _from, state) do
    {:reply, Lines.slice(state.document, start, count), state}
  end

  def handle_call({:line_separator_for_insert, line}, _from, state) do
    {:reply, Lines.separator_for_insert(state.document, line), state}
  end

  def handle_call({:lines_at, line_numbers}, _from, state) do
    {:reply, Lines.fetch_many(state.document, line_numbers), state}
  end

  def handle_call(:cursor, _from, state) do
    {:reply, Document.cursor(state.document), state}
  end

  def handle_call({:set_local_mark, name}, _from, state) do
    marks = Map.put(state.local_marks, name, Document.cursor(state.document))
    {:reply, :ok, %{state | local_marks: marks}}
  end

  def handle_call({:jump_to_local_mark, name, kind}, _from, state) do
    case Map.get(state.local_marks, name) do
      nil ->
        {:reply, :unset, state}

      {line, _col} = mark ->
        target =
          case kind do
            :line -> Minga.Editing.first_non_blank(state.document, {line, 0})
            :exact -> mark
          end

        document = Cursor.place(state.document, target)
        result = {:ok, Document.cursor(state.document), Document.cursor(document)}
        {:reply, result, %{state | document: document}}
    end
  end

  def handle_call({:start_line_traversal, sequence, lines}, {owner, _}, state) do
    if ChangeLog.sequence(state.change_log) == sequence do
      traversal = Process.monitor(owner)
      traversals = Map.put(state.line_traversals, traversal, LineTraversal.new(lines))
      {:reply, {:ok, traversal}, %{state | line_traversals: traversals}}
    else
      {:reply, :stale, state}
    end
  end

  def handle_call({:visit_next_line, traversal}, _from, state) do
    case LineTraversal.take(Map.get(state.line_traversals, traversal)) do
      :done ->
        {:reply, :done, state}

      {line, remaining} ->
        document = Cursor.place(state.document, {line, 0})
        traversals = Map.put(state.line_traversals, traversal, remaining)
        {:reply, :ok, %{state | document: document, line_traversals: traversals}}
    end
  end

  def handle_call(:cursor_checkpoint, _from, state) do
    {:reply, {Document.cursor(state.document), ChangeLog.sequence(state.change_log)}, state}
  end

  def handle_call(:cursor_with_review_position, _from, state) do
    document = state.document
    version = BufState.version(state)
    revision = UndoHistory.review_revision(state.undo_history)
    point = Document.cursor_offset(document)
    pending? = UndoHistory.pending_at?(state.undo_history, point)

    {index, state} =
      case state.review_position_index do
        {^version, ^revision, index} ->
          {index, state}

        _other ->
          if pending? do
            index = ReviewPosition.build(state.undo_history, document)
            {index, %{state | review_position_index: {version, revision, index}}}
          else
            {nil, state}
          end
      end

    rank =
      with index when index != nil <- index,
           :ok <- if(pending?, do: :ok),
           {_index, _total} = rank <- ReviewPosition.at(index, point) do
        {rank, version, revision, point}
      end

    {:reply, {Document.cursor(document), rank}, state}
  end

  def handle_call(:cursor_context, _from, state) do
    context =
      CursorContext.new(state.document, BufState.version(state), state.file_path, state.filetype)

    {:reply, context, state}
  end

  def handle_call(
        {:move_if_possible, :left},
        _from,
        %{document: %Document{cursor_col: col} = doc} = state
      )
      when col > 0 do
    new_doc = Cursor.move(doc, :left)
    {:reply, {:ok, Document.cursor(new_doc)}, %{state | document: new_doc}}
  end

  def handle_call({:move_if_possible, :left}, _from, state) do
    {:reply, :at_boundary, state}
  end

  def handle_call({:move_if_possible, :right}, _from, state) do
    %Document{cursor_line: line, cursor_col: col} = doc = state.document
    max_col = right_boundary(doc, line)
    do_move_right(col, max_col, doc, state)
  end

  def handle_call(:line_count, _from, state) do
    {:reply, Document.line_count(state.document), state}
  end

  def handle_call(:text_row_extent, _from, state) do
    {:reply, {Lines.last_text_line(state.document), BufState.version(state)}, state}
  end

  def handle_call(:content_byte_size, _from, state) do
    {:reply, Document.content_byte_size(state.document), state}
  end

  def handle_call(:dirty?, _from, state) do
    {:reply, BufState.dirty?(state), state}
  end

  def handle_call(
        {:confirm_scratch_save, version},
        _from,
        %{file_path: nil, buffer_type: :nofile} = state
      ) do
    if BufState.version(state) == version do
      content = Document.content(state.document)
      {:reply, :ok, BufState.mark_saved(state, {nil, nil}, content)}
    else
      {:reply, :stale, state}
    end
  end

  def handle_call({:confirm_scratch_save, _version}, _from, state), do: {:reply, :stale, state}

  def handle_call({:consume_edit_deltas, consumer_id}, _from, state) do
    {result, change_log} = ChangeLog.take_unseen_changes(state.change_log, consumer_id)
    {:reply, result, %{state | change_log: change_log}}
  end

  def handle_call({:renderer_consume, prior_affected_ranges}, _from, state) do
    {changes, change_log} = ChangeLog.take_unseen_changes(state.change_log, :renderer)
    lease = renderer_review_lease(state)
    {review_damage, remaining_damage} = ReviewDamage.consume(state.review_damage, lease)
    state = %{state | change_log: change_log, review_damage: remaining_damage}

    version = BufState.version(state)

    result = %RendererConsume{
      version: version,
      line_count: Document.line_count(state.document),
      change_sequence: ChangeLog.sequence(change_log),
      changes: changes,
      snapshot: renderer_changed_snapshot(state, changes, prior_affected_ranges),
      review_lease: lease,
      review_damage: review_damage
    }

    {:reply, result, state}
  end

  def handle_call({:changes_since, sequence}, _from, state) do
    {:reply, ChangeLog.changes_since(state.change_log, sequence), state}
  end

  def handle_call(:version, _from, state) do
    {:reply, BufState.version(state), state}
  end

  def handle_call(:listing_info, _from, state) do
    info = %{
      name: state.name,
      file_path: state.file_path,
      filetype: state.filetype,
      unlisted: state.unlisted,
      read_only: state.read_only,
      dirty: BufState.dirty?(state)
    }

    {:reply, info, state}
  end

  def handle_call(:file_path, _from, state) do
    {:reply, state.file_path, state}
  end

  def handle_call(:filetype, _from, state) do
    {:reply, state.filetype, state}
  end

  def handle_call(:face_overrides, _from, state) do
    {:reply, state.face_overrides, state}
  end

  def handle_call({:remap_face, face_name, attrs}, _from, state) do
    overrides = Map.put(state.face_overrides, face_name, attrs)
    notify_face_overrides_changed(state, overrides)
    {:reply, :ok, %{state | face_overrides: overrides}}
  end

  def handle_call({:clear_face_override, face_name}, _from, state) do
    overrides = Map.delete(state.face_overrides, face_name)
    notify_face_overrides_changed(state, overrides)
    {:reply, :ok, %{state | face_overrides: overrides}}
  end

  def handle_call({:set_filetype, filetype}, _from, state) do
    # Reseed from the configured options server for the new filetype, but preserve any
    # options that were explicitly set via set_option (e.g., clipboard: :none
    # injected by test setup). Without this, set_filetype would wipe out
    # per-buffer overrides and re-read from the configured Config.Options.
    new_state = %{state | filetype: filetype, options: reseed_options(state, filetype)}
    defer_filetype_changed(state, new_state)
    {:reply, :ok, new_state}
  end

  def handle_call(:buffer_name, _from, state) do
    {:reply, state.name, state}
  end

  def handle_call(:display_name, _from, state) do
    {:reply, display_name_from_state(state), state}
  end

  def handle_call(:read_only?, _from, state) do
    {:reply, state.read_only, state}
  end

  def handle_call({:set_read_only, read_only?}, _from, state) do
    {:reply, :ok, %{state | read_only: read_only?}}
  end

  def handle_call(:storage, _from, state) do
    {:reply, state.storage, state}
  end

  def handle_call({:validate_local_file_navigation, identity}, _from, state) do
    case local_file_navigation(state) do
      {:ok, ^identity, path, visit} -> {:reply, {:ok, path, visit}, state}
      _ -> {:reply, {:error, :file_changed}, state}
    end
  end

  def handle_call(:unlisted?, _from, state) do
    {:reply, state.unlisted, state}
  end

  def handle_call(:persistent?, _from, state) do
    {:reply, state.persistent, state}
  end

  def handle_call(:buffer_type, _from, state) do
    {:reply, state.buffer_type, state}
  end

  # ── Buffer-local options handlers ──

  def handle_call({:get_option, name}, _from, state) do
    value = resolve_option(state, name)
    {:reply, value, state}
  end

  def handle_call({:set_option, name, value}, _from, state) do
    case Config.validate_option(name, value) do
      :ok ->
        new_state = %{
          state
          | options: Map.put(state.options, name, value),
            explicit_options: MapSet.put(state.explicit_options, name)
        }

        {:reply, {:ok, value}, apply_option_change(new_state, name)}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call(:local_options, _from, state) do
    {:reply, state.options, state}
  end

  def handle_call(:local_option_overrides, _from, state) do
    overrides = Map.take(state.options, MapSet.to_list(state.explicit_options))
    {:reply, overrides, state}
  end

  def handle_call({:append, ""}, _from, state), do: {:reply, :ok, state}

  def handle_call({:append, text}, _from, state) do
    doc = state.document
    start_byte = Document.content_byte_size(doc)
    start_position = end_position(doc)
    new_doc = Document.append_text_and_follow(doc, text)
    delta = EditDelta.insertion(start_byte, start_position, text, end_position(new_doc))
    appended = {start_byte, "", text}

    # Output is not an edit the user made: it is not undoable and does not make the buffer dirty.
    # The delta still goes to the change log and to subscribers, so a reader of this buffer
    # (the renderer's resident rows, the conflict index) updates the appended lines only.
    new_state =
      state
      |> install_document(new_doc, &UndoHistory.record_untracked(&1, [appended]))
      |> BufState.record_clean_change()
      |> record_edit(delta, EditSource.unknown())

    {:reply, :ok, new_state}
  end

  def handle_call({:bounded_append, text, max_lines, max_bytes}, _from, state) do
    doc = state.document
    appended = {Document.content_byte_size(doc), "", text}

    # Append at the end even when the reader moved the cursor up (`gg` in *Messages*).
    # The front trim below then never removes the new entry.
    doc = Document.append_text(doc, text)

    total_lines = Document.line_count(doc)
    total_bytes = Document.content_byte_size(doc)

    lines_to_drop = max(0, total_lines - max_lines)

    lines_to_drop =
      if total_bytes > max_bytes do
        max(lines_to_drop, lines_for_byte_target(doc, total_bytes - max_bytes))
      else
        lines_to_drop
      end

    {doc, changes} =
      if lines_to_drop > 0 do
        trimmed = Document.trim_leading_lines(doc, lines_to_drop)
        dropped = total_bytes - Document.content_byte_size(trimmed)
        {trimmed, [appended, {0, Document.slice_byte_range(doc, 0, dropped), ""}]}
      else
        {doc, [appended]}
      end

    new_state =
      state
      |> install_document(doc, &UndoHistory.record_untracked(&1, changes))
      |> rebuild_conflict_index()

    {:reply, :ok, new_state}
  end

  def handle_call({:render_snapshot, first_line, count}, _from, state) do
    {:reply, bounded_render_snapshot(state, first_line, count), state}
  end

  def handle_call({:render_lines, expected_version, first_line, count}, _from, state) do
    if BufState.version(state) == expected_version do
      {:reply, {:ok, bounded_render_snapshot(state, first_line, count)}, state}
    else
      {:reply, :stale, state}
    end
  end

  def handle_call(
        {:render_review_regions, lease, ranges},
        _from,
        state
      ) do
    if renderer_review_lease(state) == lease do
      {:reply, {:ok, render_review_region_ranges(state, ranges)}, state}
    else
      {:reply, :stale, state}
    end
  end

  def handle_call(:syntax, _from, state), do: {:reply, state.syntax, state}

  def handle_call(:sync_revision, _from, state) do
    {:reply, {BufState.version(state), ChangeLog.sequence(state.change_log)}, state}
  end

  def handle_call(:file_sync_revision, _from, state) do
    {:reply, file_snapshot_identity(state), state}
  end

  def handle_call({:delete_range, _from_pos, _to_pos}, _from, %{read_only: true} = state) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:delete_range, from_pos, to_pos}, _from, state) do
    result = Operation.delete_range(state.document, from_pos, to_pos)
    {:reply, :ok, record_operation(state, result, EditSource.user())}
  end

  def handle_call(
        {:apply_char_operator, _, _, _, _, action},
        _from,
        %{read_only: true} = state
      )
      when action != :yank,
      do: {:reply, {:error, :read_only}, state}

  def handle_call({:apply_char_operator, direction, char, count, kind, action}, _from, state) do
    range =
      Char.operator_range(
        state.document,
        Document.cursor(state.document),
        direction,
        char,
        count,
        kind
      )

    commit_char_operator_range(state, range, action)
  end

  def handle_call({:apply_line_origin_operator, _, action}, _from, %{read_only: true} = state)
      when action != :yank,
      do: {:reply, {:error, :read_only}, state}

  def handle_call({:apply_line_origin_operator, motion, action}, _from, state) do
    range = Line.origin_operator_range(state.document, Document.cursor(state.document), motion)
    commit_char_operator_range(state, range, action)
  end

  def handle_call(
        {:apply_around_word_operator, _count, action, _oracle},
        _from,
        %{read_only: true} = state
      )
      when action != :yank,
      do: {:reply, {:error, :read_only}, state}

  def handle_call({:apply_around_word_operator, count, action, oracle}, _from, state) do
    case TextObject.around_word_target(state.document, Document.cursor(state.document), count) do
      {:miss, position} ->
        {:reply, :no_motion, %{state | document: Cursor.place(state.document, position)}}

      {:found, first, last} ->
        commit_around_word(state, action, first, last, oracle)
    end
  end

  def handle_call({:apply_file_jump_operator, _, action, _}, _from, %{read_only: true} = state)
      when action != :yank,
      do: {:reply, {:error, :read_only}, state}

  def handle_call({:apply_file_jump_operator, motion, action, oracle}, _from, state) do
    opts = [oracle: oracle, tab_width: resolve_option(state, :tab_width)]

    {text, {first, last}, result} =
      Operation.file_jump_operator(state.document, motion, action, opts)

    state =
      case result do
        {:move, position} ->
          %{state | document: Cursor.place(state.document, position)}

        edit ->
          state
          |> break_operator_coalescing()
          |> record_operation(edit, EditSource.user())
      end

    {:reply, {:ok, text, {first, 0}, {last, 0}}, state}
  end

  def handle_call({:capture_char_line_target, _, _, _, _}, _from, %{read_only: true} = state),
    do: {:reply, {:error, :read_only}, state}

  def handle_call({:capture_char_line_target, direction, char, count, kind}, _from, state) do
    {line, _col} = cursor = Document.cursor(state.document)

    case Char.operator_range(state.document, cursor, direction, char, count, kind) do
      :no_motion ->
        {:reply, :no_motion, state}

      _range ->
        target = char_line_identity(state)
        text = Document.line_at(state.document, line)
        {:reply, {:ok, target, cursor, text}, state}
    end
  end

  def handle_call({:commit_char_line_edit, _, _}, _from, %{read_only: true} = state),
    do: {:reply, {:error, :read_only}, state}

  def handle_call({:commit_char_line_edit, target, edit}, _from, state) do
    if target == char_line_identity(state) do
      commit_current_char_line_edit(state, edit)
    else
      {:reply, {:error, :stale}, state}
    end
  end

  def handle_call({:text_between_inclusive, start_pos, end_pos}, _from, state) do
    result = Document.content_between_inclusive(state.document, start_pos, end_pos)
    {:reply, result, state}
  end

  def handle_call({:content_range_length, start_pos, end_pos}, _from, state) do
    result = Document.content_range_length(state.document, start_pos, end_pos)
    {:reply, result, state}
  end

  def handle_call({:content_on_lines, start_line, end_line}, _from, state) do
    result = Document.content_on_lines(state.document, start_line, end_line)
    {:reply, result, state}
  end

  def handle_call({:linewise_register_text, start_line, end_line}, _from, state) do
    {:reply, Selection.linewise_register_text(state.document, start_line, end_line), state}
  end

  def handle_call(
        {:content_on_lines_with_version, start_line, line_count, max_bytes},
        _from,
        state
      ) do
    state = refresh_minga_only(state)

    {content, selected_count, total, complete?} =
      Lines.bounded_contents(state.document, start_line, line_count, max_bytes)

    {:reply, {content, selected_count, total, BufState.version(state), complete?}, state}
  end

  def handle_call({:delete_lines, _start_line, _end_line}, _from, %{read_only: true} = state) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:delete_lines, start_line, end_line}, _from, state) do
    result = Operation.delete_lines(state.document, start_line, end_line)
    {:reply, :ok, record_operation(state, result, EditSource.user())}
  end

  def handle_call(:content_and_cursor, _from, state) do
    {:reply, Document.content_and_cursor(state.document), state}
  end

  def handle_call(:snapshot, _from, state) do
    {:reply, state.document, state}
  end

  def handle_call(:snapshot_with_version, _from, state) do
    state = refresh_minga_only(state)
    {:reply, {state.document, BufState.version(state)}, state}
  end

  def handle_call({:commit_snapshot, _new_buf}, _from, %{read_only: true} = state) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:commit_snapshot, new_buf}, _from, state) do
    state =
      apply_operation(state, {:full, new_buf}, EditSource.user(), {:full, :user, :clear})

    {:reply, :ok, state}
  end

  def handle_call({:clear_line, _line}, _from, %{read_only: true} = state) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:clear_line, line}, _from, state) do
    case Operation.clear_line(state.document, line) do
      :unchanged ->
        {:reply, {:ok, ""}, state}

      {:edited, yanked, new_doc, delta} ->
        state = record_operation(state, {:edited, new_doc, delta}, EditSource.user())

        {:reply, {:ok, yanked}, state}
    end
  end

  def handle_call({:change_lines, _first, _last}, _from, %{read_only: true} = state) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:change_lines, first, last}, _from, state) do
    {text, result} = Operation.change_lines(state.document, first, last)
    {:reply, {:ok, text}, record_operation(state, result, EditSource.user())}
  end

  def handle_call(operation, _from, state) when operation in [:undo, :redo] do
    move_history(state, operation, :plain)
  end

  def handle_call({:move_history, operation}, _from, state) when operation in [:undo, :redo] do
    move_history(state, operation, :review)
  end

  def handle_call(:undo_agent_session, _from, state) do
    state = with_history_in_step(state)
    reject_to_disk(state, &undo_agent(&1, :latest), &install_agent_undo/4)
  end

  def handle_call({:undo_agent_session, task}, _from, state) do
    state = with_history_in_step(state)
    reject_to_disk(state, &undo_agent(&1, task), &install_agent_undo/4)
  end

  def handle_call({:prepare_review, selection, detail}, _from, state) do
    {:reply, prepare_review_offer(state, selection, detail), state}
  end

  def handle_call({:preview_review, {owner, target}}, _from, state) when owner == self() do
    result =
      case UndoHistory.preview_review(state.undo_history, target, state.document) do
        {:ok, before} -> {:ok, Document.content(before), Document.content(state.document)}
        refusal -> refusal
      end

    {:reply, result, state}
  end

  def handle_call({:preview_review, _target}, _from, state),
    do: {:reply, {:error, :stale_review}, state}

  def handle_call({:review_source_hunks, {owner, target}}, _from, state) when owner == self() do
    result =
      case UndoHistory.review_source_hunks(state.undo_history, target, state.document) do
        {:ok, hunks} -> {:ok, BufState.version(state), hunks}
        refusal -> refusal
      end

    {:reply, result, state}
  end

  def handle_call({:review_source_hunks, _target}, _from, state),
    do: {:reply, {:error, :stale_review}, state}

  def handle_call({:review_offer_current, version, {owner, target}}, _from, state)
      when owner == self() do
    current? =
      version == BufState.version(state) and
        UndoHistory.current_review_offer?(state.undo_history, target)

    {:reply, if(current?, do: :ok, else: :stale), state}
  end

  def handle_call({:review_offer_current, _version, _target}, _from, state),
    do: {:reply, :stale, state}

  def handle_call({:prepare_task_reject, selection, durable?}, _from, state) do
    reply =
      with {:ok, target} <- UndoHistory.prepare_review(state.undo_history, selection) do
        {task, count} = UndoHistory.review_summary(target)
        {:ok, task_reject_offer(state, target, durable?), task, count}
      end

    {:reply, reply, state}
  end

  def handle_call({:task_reject_current?, offer}, _from, state),
    do: {:reply, live_task_reject?(state, offer), state}

  def handle_call({:reject_task_offer, offer}, _from, state) do
    case authorize_task_reject(state, offer) do
      :ok ->
        reject_to_disk(
          state,
          &reject_offered_task(&1, offer.target),
          &install_review_reject/4,
          before_commit: fn -> check_reject_disk(state) end
        )

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:decide_review, {owner, target}, :keep}, from, state) when owner == self(),
    do: admit_keep(state, target, from)

  def handle_call({:decide_review, {owner, target}, reject}, _from, state)
      when owner == self() and reject in [:reject, :reject_preserving_cursor] do
    reject_to_disk(state, &reject_review(&1, reject, target), &install_review_reject/4)
  end

  def handle_call({:decide_review, _target, _decision}, _from, state),
    do: {:reply, {:error, :stale_review}, state}

  def handle_call({:restore_review, receipt}, _from, state) do
    case run_review(state, :restore, receipt) do
      {:ok, restore, history} ->
        finish_review_restore(state, restore, history, :ok)

      refusal ->
        {:reply, refusal, state}
    end
  end

  def handle_call({:author_at, position}, _from, state) do
    author =
      case byte_on_line(state.document, position) do
        nil -> nil
        offset -> Provenance.author_at(UndoHistory.provenance(state.undo_history), offset)
      end

    {:reply, author, state}
  end

  def handle_call({:attribution_at, position, version}, _from, state) do
    attribution =
      with ^version <- BufState.version(state),
           offset when is_integer(offset) <- byte_on_line(state.document, position) do
        Provenance.attribution_at(UndoHistory.provenance(state.undo_history), offset)
      else
        _stale_or_outside -> nil
      end

    {:reply, attribution, state}
  end

  def handle_call({:line_authors, first_line, count}, _from, state) do
    {:reply, line_authors_in(state, first_line, count), state}
  end

  def handle_call({:minga_changes, task_id}, _from, state) do
    changes =
      for {key, ranges} <- UndoHistory.minga_changes(state.undo_history, task_id) do
        {key,
         Enum.map(ranges, fn {from, to} ->
           {Position.from_point(state.document, from), Position.from_point(state.document, to)}
         end)}
      end

    {:reply, changes, state}
  end

  def handle_call({:task_review_entries, task_id}, _from, state) do
    decisions = UndoHistory.task_review_decisions(state.undo_history, task_id)
    {entries, all} = UndoHistory.task_review_entries(state.undo_history, task_id, state.document)

    entries =
      for {unit, target, ranges, {created?, hunks}} <- entries do
        positions =
          for {first, last} <- ranges do
            {Position.from_point(state.document, first),
             Position.from_point(state.document, last)}
          end

        excerpt = if hunks == nil, do: review_excerpt(state.document, ranges), else: nil
        {unit, {self(), target}, positions, {created?, hunks, excerpt}}
      end

    {:reply, {entries, if(all, do: {self(), all}), decisions}, state}
  end

  def handle_call(:break_undo_coalescing, _from, state) do
    undo_history = UndoHistory.break_coalescing(state.undo_history)
    {:reply, :ok, %{state | undo_history: undo_history}}
  end

  def handle_call(:last_undo_source, _from, state) do
    {:reply, UndoHistory.last_undo_source(state.undo_history), state}
  end

  def handle_call(:last_redo_source, _from, state) do
    {:reply, UndoHistory.last_redo_source(state.undo_history), state}
  end

  # ── Decoration callbacks ──

  def handle_call({:add_highlight, start_pos, end_pos, opts}, _from, state) do
    {id, decs} = Decorations.add_highlight(state.decorations, start_pos, end_pos, opts)
    {:reply, id, %{state | decorations: decs}}
  end

  def handle_call({:remove_highlight, id}, _from, state) do
    decs = Decorations.remove_highlight(state.decorations, id)
    {:reply, :ok, %{state | decorations: decs}}
  end

  def handle_call({:remove_highlight_group, group}, _from, state) do
    decs = Decorations.remove_group(state.decorations, group)
    {:reply, :ok, %{state | decorations: decs}}
  end

  def handle_call({:remove_conceal_group, group}, _from, state) do
    decs = Decorations.remove_conceal_group(state.decorations, group)
    {:reply, :ok, %{state | decorations: decs}}
  end

  def handle_call({:batch_decorations, fun}, _from, state) do
    decs = Decorations.batch(state.decorations, fun)
    {:reply, :ok, %{state | decorations: decs}}
  end

  def handle_call({:open_decoration_folds_at, line}, _from, state) do
    decorations = Decorations.open_fold_regions_at(state.decorations, line)
    {:reply, :ok, %{state | decorations: decorations}}
  end

  def handle_call({:replace_content_with_decorations, content, decoration_fn, opts}, _from, state) do
    new_doc = Document.new(content)

    # Optional cursor clamping
    new_doc =
      case Keyword.get(opts, :cursor) do
        nil -> new_doc
        {line, col} -> Cursor.place(new_doc, {line, col})
      end

    new_decs = decoration_fn.(Decorations.new())

    new_state = %{
      BufState.record_clean_change(state)
      | document: new_doc,
        undo_history: UndoHistory.reset(state.undo_history, new_doc),
        decorations: new_decs
    }

    new_state = new_state |> rebuild_conflict_index() |> record_replacement(state)

    defer_content_replaced(new_state)
    {:reply, :ok, new_state}
  end

  def handle_call({:add_virtual_text, anchor, opts}, _from, state) do
    {id, decs} = Decorations.add_virtual_text(state.decorations, anchor, opts)
    {:reply, id, %{state | decorations: decs}}
  end

  def handle_call({:remove_virtual_text, id}, _from, state) do
    decs = Decorations.remove_virtual_text(state.decorations, id)
    {:reply, :ok, %{state | decorations: decs}}
  end

  def handle_call({:add_block_decoration, anchor_line, opts}, _from, state) do
    {id, decs} = Decorations.add_block_decoration(state.decorations, anchor_line, opts)
    {:reply, id, %{state | decorations: decs}}
  end

  def handle_call({:remove_block_decoration, id}, _from, state) do
    decs = Decorations.remove_block_decoration(state.decorations, id)
    {:reply, :ok, %{state | decorations: decs}}
  end

  def handle_call(:decorations, _from, state) do
    {:reply, state.decorations, state}
  end

  def handle_call(:decorations_version, _from, state) do
    {:reply, state.decorations.version, state}
  end

  @spec move_to_utf16_reply(state(), non_neg_integer(), pos_integer(), non_neg_integer()) ::
          {:reply,
           {:ok, Document.position()}
           | {:error, :stale | :line_out_of_range | :column_out_of_range | :column_not_boundary},
           state()}
  defp move_to_utf16_reply(state, expected_version, one_based_line, utf16_column) do
    case resolve_utf16_position(state, expected_version, one_based_line, utf16_column) do
      {:ok, position} ->
        document = Cursor.place(state.document, position)
        {:reply, {:ok, Document.cursor(document)}, %{state | document: document}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec current_fingerprint(state(), non_neg_integer()) :: binary()
  defp current_fingerprint(state, version) do
    saved = if version == 0 and not BufState.dirty?(state), do: BufState.file_hash(state)
    saved || Persistence.content_fingerprint(Document.content(state.document))
  end

  @spec resolve_byte_position(state(), non_neg_integer(), Document.position()) ::
          {:ok, Document.position()} | {:error, :stale | :position_out_of_range}
  defp resolve_byte_position(state, expected_version, {line, column}) do
    resolve_byte_position_for(state, BufState.version(state), expected_version, line, column)
  end

  @spec resolve_byte_position_for(
          state(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {:ok, Document.position()} | {:error, :stale | :position_out_of_range}
  defp resolve_byte_position_for(_state, actual_version, expected_version, _line, _column)
       when actual_version != expected_version,
       do: {:error, :stale}

  defp resolve_byte_position_for(state, _actual_version, _expected_version, line, column) do
    case Document.line_at(state.document, line) do
      text when is_binary(text) ->
        if column <= byte_size(text) and Cursor.caret_boundary?(text, column),
          do: {:ok, {line, column}},
          else: {:error, :position_out_of_range}

      nil ->
        {:error, :position_out_of_range}
    end
  end

  @spec resolve_utf16_position(
          state(),
          non_neg_integer(),
          pos_integer(),
          non_neg_integer()
        ) ::
          {:ok, Document.position()}
          | {:error, :stale | :line_out_of_range | :column_out_of_range | :column_not_boundary}
  defp resolve_utf16_position(state, expected_version, line, column) do
    resolve_utf16_position_for(
      {state, BufState.version(state), Document.line_count(state.document)},
      expected_version,
      line,
      column
    )
  end

  @spec resolve_utf16_position_for(
          {state(), non_neg_integer(), pos_integer()},
          non_neg_integer(),
          pos_integer(),
          non_neg_integer()
        ) ::
          {:ok, Document.position()}
          | {:error, :stale | :line_out_of_range | :column_out_of_range | :column_not_boundary}
  defp resolve_utf16_position_for(
         {_state, actual_version, _line_count},
         expected_version,
         _line,
         _column
       )
       when expected_version != actual_version,
       do: {:error, :stale}

  defp resolve_utf16_position_for(
         {_state, _actual_version, line_count},
         _expected_version,
         line,
         _column
       )
       when line > line_count,
       do: {:error, :line_out_of_range}

  defp resolve_utf16_position_for(
         {state, _actual_version, _line_count},
         _version,
         one_based_line,
         utf16_column
       ) do
    zero_based_line = one_based_line - 1
    line_text = Document.line_at(state.document, zero_based_line)

    case PositionEncoding.exact_byte_column(line_text, utf16_column, :utf16) do
      {:ok, byte_column} -> exact_caret_position(line_text, zero_based_line, byte_column)
      {:error, reason} -> {:error, reason}
    end
  end

  @spec exact_caret_position(String.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, Document.position()} | {:error, :column_not_boundary}
  defp exact_caret_position(line_text, line, column) do
    if Cursor.caret_boundary?(line_text, column),
      do: {:ok, {line, column}},
      else: {:error, :column_not_boundary}
  end

  # Gives the result `Minga.Core.Unicode.position_at_byte_offset/2` gives over the document's lines, without
  # splitting the document: an offset past the end lands on column 0 of the final line.
  @spec grapheme_position_at_byte(Document.t(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()}
  defp grapheme_position_at_byte(document, byte_offset) do
    if byte_offset > Document.content_byte_size(document) do
      {Document.line_count(document) - 1, 0}
    else
      {line, byte_column} = Document.offset_to_position(document, byte_offset)
      {line, Unicode.grapheme_col(Lines.fetch(document, line) || "", byte_column)}
    end
  end

  @spec open_file_reply(state(), String.t()) :: {:reply, term(), state()}
  defp open_file_reply(state, file_path) do
    case Persistence.read_content(state, file_path) do
      {:ok, text} when is_binary(text) ->
        if Unicode.valid_utf8?(text) do
          state = leave_file_swap(state)
          first_line = text |> String.split("\n", parts: 2) |> List.first("")
          filetype = Language.detect_filetype_from_content(file_path, first_line)

          {mtime, size} = Persistence.file_metadata(state, file_path)

          document = Document.new(text)

          new_state =
            %{
              BufState.open_saved_content(state, file_path, {mtime, size}, text)
              | document: document,
                filetype: filetype,
                options: reseed_options(state, filetype),
                decorations: Decorations.new(),
                local_marks: %{},
                line_traversals: Map.new(state.line_traversals, fn {ref, _} -> {ref, nil} end),
                undo_history: UndoHistory.reset(state.undo_history, document)
            }
            |> publish_change_log(ChangeLog.clear(state.change_log))

          new_state =
            new_state |> take_kept_swap() |> rebuild_conflict_index() |> reconcile_kept()

          unregister_path(state)

          register_path(
            new_state.storage,
            new_state.buffer_type,
            file_path,
            new_state.swap.directory
          )

          broadcast_buffer_path_changed(state.file_path, new_state)
          defer_filetype_changed(state, new_state)

          # The buffer now holds another file, whose text no subscriber has seen: there is no old text to describe a
          # change from. The cleared change log's sequence reaches every subscriber that keeps one as an unknown change.
          defer_buffer_changed(new_state, nil, EditSource.unknown())

          {:reply, :ok, new_state}
        else
          {:reply, {:error, :binary_file}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec retarget_path_reply(state(), String.t(), String.t()) ::
          {:reply, :ok, state()} | {:error, :destination_open}
  defp retarget_path_reply(state, old_path, new_path) do
    with :ok <- reserve_retarget_path(state.storage, new_path) do
      state = retarget_file_swap(state, new_path)
      broadcast_buffer_path_changed(old_path, state)
      {:reply, :ok, state}
    end
  end

  @spec prepare_save_intent(state(), String.t(), boolean()) ::
          {:ok, SaveIntent.t()} | {:error, term()}
  defp prepare_save_intent(state, target, overwrite) do
    if Persistence.same_file?(state, state.file_path, target) do
      {:ok, SaveIntent.current_file(target, state.file_path, overwrite, self())}
    else
      with :ok <- destination_available(state.storage, target) do
        prepare_other_save_intent(state, target, overwrite)
      end
    end
  end

  @spec prepare_other_save_intent(state(), String.t(), boolean()) ::
          {:ok, SaveIntent.t()} | {:error, term()}
  defp prepare_other_save_intent(state, target, true) do
    {:ok, SaveIntent.overwrite(target, self(), state.file_path)}
  end

  defp prepare_other_save_intent(state, target, false) do
    case Persistence.file_info(state, target) do
      {:ok, _stat} -> {:error, :file_exists}
      {:error, :enoent} -> {:ok, SaveIntent.absent(target, self(), state.file_path)}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec save_as_reply(state(), SaveIntent.t()) :: {:reply, term(), state()}
  defp save_as_reply(state, %SaveIntent{} = intent) do
    if origin_path_matches?(state, intent.origin_path) do
      save_as_with_matching_origin(state, intent)
    else
      {:reply, {:error, :stale}, state}
    end
  end

  @spec save_as_with_matching_origin(state(), SaveIntent.t()) :: {:reply, term(), state()}
  defp save_as_with_matching_origin(state, %SaveIntent{expectation: :current_file} = intent) do
    if Persistence.same_file?(state, state.file_path, intent.target) do
      save_current_intent_reply(state, intent)
    else
      {:reply, {:error, :stale}, state}
    end
  end

  defp save_as_with_matching_origin(state, %SaveIntent{} = intent) do
    content = Document.content(state.document)

    case Persistence.write_content(state, intent.target, content, write_policy(intent)) do
      :ok ->
        {new_mtime, new_size} = Persistence.file_metadata(state, intent.target)
        state = leave_file_swap(state)
        unregister_path(state)
        register_path(state.storage, state.buffer_type, intent.target, state.swap.directory)

        first_line = content |> String.split("\n", parts: 2) |> List.first("")
        filetype = Language.detect_filetype_from_content(intent.target, first_line)

        new_state = BufState.adopt_saved_path(state, intent.target, filetype)
        new_state = %{new_state | options: reseed_options(new_state, filetype)}
        new_state = mark_saved(new_state, {new_mtime, new_size}, content)
        broadcast_buffer_saved(new_state, intent.target)
        broadcast_buffer_path_changed(state.file_path, new_state)
        defer_filetype_changed(state, new_state)

        {:reply, :ok, new_state, {:continue, :retry_minga_waits}}

      {:error, :eexist} ->
        {:reply, {:error, :file_exists}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec save_current_intent_reply(state(), SaveIntent.t()) :: {:reply, term(), state()}
  defp save_current_intent_reply(state, %SaveIntent{overwrite: true, target: target}),
    do: save_file_reply(state, target)

  defp save_current_intent_reply(state, %SaveIntent{overwrite: false}) do
    save_current_reply(state)
  end

  @spec write_policy(SaveIntent.t()) :: Persistence.write_policy()
  defp write_policy(%SaveIntent{overwrite: false, expectation: :absent}), do: :exclusive_create
  defp write_policy(%SaveIntent{overwrite: true, expectation: :any}), do: :replace

  @spec validate_save_intent(state(), SaveIntent.t()) ::
          :ok | {:error, :invalid_save_intent | :stale}
  defp validate_save_intent(state, intent) do
    with :ok <- SaveIntent.validate(intent, self()) do
      if origin_path_matches?(state, intent.origin_path) and
           target_matches_expectation?(state, intent) do
        :ok
      else
        {:error, :stale}
      end
    end
  end

  @spec target_matches_expectation?(state(), SaveIntent.t()) :: boolean()
  defp target_matches_expectation?(state, %SaveIntent{expectation: :current_file, target: target}) do
    Persistence.same_file?(state, state.file_path, target)
  end

  defp target_matches_expectation?(_state, %SaveIntent{}), do: true

  @spec origin_path_matches?(state(), SaveIntent.origin_path()) :: boolean()
  defp origin_path_matches?(%{file_path: nil}, nil), do: true
  defp origin_path_matches?(%{file_path: nil}, _origin_path), do: false
  defp origin_path_matches?(%{file_path: _current_path}, nil), do: false

  defp origin_path_matches?(%{file_path: current_path} = state, origin_path) do
    Persistence.same_file?(state, current_path, origin_path)
  end

  @spec save_as_if_current_version(state(), non_neg_integer(), SaveIntent.t(), keyword()) ::
          {:reply, term(), state()}
  defp save_as_if_current_version(state, expected_version, intent, opts) do
    if BufState.version(state) == expected_version and
         check_expected_save_path(state, opts) == :ok do
      save_as_admitted(state, intent, opts)
    else
      {:reply, {:error, :stale}, state}
    end
  end

  @spec save_as_admitted(state(), SaveIntent.t(), keyword()) :: {:reply, term(), state()}
  defp save_as_admitted(state, %SaveIntent{expectation: :current_file} = intent, opts),
    do: transform_and_save_as(state, intent, opts)

  defp save_as_admitted(state, intent, opts) do
    admitted_reply(state, intent.target, fn ->
      with :ok <- destination_available(state.storage, intent.target) do
        transform_and_save_as(state, intent, opts)
      end
    end)
  end

  @spec transform_and_save_as(state(), SaveIntent.t(), keyword()) :: {:reply, term(), state()}
  defp transform_and_save_as(state, intent, opts) do
    case apply_save_transforms(state, opts) do
      {:ok, state} -> save_as_reply(state, intent)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @spec save_if_current_version(state(), non_neg_integer(), keyword()) :: tuple()
  defp save_if_current_version(state, expected_version, opts) do
    if BufState.version(state) == expected_version do
      case apply_save_transforms(state, opts) do
        {:ok, state} -> save_current_reply(state)
        {:error, reason} -> {:reply, {:error, reason}, state}
      end
    else
      {:reply, {:error, :stale}, state}
    end
  end

  @spec check_expected_save_path(state(), keyword()) :: :ok | {:error, :stale}
  defp check_expected_save_path(state, opts) do
    case Keyword.fetch(opts, :expected_path) do
      :error -> :ok
      {:ok, path} when path == state.file_path -> :ok
      {:ok, _other} -> {:error, :stale}
    end
  end

  defp apply_save_transforms(state, opts) do
    trim = Keyword.get(opts, :trim_trailing_whitespace, false)
    final_newline = Keyword.get(opts, :insert_final_newline, false)

    if trim or final_newline do
      content = Document.content(state.document)
      transformed = Minga.Editing.apply_save_transforms(content, trim, final_newline)

      cond do
        transformed == content -> {:ok, state}
        state.read_only -> {:error, :read_only}
        true -> {:ok, replace_content_state(state, transformed, :save_transform)}
      end
    else
      {:ok, state}
    end
  end

  @spec check_reject_save_version(state(), non_neg_integer(), task_reject_offer()) ::
          :ok | {:error, :stale_review}
  defp check_reject_save_version(state, version, offer) do
    if BufState.version(state) == version and
         (version != offer.version or live_task_reject?(state, offer)),
       do: :ok,
       else: {:error, :stale_review}
  end

  @spec save_task_reject_reply(state(), task_reject_offer(), keyword()) :: tuple()
  defp save_task_reject_reply(state, offer, opts) do
    case apply_save_transforms(state, opts) do
      {:ok, transformed} ->
        save_transformed_task_reject(transformed, offer, Keyword.get(opts, :drop_minga_waits, []))

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec save_transformed_task_reject(state(), task_reject_offer(), [Author.id()]) :: tuple()
  defp save_transformed_task_reject(state, offer, drop_tasks) do
    case reissue_task_reject(state, offer) do
      {:ok, _exact} ->
        state = Enum.reduce(drop_tasks, state, &drop_task_waits/2)

        state |> save_current_reply() |> reissue_saved_task_reject(offer)

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  @spec reissue_saved_task_reject(tuple(), task_reject_offer()) :: tuple()
  defp reissue_saved_task_reject({:reply, :ok, saved, continuation}, offer) do
    reply =
      with {:ok, target} <- reissue_task_reject(saved, offer),
           do: {:ok, task_reject_offer(saved, target, false)}

    {:reply, reply, saved, continuation}
  end

  defp reissue_saved_task_reject(error, _offer), do: error

  defp save_current_reply(%{buffer_type: bt} = state) when bt in [:nofile, :nowrite] do
    {:reply, {:error, :buffer_not_saveable}, state}
  end

  defp save_current_reply(%{file_path: nil} = state) do
    {:reply, {:error, :no_file_path}, state}
  end

  defp save_current_reply(state) do
    {disk_mtime, disk_size} = Persistence.file_metadata(state, state.file_path)

    if Persistence.changed_since_saved?(state, disk_mtime, disk_size) do
      {:reply, {:error, :file_changed}, state}
    else
      save_file_reply(state, state.file_path)
    end
  end

  @spec save_file_reply(state(), String.t()) ::
          {:reply, :ok, state(), {:continue, :retry_minga_waits}}
          | {:reply, {:error, term()}, state()}
  defp save_file_reply(state, path) do
    content = Document.content(state.document)
    write = fn -> Persistence.write_content(state, path, content) end

    case write_and_mark_saved(state, path, content, write) do
      {:ok, new_state} ->
        broadcast_buffer_saved(new_state, path)
        {:reply, :ok, new_state, {:continue, :retry_minga_waits}}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  # Takes the file's text as the new saved text.
  # The difference is a history edit, never a reset (ADR-0012, decision 10).
  defp external_change_reply(state, disk_metadata) do
    case Persistence.read_content(state, state.file_path) do
      {:error, reason} ->
        {:reply, {:error, reason}, state}

      {:ok, content} ->
        external_change_content_reply(state, disk_metadata, content)
    end
  end

  defp external_change_content_reply(state, disk_metadata, content) do
    case Persistence.file_metadata(state, state.file_path) do
      metadata when metadata != disk_metadata ->
        {:reply, {:error, :stale}, state}

      _ ->
        unchanged? =
          is_binary(BufState.file_hash(state)) and
            Persistence.content_fingerprint(content) == BufState.file_hash(state)

        cond do
          unchanged? ->
            {:reply, :unchanged, BufState.acknowledge_disk_metadata(state, disk_metadata)}

          BufState.dirty?(state) ->
            {:reply, :conflict, state}

          true ->
            reload_disk_reply(state, {:ok, content}, disk_metadata, :reloaded)
        end
    end
  end

  defp reload_disk_reply(state, disk, metadata, success) do
    case reloadable(disk) do
      {:ok, text} ->
        {:reply, success, reload_text(state, text, metadata), {:continue, :retry_minga_waits}}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  @spec file_snapshot_identity(state()) :: Minga.Buffer.TextSnapshot.identity()
  defp file_snapshot_identity(state),
    do: {state.file_path, BufState.version(state), ChangeLog.sequence(state.change_log)}

  @spec reload_text(state(), binary()) :: state()
  defp reload_text(state, text), do: reload_text(state, text, nil)

  @spec reload_text(state(), binary(), {integer(), non_neg_integer()} | nil) :: state()
  defp reload_text(state, text, metadata) do
    {line, col} = Document.cursor(state.document)
    new_buf = Document.new(text)
    line_count = Document.line_count(new_buf)
    clamped_line = min(line, line_count - 1)

    clamped_col =
      case Lines.slice(new_buf, clamped_line, 1) do
        [row] ->
          # col is a byte offset; clamp to last valid grapheme boundary
          Unicode.clamp_to_grapheme_boundary(row, min(col, byte_size(row)))

        _ ->
          0
      end

    new_buf = Cursor.place(new_buf, {clamped_line, clamped_col})
    first_line = text |> String.split("\n", parts: 2) |> List.first("")
    filetype = Language.detect_filetype_from_content(state.file_path, first_line)

    {new_mtime, new_size} = metadata || Persistence.file_metadata(state, state.file_path)

    new_state = %{
      BufState.accept_saved_content(state, {new_mtime, new_size}, text)
      | document: new_buf,
        filetype: filetype,
        options: reseed_options(state, filetype),
        undo_history: reload_history(state, new_buf, text),
        decorations: Decorations.new()
    }

    new_state =
      new_state
      |> checkpoint_saved(text)
      |> rebuild_conflict_index()
      |> record_replacement(state)

    defer_content_replaced(new_state)
    defer_filetype_changed(state, new_state)
    new_state
  end

  # ── Minga's writes (ADR-0012, decisions 3, 7 and 10) ──

  @typep minga_request ::
           {FileMutation.expectation(), FileMutation.operation(), FileMutation.identity(),
            checked_write()}
  @typep minga_reply :: {:ok, FileMutation.Receipt.t()} | {:error, term()}
  @typep checked_write :: {FileMutation.target() | nil, Admission.t() | nil}
  @typep disk_operation :: :replace | :create | :delete
  @typep disk_result :: {:written, Minga.Buffer.SaveState.metadata()} | :deleted

  # Every check and write happens inside this one call, so no keystroke can land between a check and the write.
  # A buffer with your unsaved edits answers `{:wait, read}` instead: the caller parks the request.
  # So does a buffer that has edits waiting already, so a later request never runs ahead of an earlier one.
  @spec minga_write(state(), minga_request(), BufState.edit_source()) ::
          {minga_reply(), state()} | {:wait, FileMutation.source()}
  defp minga_write(state, {expected, operation, identity, {target, _} = checked}, source) do
    read = buffer_source(state)
    generation = mutation_generation(identity, state)

    with :ok <- check_minga_target(state.file_path, target, :admit),
         :ok <- writable_by_minga(state),
         {:ok, new, geometry} <-
           FileMutation.prepare(read, generation, identity, expected, operation) do
      if BufState.dirty?(state) or not MingaWaits.empty?(state.minga_waits),
        do: {:wait, read},
        else: write_checked(state, {read, operation, checked}, {new, geometry}, source, :first)
    else
      {:error, _reason} = error -> {error, state}
    end
  end

  @spec check_minga_target(
          String.t() | nil,
          FileMutation.target() | nil,
          FileMutation.target_phase()
        ) ::
          :ok | {:error, :write_target_changed | :ambiguous_file_owner}
  defp check_minga_target(_path, nil, _phase), do: :ok

  defp check_minga_target(path, {original, resolve}, phase) do
    case resolve.(path, phase) do
      {:ok, ^original} -> :ok
      {:error, :ambiguous_file_owner} = error -> error
      _changed -> {:error, :write_target_changed}
    end
  end

  # Only you can decide recovered text, so Minga is refused at once instead of waiting (ADR-0012, decision 13).
  @spec writable_by_minga(state()) :: :ok | {:error, :recovered_unsaved_text}
  defp writable_by_minga(%{swap: %{held_for_recovery: true}}),
    do: {:error, :recovered_unsaved_text}

  defp writable_by_minga(_state), do: :ok

  # ── Minga's edits that wait for your save (ADR-0012, decisions 4 and 5) ──

  @spec drop_task_waits(Author.id(), state()) :: state()
  defp drop_task_waits(task_id, state) when is_binary(task_id) do
    {dropped, parked} = MingaWaits.drop_task(state.minga_waits, task_id)
    Enum.each(dropped, &answer_minga_wait(&1, {:error, :stopped_while_waiting}))
    %{state | minga_waits: parked}
  end

  # Runs after a save, a reload or an auto-save tick. Retries only once nothing of yours is unsaved.
  @spec retry_minga_waits(state()) :: state()
  defp retry_minga_waits(state) do
    if MingaWaits.empty?(state.minga_waits) or BufState.dirty?(state) or
         state.swap.held_for_recovery do
      state
    else
      {waits, parked} = MingaWaits.take_all(state.minga_waits)
      Enum.reduce(waits, %{state | minga_waits: parked}, &retry_minga_wait/2)
    end
  end

  # The revision Minga read no longer holds (each keystroke changed the version), so the request is prepared
  # again against the text now. A caller whose DOWN is already queued has stopped, so its edit is never made
  # (ADR-0012, decision 12).
  @spec retry_minga_wait(MingaWaits.wait(), state()) :: state()
  defp retry_minga_wait(wait, state) do
    if Process.demonitor(wait.monitor, [:flush, :info]) do
      {reply, state} = rewrite_after_wait(state, wait)
      answer_minga_wait(wait, reply)
      state
    else
      state
    end
  end

  @spec rewrite_after_wait(state(), MingaWaits.wait()) :: {minga_reply(), state()}
  defp rewrite_after_wait(%{file_path: path} = state, %{path: path} = wait) do
    now = buffer_source(state)

    {target, _admission} = wait.checked

    with :ok <- check_minga_target(state.file_path, target, :recheck),
         {:ok, new, geometry} <- FileMutation.rebase(wait.read, now, wait.operation),
         {{:ok, receipt}, state} <-
           write_checked(
             state,
             {now, wait.operation, wait.checked},
             {new, geometry},
             wait.source,
             :first
           ) do
      {{:ok, FileMutation.Receipt.after_wait(receipt)}, state}
    else
      {:error, reason} -> {{:error, after_wait_reason(reason)}, state}
      {{:error, reason}, state} -> {{:error, after_wait_reason(reason)}, state}
    end
  end

  # The buffer holds another file now (save as, a rename), so the file Minga read is not this buffer's text.
  defp rewrite_after_wait(state, _wait), do: {{:error, :changed_while_waiting}, state}

  # A refusal because the text no longer fits the request is the text changing while Minga waited.
  @spec after_wait_reason(term()) :: term()
  defp after_wait_reason(reason)
       when reason in [:stale_revision, :enoent, :already_exists, :file_changed],
       do: :changed_while_waiting

  defp after_wait_reason({:edit_failed, _index, _reason}), do: :changed_while_waiting
  defp after_wait_reason(reason), do: reason

  @spec answer_minga_wait(MingaWaits.wait(), minga_reply()) :: :ok
  defp answer_minga_wait(%{reply_to: reply_to, monitor: monitor}, reply) do
    Process.demonitor(monitor, [:flush])
    send(reply_to, {reply_to, reply})
    :ok
  end

  # A buffer that stops refuses every request still waiting, so no caller waits on a buffer that is gone.
  @spec refuse_minga_waits(state()) :: state()
  defp refuse_minga_waits(state) do
    {waits, parked} = MingaWaits.take_all(state.minga_waits)
    Enum.each(waits, &answer_minga_wait(&1, {:error, :buffer_stopped}))
    %{state | minga_waits: parked}
  end

  # The file as this clean buffer holds it: its text, or `:enoent` when the buffer has no saved text on disk.
  @spec buffer_source(state()) :: FileMutation.source()
  defp buffer_source(state) do
    if BufState.file_hash(state) == nil,
      do: {:error, :enoent},
      else: {:ok, Document.content(state.document)}
  end

  @spec write_checked(
          state(),
          {FileMutation.source(), FileMutation.operation(), checked_write()},
          {binary() | :deleted, FileMutation.geometry()},
          BufState.edit_source(),
          :first | :retry
        ) :: {minga_reply(), state()}
  defp write_checked(
         state,
         {read, _operation, {target, admission}} = request,
         prepared,
         source,
         attempt
       ) do
    {entry, backing} = if target, do: elem(target, 0), else: {state.file_path, state.file_path}

    case disk_state(state, backing) do
      :same ->
        case check_minga_target(state.file_path, target, :recheck) do
          :ok ->
            commit_minga_write(
              state,
              read,
              prepared,
              source,
              {entry, backing},
              {target, admission}
            )

          {:error, _reason} = error ->
            {error, state}
        end

      {:changed, disk} ->
        changed_on_disk(state, request, disk, source, attempt)

      {:error, _reason} = error ->
        {error, state}
    end
  end

  # Compares the file with the last saved text by content digest, not by mtime and size as a save does.
  @spec disk_state(state(), String.t() | nil) ::
          :same | {:changed, FileMutation.source()} | {:error, term()}
  defp disk_state(state, backing \\ nil) do
    saved = BufState.file_hash(state)

    case Persistence.read_content(state, backing || state.file_path) do
      {:ok, bytes} ->
        if Persistence.content_fingerprint(bytes) == saved,
          do: :same,
          else: {:changed, {:ok, bytes}}

      {:error, :enoent} ->
        if saved == nil, do: :same, else: {:changed, {:error, :enoent}}

      {:error, _reason} = error ->
        error
    end
  end

  # The file changed outside Minga: take it as a history edit, then try once more against the text now.
  # The reload stays even when the retry refuses, because it is what the file holds.
  @spec changed_on_disk(
          state(),
          {FileMutation.source(), FileMutation.operation(), checked_write()},
          FileMutation.source(),
          BufState.edit_source(),
          :first | :retry
        ) :: {minga_reply(), state()}
  defp changed_on_disk(state, _request, _disk, _source, :retry),
    do: {{:error, :file_changed}, state}

  defp changed_on_disk(state, {read, operation, target}, disk, source, :first) do
    case reloadable(disk) do
      {:ok, text} ->
        reloaded = reload_text(state, text)
        now = buffer_source(reloaded)

        case FileMutation.rebase(read, now, operation) do
          {:ok, new, geometry} ->
            write_checked(reloaded, {now, operation, target}, {new, geometry}, source, :retry)

          {:error, _reason} = error ->
            {error, reloaded}
        end

      {:error, _reason} = error ->
        {error, state}
    end
  end

  @spec reloadable(FileMutation.source()) :: {:ok, binary()} | {:error, term()}
  defp reloadable({:ok, text}) do
    if Unicode.valid_utf8?(text), do: {:ok, text}, else: {:error, :binary_file}
  end

  defp reloadable({:error, _reason} = error), do: error

  @spec commit_minga_write(
          state(),
          FileMutation.source(),
          {binary() | :deleted, FileMutation.geometry()},
          BufState.edit_source(),
          FileMutation.destination(),
          checked_write()
        ) :: {minga_reply(), state()}
  defp commit_minga_write(
         state,
         read,
         {new, geometry},
         source,
         target,
         {checked, admission}
       ) do
    path = committed_local_destination(state.storage, checked)
    receipt = FileMutation.Receipt.committed(read, new, path)

    case disk_operation(read, new) do
      {content, :replace} when content == elem(read, 1) ->
        # The file already holds this text, so there is nothing to write.
        {{:ok, receipt}, state}

      disk_edit ->
        case EffectAdmission.claim(admission) do
          :ok ->
            state
            |> write_admitted_minga_edit(
              target,
              disk_edit,
              source,
              geometry,
              disk_check(state, checked)
            )
            |> report_minga_write(target, source, admission, receipt)

          {:error, :stopped} = error ->
            {error, state}
        end
    end
  end

  @spec committed_local_destination(BufState.storage(), FileMutation.target() | nil) ::
          String.t() | nil
  defp committed_local_destination(:local, {{entry, _backing}, _resolve}), do: entry
  defp committed_local_destination(_storage, _checked), do: nil

  @spec report_minga_write(
          {:ok, state()} | {:error, term(), state()},
          FileMutation.destination(),
          BufState.edit_source(),
          Admission.t() | nil,
          FileMutation.Receipt.t()
        ) :: {minga_reply(), state()}
  defp report_minga_write({:ok, next}, {entry, backing}, source, admission, receipt) do
    EffectAdmission.settled(admission, :written)

    if entry == backing, do: broadcast_buffer_saved(next, next.file_path, written_by(source))

    {{:ok, receipt}, next}
  end

  defp report_minga_write({:error, reason, previous}, _target, _source, admission, _receipt) do
    EffectAdmission.settled(admission, {:error, reason})
    {{:error, reason}, previous}
  end

  @spec write_admitted_minga_edit(
          state(),
          FileMutation.destination(),
          {binary(), disk_operation()},
          BufState.edit_source(),
          FileMutation.geometry(),
          keyword()
        ) :: {:ok, state()} | {:error, term(), state()}
  defp write_admitted_minga_edit(
         state,
         {entry, backing},
         {_content, :delete},
         _source,
         _geometry,
         opts
       )
       when entry != backing do
    # Unlinking an alias changes the directory entry, not the document owned by this buffer.
    case write_disk(state, {entry, "", :delete}, opts) do
      {:ok, :deleted} -> {:ok, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp write_admitted_minga_edit(
         state,
         {entry, entry},
         {content, operation},
         source,
         geometry,
         opts
       ) do
    base = revoke_swap_writes(state)
    staged = stage_minga_edit(base, {content, operation}, source, geometry)

    write_minga_file(staged, base, {entry, content, operation}, source, opts)
  end

  @spec disk_check(state(), FileMutation.target() | nil) :: keyword()
  defp disk_check(_state, nil), do: []

  defp disk_check(%{file_path: path}, target),
    do: [before_commit: fn -> check_minga_target(path, target, :recheck) end]

  @spec disk_operation(FileMutation.source(), binary() | :deleted) ::
          {binary(), disk_operation()}
  defp disk_operation(_read, :deleted), do: {"", :delete}
  defp disk_operation({:error, :enoent}, content), do: {content, :create}
  defp disk_operation({:ok, _before}, content), do: {content, :replace}

  # The whole next state, history included, without effects: nothing is broadcast and no timer starts until the
  # file is written, so a refusal can reply with the buffer exactly as it was.
  @spec stage_minga_edit(
          state(),
          {binary(), disk_operation()},
          BufState.edit_source(),
          FileMutation.geometry()
        ) :: state()
  defp stage_minga_edit(state, {content, operation}, source, geometry) do
    document =
      content
      |> Document.new()
      |> Document.move_to(Document.cursor(state.document))

    patches =
      if unchanged_replacement?(state, document),
        do: existence_patches(state.document, operation),
        else: replacement_patches(state.document, document, geometry)

    case patches do
      [] ->
        keep_unchanged_content(state, document)

      [_ | _] ->
        state
        |> record_replacement(document, source, patches, :direct, geometry)
        |> mark_created(operation)
        |> BufState.mark_dirty()
        |> Map.put(:decorations, Decorations.new())
    end
  end

  # A reject of the step that created the file deletes it again when nothing is left in it (ADR-0012, decision 6).
  @spec mark_created(state(), disk_operation()) :: state()
  defp mark_created(state, :create),
    do: %{state | undo_history: UndoHistory.mark_created(state.undo_history)}

  defp mark_created(state, _replace_or_delete), do: state

  # Creating or deleting an empty file changes no text, but it is still Minga's step to review and reject.
  # One empty patch records it as one Minga undo entry with no bytes.
  @spec existence_patches(Document.t(), disk_operation()) :: [UndoPatch.t()]
  defp existence_patches(_document, :replace), do: []

  defp existence_patches(document, _create_or_delete),
    do: [UndoPatch.replacement(0, "", "", Document.cursor(document))]

  # With a review record, the checkpoint for the new text is written as pending before the file and promoted after.
  # A run that stops between the writes finds a checkpoint for whichever text the file holds.
  # Unlike your save, a failed pending write refuses: Minga's change never reaches disk without its record.
  @spec write_minga_file(
          state(),
          state(),
          {String.t(), binary(), disk_operation()},
          BufState.edit_source(),
          keyword()
        ) ::
          {:ok, state()} | {:error, term(), state()}
  defp write_minga_file(staged, base, {_entry, content, _operation} = edit, source, opts) do
    if review_swap?(staged) do
      {next, _saved} = capture_saved_review(staged, content)

      with :ok <- write_pending_minga_record(base, next),
           {:ok, disk} <- write_disk(base, edit, opts) do
        {:ok, settle_minga_write(next, base, {disk, content}, source, :promote)}
      else
        {:error, {:pending_checkpoint_failed, _reason} = reason} ->
          {:error, reason, base}

        {:error, reason} ->
          {:error, reason, drop_pending_checkpoint(base)}
      end
    else
      case write_disk(base, edit, opts) do
        {:ok, disk} ->
          {:ok, settle_minga_write(staged, base, {disk, content}, source, :checkpoint)}

        {:error, reason} ->
          {:error, reason, base}
      end
    end
  end

  # The buffer was clean, so its record keeps the committed checkpoint and gains the pending one, and no unsaved text.
  @spec write_pending_minga_record(state(), state()) ::
          :ok | {:error, {:pending_checkpoint_failed, term()}}
  defp write_pending_minga_record(base, next) do
    case write_clean_record(base.file_path, base.swap, SwapState.committed(next.swap)) do
      :ok -> :ok
      {:error, reason} -> {:error, {:pending_checkpoint_failed, reason}}
    end
  end

  @spec write_disk(state(), {String.t(), binary(), disk_operation()}, keyword()) ::
          {:ok, disk_result()} | {:error, term()}
  defp write_disk(state, {entry, content, :replace}, opts),
    do: written(state, entry, Persistence.write_content(state, entry, content, :replace, opts))

  # A file made outside Minga after the disk check is never replaced: the exclusive create fails, as a create
  # into an existing file does.
  defp write_disk(state, {entry, content, :create}, opts) do
    case Persistence.write_content(state, entry, content, :exclusive_create, opts) do
      {:error, :eexist} -> {:error, :already_exists}
      result -> written(state, entry, result)
    end
  end

  defp write_disk(state, {entry, _content, :delete}, opts) do
    with :ok <- LocalWriter.check_commit(opts),
         :ok <- Persistence.delete_content(state, entry),
         do: {:ok, :deleted}
  end

  @spec written(state(), String.t(), :ok | {:error, term()}) ::
          {:ok, disk_result()} | {:error, term()}
  defp written(state, entry, :ok),
    do: {:ok, {:written, Persistence.file_metadata(state, entry)}}

  defp written(_state, _entry, {:error, _reason} = error), do: error

  # The file holds the staged text now, so the edit's effects run: change events, the saved point, the record.
  @spec settle_minga_write(
          state(),
          state(),
          {disk_result(), binary()},
          BufState.edit_source(),
          :promote | :checkpoint
        ) :: state()
  defp settle_minga_write(next, base, {disk, content}, source, record) do
    next
    |> mark_disk_saved(disk, content)
    |> record_installed(base, EditSource.from_undo_source(source))
    |> settle_record(record, content)
    |> finish_saved(content)
  end

  @spec mark_disk_saved(state(), disk_result(), binary()) :: state()
  defp mark_disk_saved(state, {:written, metadata}, content),
    do: BufState.mark_saved(state, metadata, content)

  defp mark_disk_saved(state, :deleted, _content), do: BufState.mark_deleted(state)

  @spec settle_record(state(), :promote | :checkpoint, binary()) :: state()
  defp settle_record(state, :promote, _content) do
    saved = state.swap.saved

    state
    |> revoke_swap_writes()
    |> publish_saved_checkpoint(saved)
  end

  defp settle_record(state, :checkpoint, content), do: checkpoint_saved(state, content)

  # ── Rejects restore the file (ADR-0012, decision 6) ──

  @typep reject_outcome ::
           {:ok, Restore.t(), UndoHistory.t(), term(), (state() -> :ok)}
           | {:refused, term(), state()}
  @typep reject_install :: (state(), Restore.t(), UndoHistory.t(), term() ->
                              {:reply, term(), state()})

  # A reject in a clean file buffer writes the file in the same order as a Minga edit (decision 7): the disk check,
  # reloading as a history edit when the file changed outside Minga, then the whole next state, the pending
  # checkpoint, the atomic write and its promotion. A buffer with unsaved edits of yours only changes its text, as
  # before, so a reject never writes your unsaved text: the editor saves first.
  @spec reject_to_disk(state(), (state() -> reject_outcome()), reject_install(), keyword()) ::
          {:reply, term(), state()}
  defp reject_to_disk(state, compute, install, opts \\ []) do
    if writes_rejects?(state) do
      with {:ok, ready} <- disk_ready(state),
           {:ok, restore, history, reply, done} <- compute.(ready) do
        write_reject(ready, {restore, history}, reply, done, opts)
      else
        {:refused, reply, refused} -> {:reply, reply, refused}
      end
    else
      case compute.(state) do
        {:ok, restore, history, reply, done} ->
          {:reply, _reply, next} = result = install.(state, restore, history, reply)
          done.(next)
          result

        {:refused, reply, refused} ->
          {:reply, reply, refused}
      end
    end
  end

  @spec writes_rejects?(state()) :: boolean()
  defp writes_rejects?(%{buffer_type: :file, file_path: path, read_only: false} = state)
       when is_binary(path),
       do: not BufState.dirty?(state) and not state.swap.held_for_recovery

  defp writes_rejects?(_state), do: false

  # The file changed outside Minga: the buffer takes it as a history edit first, so the reject starts from the text
  # on disk. The reload stays even when the reject is then refused.
  @spec disk_ready(state()) :: {:ok, state()} | {:refused, {:error, term()}, state()}
  defp disk_ready(state) do
    with {:changed, disk} <- disk_state(state),
         {:ok, text} <- reloadable(disk) do
      {:ok, reload_text(state, text)}
    else
      :same -> {:ok, state}
      {:error, _reason} = error -> {:refused, error, state}
    end
  end

  @spec write_reject(state(), {Restore.t(), UndoHistory.t()}, term(), (state() -> :ok), keyword()) ::
          {:reply, term(), state()}
  defp write_reject(state, {restore, history}, reply, done, opts) do
    base = revoke_swap_writes(state)
    staged = restore_candidate(base, restore, history)
    content = Document.content(staged.document)
    operation = reject_disk_operation(base, staged, content)

    case write_minga_file(
           staged,
           base,
           {base.file_path, content, operation},
           restore.source,
           opts
         ) do
      {:ok, next} ->
        broadcast_buffer_saved(next, next.file_path)
        publish_review_changed(next)
        done.(next)
        {:reply, reply, next}

      {:error, reason, previous} ->
        {:reply, {:error, reason}, previous}
    end
  end

  # A rejected deletion writes the file back; a rejected creation deletes it, but only when nothing is left in it.
  @spec reject_disk_operation(state(), state(), binary()) :: disk_operation()
  defp reject_disk_operation(base, staged, content) do
    cond do
      BufState.file_hash(base) == nil ->
        :create

      content == "" and UndoHistory.creation_reverted?(base.undo_history, staged.undo_history) ->
        :delete

      true ->
        :replace
    end
  end

  @spec task_reject_offer(state(), UndoHistory.review_target(), boolean()) :: task_reject_offer()
  defp task_reject_offer(state, target, durable?) do
    unsaved? = is_binary(state.file_path) and BufState.dirty?(state)

    %{
      buffer: self(),
      path: state.file_path,
      version: BufState.version(state),
      epoch: UndoHistory.review_epoch(state.undo_history),
      target: target,
      checkpoint: if(durable? and not unsaved?, do: review_checkpoint_fingerprint(state)),
      unsaved?: unsaved?
    }
  end

  @spec live_task_reject?(state(), task_reject_offer()) :: boolean()
  defp live_task_reject?(state, offer) do
    offer.buffer == self() and offer.path == state.file_path and
      offer.epoch == UndoHistory.review_epoch(state.undo_history) and
      offer.version == BufState.version(state) and
      UndoHistory.current_review_offer?(state.undo_history, offer.target)
  end

  @spec review_checkpoint_fingerprint(state()) :: binary() | nil
  defp review_checkpoint_fingerprint(%{swap: %{saved: {_, snapshot}}}),
    do: :crypto.hash(:sha256, snapshot)

  defp review_checkpoint_fingerprint(_state), do: nil

  @spec reissue_task_reject(state(), task_reject_offer()) ::
          {:ok, UndoHistory.review_target()} | {:error, :stale_review}
  defp reissue_task_reject(%{file_path: path} = state, %{buffer: owner, path: path} = offer)
       when owner == self(),
       do: UndoHistory.reissue_review(state.undo_history, offer.epoch, offer.target)

  defp reissue_task_reject(_state, _offer), do: {:error, :stale_review}

  @spec authorize_task_reject(state(), task_reject_offer()) ::
          :ok | {:error, :unsaved_edits | :stale_review}
  defp authorize_task_reject(state, offer) do
    cond do
      is_binary(state.file_path) and BufState.dirty?(state) ->
        {:error, :unsaved_edits}

      is_binary(state.file_path) and not writes_rejects?(state) ->
        {:error, :stale_review}

      live_task_reject?(state, offer) or reopened_task_reject?(state, offer) ->
        :ok

      true ->
        {:error, :stale_review}
    end
  end

  @spec reopened_task_reject?(state(), task_reject_offer()) :: boolean()
  defp reopened_task_reject?(%{file_path: path} = state, %{buffer: owner, path: path} = offer)
       when owner != self() and is_binary(path) and is_binary(offer.checkpoint) do
    review_checkpoint_fingerprint(state) == offer.checkpoint and
      UndoHistory.unchanged_review_offer?(state.undo_history, offer.target)
  end

  defp reopened_task_reject?(_state, _offer), do: false

  @spec reject_offered_task(state(), UndoHistory.review_target()) :: reject_outcome()
  defp reject_offered_task(state, target) do
    # The owner/path and any durable witness were already checked in this server turn.
    # If disk_ready reloaded the file, refuse rather than reissuing the offer.
    if UndoHistory.current_review_offer?(state.undo_history, target),
      do: reject_review(state, :reject, target),
      else: {:refused, {:error, :stale_review}, state}
  end

  @spec check_reject_disk(state()) :: :ok | {:error, term()}
  defp check_reject_disk(state) do
    case disk_state(state) do
      :same -> :ok
      {:changed, _} -> {:error, :stale_review}
      {:error, _reason} = error -> error
    end
  end

  @spec reject_review(state(), :reject | :reject_preserving_cursor, review_target_input()) ::
          reject_outcome()
  defp reject_review(state, reject, target) do
    case run_review(state, reject, target) do
      {:ok, restore, history, receipts} ->
        {:ok, restore, history, {:ok, receipts}, fn _next -> :ok end}

      {:blocked, {:overlaps, key}} = blocked when key != :you ->
        log_reject_overlap(state, target, key)
        {:refused, blocked, state}

      refusal ->
        {:refused, refusal, state}
    end
  end

  @spec install_review_reject(state(), Restore.t(), UndoHistory.t(), term()) ::
          {:reply, term(), state()}
  defp install_review_reject(state, restore, history, reply),
    do: finish_review_restore(state, restore, history, reply)

  # "Cannot reject <task> in <path>: <later task> rewrote its text at line <n>. Reject <later task> first."
  @spec log_reject_overlap(state(), review_target_input(), UndoHistory.minga_group()) :: :ok
  defp log_reject_overlap(state, target, key) do
    rejected =
      case UndoHistory.review_target_tasks(target) do
        [task] -> task_label(task)
        _several -> "the selected Minga tasks"
      end

    later = task_label(minga_group_task(key))

    at_line =
      case UndoHistory.step_offset(state.undo_history, key) do
        nil -> ""
        offset -> " at line #{elem(Position.from_point(state.document, offset), 0) + 1}"
      end

    log_to_messages(
      state,
      "Cannot reject #{rejected} in #{display_name_from_state(state)}: #{later} rewrote its text#{at_line}. " <>
        "Reject #{later} first.",
      :warning
    )
  end

  @spec minga_group_task(UndoHistory.minga_group()) :: UndoHistory.task()
  defp minga_group_task({:untasked, _sequence}), do: {:minga, :untasked}
  defp minga_group_task(key), do: Author.author(key)

  # `SPC a u`: the task that edited most recently (`:latest`), or a named one in every file it edited.
  @spec undo_agent(state(), :latest | UndoHistory.task() | nil) :: reject_outcome()
  defp undo_agent(state, task) do
    operation =
      case task do
        :latest -> &UndoHistory.undo_agent_session(&1, BufState.version(state), state.document)
        nil -> fn _history -> :empty end
        task -> &UndoHistory.undo_agent_task(&1, task, state.document)
      end

    case guarded(state, operation) do
      {:history_reset, history} ->
        {:refused, {:error, :history_reset}, %{state | undo_history: history}}

      :empty ->
        {:refused, :empty, state}

      {:error, reason} = error ->
        log_history_failure(:undo_agent_session, reason)
        {:refused, error, state}

      {:blocked, overlap, task, {kind, offset}} ->
        log_held_task(state, task, {kind, offset})
        {:refused, {:blocked, overlap}, state}

      {:ok, restore, undo_history, summary} ->
        {:ok, restore, undo_history, {:ok, summary.reverted},
         &log_reverted_steps(&1, restore.document, summary)}
    end
  end

  @spec install_agent_undo(state(), Restore.t(), UndoHistory.t(), term()) ::
          {:reply, term(), state()}
  defp install_agent_undo(state, restore, history, reply),
    do: {:reply, reply, install_restore(state, restore, history)}

  @spec log_held_task(state(), UndoHistory.task(), UndoHistory.hold()) :: :ok
  defp log_held_task(state, task, {kind, offset}) do
    {line, _column} = Position.from_point(state.document, offset)

    if Provenance.faulted?(UndoHistory.provenance(state.undo_history)) do
      Minga.Log.error(
        :editor,
        "Buffer history: a replacement record in #{display_name_from_state(state)} is inconsistent; " <>
          "SPC a u refuses instead of guessing"
      )
    end

    log_to_messages(
      state,
      "Reverted 0 steps of #{task_label(task)} in #{display_name_from_state(state)}: " <>
        hold_advice(kind, line, "them"),
      :warning
    )
  end

  # ── Deferred broadcasts (avoid deadlock in handle_call) ──

  @impl true
  def handle_cast({:end_line_traversal, traversal}, state) do
    Process.demonitor(traversal, [:flush])
    {:noreply, %{state | line_traversals: Map.delete(state.line_traversals, traversal)}}
  end

  @impl true
  def handle_info(
        {:restore_local_file_navigation_cursor, path, cursor},
        %BufState{storage: :local, buffer_type: :file, file_path: path} = state
      ),
      do: {:noreply, %{state | document: Cursor.place(state.document, cursor)}}

  def handle_info({:restore_local_file_navigation_cursor, _path, _cursor}, state),
    do: {:noreply, state}

  def handle_info({:request_sync_snapshot, cursor, reply_to, token}, state) do
    version = BufState.version(state)
    sequence = ChangeLog.sequence(state.change_log)
    changes = sync_snapshot_changes(state, cursor)

    send(
      reply_to,
      {:buffer_sync_snapshot,
       %SyncSnapshot{
         buffer: self(),
         token: token,
         version: version,
         sequence: sequence,
         changes: changes
       }}
    )

    {:noreply, state}
  end

  # One split of the text gives every line as a sub-binary, so reading many lines costs one pass over the text.
  def handle_info({:request_lines, sequence, fun, reply_to, tag}, state) do
    if ChangeLog.sequence(state.change_log) == sequence do
      lines =
        state.document |> Document.content() |> :binary.split("\n", [:global]) |> List.to_tuple()

      send(reply_to, {:buffer_lines, tag, {:ok, fun.(tuple_size(lines), &line_at(lines, &1))}})
    else
      send(reply_to, {:buffer_lines, tag, :stale})
    end

    {:noreply, state}
  end

  def handle_info({:deliver_syntax, delivery}, state),
    do: {:noreply, receive_syntax(state, delivery)}

  def handle_info({:deferred_broadcast, topic, payload}, state) do
    Events.broadcast(topic, payload, state.events_registry)
    {:noreply, state}
  end

  def handle_info({:write_swap, token}, state) when is_reference(token) do
    case SwapState.consume_timer(state.swap, token) do
      {:ok, swap} -> close_unheld_minga_buffer(admit_current_swap(%{state | swap: swap}))
      :stale -> {:noreply, state}
    end
  end

  def handle_info(:write_swap, state) do
    state = cancel_swap_timer(state)
    close_unheld_minga_buffer(admit_current_swap(state))
  end

  def handle_info({:swap_prepared, worker, generation, result}, state)
      when is_pid(worker) and is_integer(generation) do
    close_unheld_minga_buffer(handle_prepared_swap(state, worker, generation, result))
  end

  def handle_info(
        {:keep_observed, worker, capture},
        %{keep_observation: {worker, monitor, from, path, target}} = state
      ) do
    Process.demonitor(monitor, [:flush])
    state = %{state | keep_observation: nil}

    {:reply, result, state} =
      if state.file_path == path,
        do: publish_keep(state, target, capture),
        else: {:reply, {:error, :stale_review}, state}

    GenServer.reply(from, result)
    {:noreply, state}
  end

  def handle_info({:keep_observed, _worker, _capture}, state), do: {:noreply, state}

  def handle_info(
        {:DOWN, monitor, :process, worker, reason},
        %{keep_observation: {worker, monitor, from, path, _target}} = state
      ) do
    Minga.Log.warning(:editor, "Could not observe Git before keeping #{path}: #{inspect(reason)}")
    GenServer.reply(from, {:error, :review_capture_failed})
    {:noreply, %{state | keep_observation: nil}}
  end

  def handle_info({:git_authorship, path, version, ranges}, %{file_path: path} = state) do
    if BufState.version(state) == version,
      do: {:noreply, install_git_authorship(state, path, ranges)},
      else: {:noreply, state}
  end

  def handle_info({:git_authorship, _path, _version, _ranges}, state), do: {:noreply, state}

  def handle_info({:minga_event, :git_head_changed, %Events.GitHeadEvent{git_root: root}}, state) do
    ledger = UndoHistory.kept_review(state.undo_history)
    next = if Ledger.bound_on?(ledger, root), do: reconcile_kept(state), else: state
    {:noreply, next}
  end

  def handle_info(
        {:kept_proved, worker, outcome},
        %{kept_proof: {worker, monitor, path, ledger, saved, queued?}} = state
      ) do
    Process.demonitor(monitor, [:flush])
    state = %{state | kept_proof: nil}

    current? =
      path == state.file_path and saved === state.swap.saved and
        ledger === UndoHistory.kept_review(state.undo_history)

    state =
      case outcome do
        {:ok, intervals, cache} when current? and not queued? ->
          state = %{state | kept_proof_cache: {path, ledger, cache}}
          apply_kept_proof(state, intervals)

        _superseded ->
          state
      end

    state =
      if queued? or not current? or outcome == :stale, do: reconcile_kept(state), else: state

    {:noreply, state}
  end

  def handle_info({:kept_proved, _worker, _outcome}, state), do: {:noreply, state}

  def handle_info(
        {:DOWN, monitor, :process, worker, reason},
        %{kept_proof: {worker, monitor, path, _ledger, _saved, queued?}} = state
      ) do
    Minga.Log.warning(
      :editor,
      "Could not reconcile kept review marks for #{path}: #{inspect(reason)}"
    )

    state = %{state | kept_proof: nil}
    {:noreply, if(queued?, do: reconcile_kept(state), else: state)}
  end

  def handle_info({:DOWN, monitor, :process, _worker, _reason}, state)
      when is_map_key(state.line_traversals, monitor) do
    {:noreply, %{state | line_traversals: Map.delete(state.line_traversals, monitor)}}
  end

  def handle_info({:DOWN, monitor, :process, worker, reason}, state)
      when is_reference(monitor) and is_pid(worker) do
    case SwapState.complete_monitor(state.swap, worker, monitor) do
      {:ok, _generation, pending, swap} ->
        maybe_log_swap_worker_failure(state, reason)
        close_unheld_minga_buffer(start_pending_swap(%{state | swap: swap}, pending))

      :unknown ->
        case Leases.release(state.leases, monitor) do
          {:ok, leases} ->
            close_unheld_minga_buffer(%{state | leases: leases})

          :unknown ->
            # A Minga edit whose caller died no longer waits for your save.
            {_dropped, parked} = MingaWaits.drop_monitor(state.minga_waits, monitor)
            close_unheld_minga_buffer(%{state | minga_waits: parked})
        end
    end
  end

  def handle_info(:retry_minga_waits, state),
    do: state |> retry_minga_waits() |> close_unheld_minga_buffer()

  def handle_info(
        {:auto_save, token},
        %{buffer_type: :file, file_path: path, auto_save_token: token} = state
      )
      when is_binary(path) do
    if BufState.dirty?(state) and auto_save_enabled?(state) do
      auto_save_file(state, path)
    else
      # Nothing to save, for example after you undid back to the saved text: Minga's waiting edits can run.
      {:noreply, clear_auto_save_timer(state), {:continue, :retry_minga_waits}}
    end
  end

  def handle_info({:auto_save, token}, %{auto_save_token: token} = state) do
    {:noreply, clear_auto_save_timer(state)}
  end

  def handle_info({:auto_save, _token}, state) do
    {:noreply, state}
  end

  # One pure compaction slice per message, so edits and reads run between slices.
  def handle_info(:compact_history, state) do
    case Minga.Telemetry.span([:minga, :buffer, :compact_slice], %{}, fn ->
           guarded(state, &UndoHistory.compact_slice(&1, @compaction_slice_runs))
         end) do
      {:history_reset, history} ->
        {:noreply, %{state | undo_history: history, compaction_scheduled: false}}

      {status, history, slice} ->
        compacted_slice(%{state | undo_history: history}, status, slice)
    end
  end

  @spec compacted_slice(state(), :more | :done | :over_budget, UndoHistory.slice()) ::
          {:noreply, state()}
  defp compacted_slice(state, status, slice) do
    name = display_name_from_state(state)

    if slice.merged != [] do
      log_to_messages(
        state,
        "Compacted Minga's history in #{name}: merged #{merged_steps(slice.merged)}; #{slice.runs} runs remain",
        :info
      )
    end

    case status do
      :more ->
        send(self(), :compact_history)
        {:noreply, state}

      :done ->
        {:noreply, %{state | compaction_scheduled: false}}

      :over_budget ->
        Minga.Log.warning(
          :editor,
          "History of #{name} keeps #{slice.runs} runs with nothing it can merge yet. It shrinks when you revert " <>
            "Minga's tasks (SPC a u), and when your older edits leave your undo history (it keeps your last 1000), " <>
            "which lets Minga's steps from before them merge"
        )

        Minga.Telemetry.execute([:minga, :buffer, :history_over_budget], %{runs: slice.runs}, %{
          buffer: name
        })

        {:noreply, %{state | compaction_scheduled: false}}
    end
  end

  # ── Buffers opened only for Minga (ADR-0012, decision 8) ──

  @spec initial_leases(pid() | nil) :: Leases.t()
  defp initial_leases(nil), do: Leases.new()

  defp initial_leases(holder) when is_pid(holder),
    do: Leases.take(Leases.for_minga(), holder, Process.monitor(holder))

  # The listeners that skipped the Minga-only open attach now that you have the buffer open.
  @spec announce_opened_by_you(state()) :: :ok
  defp announce_opened_by_you(%{storage: :local, buffer_type: :file, file_path: path} = state)
       when is_binary(path) do
    Events.broadcast(
      :buffer_opened,
      %Events.BufferEvent{buffer: self(), path: path, history_attribution: :active_workspace},
      state.events_registry
    )
  end

  defp announce_opened_by_you(_state), do: :ok

  # A buffer open only for Minga's edits has no window and no file watch, so a clean one takes what its file holds
  # whenever it is read or handed to you, the way a Minga write checks the file before it commits. Your buffers
  # reload through the editor's file watcher instead.
  @spec refresh_minga_only(state()) :: state()
  defp refresh_minga_only(%{buffer_type: :file, file_path: path} = state) when is_binary(path) do
    if Leases.minga_only?(state.leases) and not BufState.dirty?(state) do
      reload_changed_file(state)
    else
      state
    end
  end

  defp refresh_minga_only(state), do: state

  @spec reload_changed_file(state()) :: state()
  defp reload_changed_file(state) do
    with {:changed, disk} <- disk_state(state),
         {:ok, text} <- reloadable(disk) do
      reload_text(state, text)
    else
      _same_or_unreadable -> state
    end
  end

  # A buffer a Minga edit started closes when its last lease ends, once nothing of yours or Minga's is pending in it
  # and its review record is on disk. A record that cannot be written keeps the buffer open, because then the buffer
  # is the only thing that still knows who wrote its lines. Whatever kept it open (a busy swap writer, a parked edit,
  # a failed record) runs this again when it settles: the swap goes idle, the waits drain, or a later save or swap
  # write lands.
  @spec close_unheld_minga_buffer(state()) ::
          {:noreply, state()} | {:stop, {:shutdown, :lease_ended}, state()}
  defp close_unheld_minga_buffer(state) do
    if closable_minga_buffer?(state) do
      case durable_record(state) do
        :ok ->
          close_minga_buffer(state)

        {:error, reason} ->
          Minga.Log.warning(
            :editor,
            "Kept #{state.file_path} open after Minga's task ended: its review record could not be written " <>
              "(#{inspect(reason)})"
          )

          {:noreply, state}
      end
    else
      {:noreply, state}
    end
  end

  @spec closable_minga_buffer?(state()) :: boolean()
  defp closable_minga_buffer?(state) do
    Leases.unheld_minga_buffer?(state.leases) and not BufState.dirty?(state) and
      MingaWaits.empty?(state.minga_waits) and state.swap.active == nil and
      state.swap.pending == nil and state.swap.timer == nil and not unkept_deletion?(state)
  end

  # A file Minga deleted is held only by this buffer's history until the deletion is kept or rejected. Without a
  # review record to keep that text (no session store), the buffer stays open until then (ADR-0012, decision 6).
  @spec unkept_deletion?(state()) :: boolean()
  defp unkept_deletion?(state) do
    BufState.file_hash(state) == nil and UndoHistory.unreviewed?(state.undo_history) and
      not review_swap?(state)
  end

  # Minga's write already committed the checkpoint; writing it once more proves it is on disk before the buffer goes.
  # Without a session store (a headless run) there is no record, and the authorship ends with the buffer.
  @spec durable_record(state()) :: :ok | {:error, term()}
  defp durable_record(%{swap: %{held_for_recovery: true}}), do: :ok

  defp durable_record(%{swap: %{saved: {_, _} = saved}} = state) do
    if review_swap?(state), do: write_saved_swap(state, saved), else: :ok
  end

  defp durable_record(_state), do: :ok

  @spec close_minga_buffer(state()) :: {:stop, {:shutdown, :lease_ended}, state()}
  defp close_minga_buffer(state) do
    path = state.file_path || :scratch

    Events.broadcast(
      :buffer_closed,
      %Events.BufferClosedEvent{buffer: self(), path: path},
      state.events_registry
    )

    # A Minga edit that looks the path up from now on starts a new buffer instead of finding this one as it stops.
    unregister_path(state)
    {:stop, {:shutdown, :lease_ended}, state}
  end

  @impl true
  @spec terminate(term(), state()) :: :ok
  def terminate(reason, state) do
    state = state |> refuse_minga_waits() |> cancel_auto_save_timer() |> revoke_swap_writes()

    if deliberate_stop?(reason) do
      discard_unsaved_swap(state)
    else
      keep_swap_after_crash(state, reason)
    end

    :ok
  end

  @spec swap_discard_deadline(timeout()) :: integer() | :infinity
  defp swap_discard_deadline(:infinity), do: :infinity
  defp swap_discard_deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  @spec release_discarded_swap(state(), integer() | :infinity) ::
          {:reply, :ok | {:error, term()}, state()}
  defp release_discarded_swap(state, deadline) do
    # Timing out a GenServer call does not retract a request that is still in the mailbox.
    if deadline == :infinity or System.monotonic_time(:millisecond) < deadline do
      state = revoke_swap_writes(state)

      case discard_unsaved_swap(state) do
        {:ok, state} ->
          Registry.unregister(Minga.Buffer.SwapRegistry, self())
          {:reply, :ok, %{state | swap: SwapState.release(state.swap)}}

        {{:error, _reason} = error, state} ->
          {:reply, error, state}
      end
    else
      {:reply, {:error, :timeout}, state}
    end
  end

  # `GenServer.stop/1`, a supervisor shutdown and a `{:stop, ...}` return are deliberate. Any other reason is a crash.
  @spec deliberate_stop?(term()) :: boolean()
  defp deliberate_stop?(:normal), do: true
  defp deliberate_stop?(:shutdown), do: true
  defp deliberate_stop?({:shutdown, _detail}), do: true
  defp deliberate_stop?(_reason), do: false

  # A crash must not cost the user their unsaved text, so the swap file stays on disk.
  # The swap on disk can be one debounce old, or missing, so the current text is written first.
  # The log names both paths, and `:buffer_crashed` tells the editor which swap to recover.
  @spec keep_swap_after_crash(state(), term()) :: :ok
  defp keep_swap_after_crash(%{buffer_type: :file, file_path: path} = state, reason)
       when is_binary(path) do
    outcome = flush_swap_for_crash(state, path)

    Minga.Log.error(
      :editor,
      "Buffer for #{path} crashed (#{crash_summary(reason)}). #{crash_outcome_text(outcome)}"
    )

    case outcome do
      {:kept, swap_path} ->
        Events.broadcast(
          :buffer_crashed,
          %Events.BufferCrashedEvent{buffer: self(), path: path, swap_path: swap_path},
          state.events_registry
        )

      _nothing_to_recover ->
        :ok
    end
  end

  defp keep_swap_after_crash(_state, _reason), do: :ok

  @spec crash_outcome_text({:kept, String.t()} | :clean | :not_kept) :: String.t()
  defp crash_outcome_text({:kept, swap_path}), do: "Its unsaved text is kept in #{swap_path}."
  defp crash_outcome_text(:clean), do: "It had no unsaved text."
  defp crash_outcome_text(:not_kept), do: "Its unsaved text could not be kept."

  # `:clean` means there was nothing to keep. `:not_kept` means unsaved text existed and no swap file holds it:
  # the buffer has no swap directory, or the write failed and no earlier swap is on disk.
  @spec flush_swap_for_crash(state(), String.t()) :: {:kept, String.t()} | :clean | :not_kept
  defp flush_swap_for_crash(state, path) do
    cond do
      not BufState.dirty?(state) -> :clean
      not SwapState.configured?(state.swap) -> :not_kept
      true -> write_crash_swap(state, path)
    end
  end

  @spec write_crash_swap(state(), String.t()) :: {:kept, String.t()} | :not_kept
  defp write_crash_swap(state, path) do
    opts = SwapState.backend_options(state.swap, state.swap.generation)
    swap_path = Minga.Session.Swap.swap_path(path, opts)

    case write_swap_now(state, path, opts) do
      :ok ->
        {:kept, swap_path}

      {:error, reason} ->
        # A failed write may leave a saved-only checkpoint, not recoverable text.
        log_swap_failure(state, {:crash_flush_failed, reason})

        case Swap.read(swap_path) do
          {:ok, %{path: ^path, kind: :clean}, _content} -> :not_kept
          {:ok, %{path: ^path}, _content} -> {:kept, swap_path}
          _unavailable -> :not_kept
        end
    end
  end

  # Runs in the dying buffer process.
  # Every failure, including a document that cannot be read, becomes an error value.
  # It cannot replace the original crash.
  @spec write_swap_now(state(), String.t(), keyword()) :: :ok | {:error, term()}
  defp write_swap_now(%{swap: %{held_for_recovery: true}}, _path, _opts),
    do: {:error, :unadopted_swap}

  defp write_swap_now(state, path, opts) do
    backend = SwapState.backend(state.swap)

    swap_backend_call(fn ->
      capture = capture_swap(state, Document.content(state.document))

      with {:ok, prepared} <- prepare_swap(backend, path, capture, opts),
           do: backend.publish(prepared)
    end)
  end

  @spec write_saved_swap(state(), UndoHistory.saved_checkpoint()) :: :ok | {:error, term()}
  defp write_saved_swap(%{swap: %{held_for_recovery: true}}, _checkpoint),
    do: {:error, :unadopted_swap}

  defp write_saved_swap(%{file_path: path, swap: swap}, checkpoint) when is_binary(path) do
    write_clean_record(path, SwapState.put_saved(swap, checkpoint), nil)
  end

  # Writes a clean record: the committed checkpoint with its text, and at most one pending checkpoint.
  @spec write_clean_record(String.t(), SwapState.t(), Swap.checkpoint() | nil) ::
          :ok | {:error, term()}
  defp write_clean_record(path, swap, pending) do
    backend = SwapState.backend(swap)
    review = committed_review(:clean, nil, SwapState.committed(swap), pending)
    opts = swap |> SwapState.backend_options(swap.generation) |> Keyword.put(:review, review)

    swap_backend_call(fn ->
      with {:ok, prepared} <- backend.prepare(path, "", opts), do: backend.publish(prepared)
    end)
  end

  @spec discard_unsaved_swap(state()) :: {:ok | {:error, term()}, state()}
  defp discard_unsaved_swap(%{file_path: path} = state) when is_binary(path) do
    if SwapState.configured?(state.swap) do
      discard_configured_swap(state)
    else
      {:ok, state}
    end
  end

  defp discard_unsaved_swap(state), do: {:ok, state}

  @spec discard_configured_swap(state()) :: {:ok | {:error, term()}, state()}
  defp discard_configured_swap(state) do
    result =
      case state.swap.saved do
        {_, _} = saved ->
          if BufState.dirty?(state) or map_size(state.swap.sources) > 0,
            do: write_saved_swap(state, saved),
            else: :ok

        nil ->
          delete_swap_file(state)
      end

    case result do
      :ok ->
        retire_review_sources(state)

      {:error, reason} = error ->
        log_swap_failure(state, {:discard_failed, reason})

        log_to_messages(
          state,
          "Could not discard the swap for #{state.file_path}. It was left for recovery.",
          :warning
        )

        {error, state}
    end
  end

  # Every local buffer gets the VM's swap directory unless its opener chose one, so a buffer that gets its file
  # later (`:w name` in a new buffer) is covered too. Only a file buffer with a path ever writes a swap.
  # A remote file is not covered: its swap would name a path that means something else on this machine.
  @spec swap_options(keyword(), BufState.storage()) :: keyword()
  defp swap_options(opts, :local) do
    opts
    |> Keyword.put_new(:swap_backend, Minga.Session.Swap)
    |> Keyword.put_new_lazy(:swap_dir, &Minga.Session.buffer_swap_dir/0)
    |> Keyword.put(:swap_incarnation, System.unique_integer([:positive, :monotonic]))
  end

  defp swap_options(opts, _remote), do: Keyword.put_new(opts, :swap_backend, Minga.Session.Swap)

  # A buffer of this run that crashed left its unsaved text at the swap path this buffer is about to use.
  # So did an earlier run that had this run's OS process id, for a file the startup recovery did not cover.
  # Without this step the next edit would overwrite that text, and a save, a close or a quit would delete it.
  # So a buffer that starts on such a path takes the text and is the owner of that swap file from then on.
  @spec take_kept_swap(state()) :: state()
  defp take_kept_swap(%{buffer_type: :file, file_path: path, read_only: false} = state)
       when is_binary(path) do
    if SwapState.configured?(state.swap) do
      opts = SwapState.backend_options(state.swap, 0)
      swap_path = Swap.swap_path(path, opts)

      case Swap.read(swap_path) do
        {:ok, %{path: ^path, revision: {:invalid, _}}, _content} ->
          hold_unadopted_swap(state, swap_path, "invalid recovery generation")

        {:ok, %{path: ^path, kind: :clean}, _content} ->
          attach_saved_review(state, opts)

        {:error, :invalid_review_record} ->
          hold_unadopted_swap(state, swap_path, "invalid recovery framing")

        {:ok, %{path: ^path} = kept, content} ->
          take_kept_record(state, kept, content, opts)

        _no_kept_swap ->
          attach_saved_review(state, opts)
      end
    else
      state
    end
  end

  defp take_kept_swap(state), do: state

  @spec take_kept_record(state(), Swap.metadata(), binary(), keyword()) :: state()
  defp take_kept_record(state, kept, content, opts) do
    if pending_written?(state, kept, content),
      do: attach_saved_review(state, opts),
      else: take_kept_text(state, content, kept)
  end

  # A save wrote its pending checkpoint with the unsaved text, then the file, and the run stopped before the promotion.
  # The file holds exactly that text, so the record is a checkpoint for the file, not unsaved text.
  @spec pending_written?(state(), Swap.metadata(), binary()) :: boolean()
  defp pending_written?(
         state,
         %{kind: :dirty, review: %{pending: %{saved: {digest, _}}}},
         content
       ),
       do: digest == BufState.file_hash(state) and content == Document.content(state.document)

  defp pending_written?(_state, _kept, _content), do: false

  @spec hold_unadopted_swap(state(), String.t(), String.t()) :: state()
  defp hold_unadopted_swap(state, swap_path, reason) do
    case Swap.hold(swap_path) do
      {:ok, held} ->
        log_to_messages(
          state,
          "Did not restore #{swap_path}: #{reason}. The original swap is available at #{held}.",
          :warning
        )

        state

      {:error, error} ->
        log_to_messages(
          state,
          "Did not restore #{swap_path}: #{reason}. Cannot write new swaps without replacing it (#{inspect(error)}).",
          :warning
        )

        %{state | swap: SwapState.hold_for_recovery(state.swap)}
    end
  end

  @spec read_recovery_publication(state(), binary(), Swap.identity(), :explicit | :automatic) ::
          {:reply, :ok | {:error, :modified | :binary_file | :stale_swap}, state()}
  defp read_recovery_publication(state, content, source, mode) do
    case Swap.read(source.swap_path) do
      {:ok, meta, ^content} ->
        if Swap.identity(meta, content) == source,
          do: adopt_current_swap(state, content, meta, mode),
          else: {:reply, {:error, :stale_swap}, state}

      _missing_or_replaced ->
        {:reply, {:error, :stale_swap}, state}
    end
  end

  @spec attach_saved_review(state(), keyword()) :: state()
  defp attach_saved_review(state, opts) do
    content = Document.content(state.document)

    case SwapRecovery.clean_for(state.file_path, content, opts) do
      {:ok, saved, original} ->
        install_saved_review(state, content, saved, original)

      {:rebase, saved, text, original} ->
        install_rebased_review(state, content, saved, text, original)

      {:error, :invalid_review, swap_path} ->
        lost_review_snapshot(state, swap_path)

      :none ->
        state
    end
  end

  # The file changed outside Minga since its last committed checkpoint.
  # The checkpoint is restored against the text it describes.
  # The difference to the bytes on disk is then recorded as untracked changes, so unchanged text keeps its author.
  @spec install_rebased_review(
          state(),
          binary(),
          UndoHistory.saved_checkpoint(),
          binary(),
          Swap.metadata()
        ) :: state()
  defp install_rebased_review(state, content, {_, snapshot}, text, original) do
    with :ok <- require_current_review(original),
         {:ok, history} <- UndoHistory.restore_snapshot(state.undo_history, snapshot, text) do
      history = UndoHistory.reload(history, Document.new(text), state.document)
      state = %{revoke_swap_writes(state) | undo_history: history}
      {state, saved} = capture_saved_review(state, content)
      take_over_saved_review(state, saved, original)
    else
      {:error, _reason} -> lost_review_snapshot(state, original.swap_path)
    end
  end

  @spec install_saved_review(state(), binary(), UndoHistory.saved_checkpoint(), Swap.metadata()) ::
          state()
  defp install_saved_review(state, content, {_, snapshot} = saved, original) do
    with :ok <- require_current_review(original),
         {:ok, history} <- UndoHistory.restore_snapshot(state.undo_history, snapshot, content) do
      state = %{revoke_swap_writes(state) | undo_history: history}
      {state, saved} = recovered_save_point(state, content, saved, original.kind)
      take_over_saved_review(state, saved, original)
    else
      {:error, _reason} -> lost_review_snapshot(state, original.swap_path)
    end
  end

  @spec require_current_review(Swap.metadata()) :: :ok | {:error, :stale_swap}
  defp require_current_review(meta) do
    if Swap.current?(meta), do: :ok, else: {:error, :stale_swap}
  end

  @spec recovered_save_point(
          state(),
          binary(),
          UndoHistory.saved_checkpoint(),
          :dirty | :clean
        ) :: {state(), UndoHistory.saved_checkpoint()}
  defp recovered_save_point(state, content, _saved, :dirty),
    do: capture_saved_review(state, content)

  defp recovered_save_point(state, content, saved, :clean) do
    unreviewed = UndoHistory.unreviewed?(state.undo_history)
    text = Swap.review_text(content, unreviewed)
    {%{state | swap: SwapState.put_checkpoint(state.swap, saved, text, unreviewed)}, saved}
  end

  @spec take_over_saved_review(state(), UndoHistory.saved_checkpoint(), Swap.metadata()) ::
          state()
  defp take_over_saved_review(state, saved, original) do
    state = track_review_source(state, Swap.identity(original, ""))

    case write_saved_swap(state, saved) do
      :ok ->
        review_swap_published(state)

      {:error, reason} ->
        log_swap_failure(state, {:review_takeover_failed, reason})
        state
    end
  end

  @spec track_review_source(state(), Swap.identity() | nil) :: state()
  defp track_review_source(%{swap: %{directory: nil}} = state, _source), do: state

  defp track_review_source(state, source),
    do: %{state | swap: SwapState.track_source(state.swap, source)}

  @spec review_swap_published(state()) :: state()
  defp review_swap_published(%{swap: %{sources: sources, held_for_recovery: false}} = state)
       when map_size(sources) == 0,
       do: state

  defp review_swap_published(state) do
    state = %{state | swap: SwapState.published(state.swap)}
    {_result, state} = retire_review_sources(state)
    state
  end

  @spec retire_review_sources(state()) :: {:ok | {:error, term()}, state()}
  defp retire_review_sources(%{swap: %{sources: sources}} = state) when map_size(sources) == 0,
    do: {:ok, state}

  defp retire_review_sources(state) do
    own = Swap.swap_path(state.file_path, SwapState.backend_options(state.swap, 0))

    {swap, errors} =
      Enum.reduce(state.swap.sources, {state.swap, []}, fn {path, source}, {swap, errors} ->
        retire_review_source(swap, errors, path, source, own)
      end)

    state = %{state | swap: swap}

    case errors do
      [] ->
        {:ok, state}

      _failed ->
        reason = {:review_source_not_removed, errors}
        log_swap_failure(state, reason)
        {{:error, reason}, state}
    end
  end

  @spec retire_review_source(
          SwapState.t(),
          [{String.t(), term()}],
          String.t(),
          Swap.identity(),
          String.t()
        ) :: {SwapState.t(), [{String.t(), term()}]}
  defp retire_review_source(swap, errors, path, source, own) do
    result = if path != own and Swap.current?(source), do: File.rm(path), else: :ok

    case result do
      :ok -> {SwapState.retire_source(swap, path), errors}
      {:error, :enoent} -> {SwapState.retire_source(swap, path), errors}
      {:error, reason} -> {swap, [{path, reason} | errors]}
    end
  end

  @spec lost_review_snapshot(state(), String.t()) :: state()
  defp lost_review_snapshot(state, swap_path) do
    log_to_messages(
      state,
      "Could not restore review attribution from #{swap_path}. The text is still available.",
      :warning
    )

    state
  end

  @spec take_kept_text(state(), binary(), Minga.Session.Swap.metadata()) :: state()
  defp take_kept_text(state, content, %{kind: :dirty} = original) do
    if Swap.matches_disk_base?(original, BufState.file_hash(state)) do
      case adopt_review_text(state, content, original) do
        {:ok, state} ->
          state

        {:error, _reason} ->
          hold_unadopted_swap(state, original.swap_path, "invalid recovery text")
      end
    else
      hold_unadopted_swap(state, original.swap_path, "the file has changed since the swap")
    end
  end

  defp take_kept_text(state, content, %{swap_path: swap_path} = kept) do
    if Document.content(state.document) == content do
      :ok = remove_recovered_swap(state, swap_path, nil)
      state
    else
      Minga.Log.info(
        :editor,
        "Opened #{state.file_path} with the unsaved text that was kept for it in #{swap_path}"
      )

      :ok = warn_if_file_is_newer(state, kept)
      put_recovered_text(state, content)
    end
  end

  @spec adopt_current_swap(state(), binary(), Swap.metadata(), :explicit | :automatic) ::
          {:reply, :ok | {:error, :modified | :binary_file | :stale_swap}, state()}
  defp adopt_current_swap(state, content, %{kind: :dirty} = meta, :automatic) do
    hash = BufState.file_hash(state)

    if not Map.get(meta, :held?, false) and Swap.matches_disk_base?(meta, hash) and
         current_disk_baseline?(state, hash) do
      adopt_current_swap(state, content, meta, :explicit)
    else
      {:reply, {:error, :stale_swap}, state}
    end
  end

  defp adopt_current_swap(state, content, %{kind: :dirty} = meta, :explicit) do
    case adopt_review_text(state, content, meta) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  defp adopt_current_swap(state, _content, %{kind: :clean}, _mode),
    do: {:reply, {:error, :stale_swap}, state}

  defp adopt_current_swap(state, content, legacy, _mode),
    do: adopt_legacy_text(state, content, legacy.swap_path)

  @spec current_disk_baseline?(state(), binary() | nil) :: boolean()
  defp current_disk_baseline?(state, hash) do
    case Persistence.read_content(state, state.file_path) do
      {:ok, bytes} -> :crypto.hash(:sha256, bytes) == hash
      {:error, :enoent} -> is_nil(hash)
      {:error, _reason} -> false
    end
  end

  @spec adopt_review_text(state(), binary(), Swap.metadata()) :: {:ok, state()} | {:error, atom()}
  defp adopt_review_text(state, content, meta) do
    existing = Document.content(state.document)

    cond do
      not Unicode.valid_utf8?(content) ->
        {:error, :binary_file}

      not Swap.current?(meta) ->
        {:error, :stale_swap}

      BufState.dirty?(state) and existing != content ->
        {:error, :modified}

      BufState.dirty?(state) ->
        # The file is open with these bytes already. Never replace newer in-memory history.
        {:ok, state}

      existing == content ->
        {:ok, attach_saved_review(state, SwapState.backend_options(state.swap, 0))}

      true ->
        :ok = warn_if_file_is_newer(state, meta)
        {:ok, restore_dirty_review(state, content, meta)}
    end
  end

  @spec restore_dirty_review(state(), binary(), Swap.metadata()) :: state()
  defp restore_dirty_review(state, content, meta) do
    document = Document.new(content)
    swap_hash = BufState.file_hash(state)
    review = Map.get(meta, :review)

    swap =
      case review do
        %{saved: {^swap_hash, _snapshot} = saved} = review ->
          SwapState.put_checkpoint(
            state.swap,
            saved,
            Map.get(review, :text),
            Map.get(review, :unreviewed, false)
          )

        _other ->
          state.swap
      end

    state = revoke_swap_writes(%{state | swap: swap})
    state = %{BufState.mark_dirty(state) | document: document}

    history =
      with %{dirty: snapshot} when is_binary(snapshot) <- review,
           {:ok, history} <- UndoHistory.restore_snapshot(state.undo_history, snapshot, content) do
        history
      else
        _unavailable ->
          lost_review_snapshot(state, meta.swap_path)
          UndoHistory.reset(state.undo_history, document)
      end

    source = Swap.identity(meta, content)
    swap = SwapState.remember_adoption(state.swap, source)
    state = track_review_source(%{state | undo_history: history, swap: swap}, source)

    state
    |> publish_dirty_takeover()
    |> cancel_auto_save_timer()
    |> clear_edits(EditSource.from_undo_source(:recovery))
    |> reconcile_kept()
  end

  @spec publish_dirty_takeover(state()) :: state()
  defp publish_dirty_takeover(state) do
    if SwapState.configured?(state.swap) do
      opts = SwapState.backend_options(state.swap, state.swap.generation)

      case write_swap_now(state, state.file_path, opts) do
        :ok ->
          review_swap_published(state)

        {:error, reason} ->
          log_swap_failure(state, {:review_takeover_failed, reason})
          state
      end
    else
      state
    end
  end

  @spec adopt_legacy_text(state(), binary(), String.t()) :: {:reply, term(), state()}
  defp adopt_legacy_text(state, content, swap_path) do
    holds_text? = Document.content(state.document) == content

    cond do
      holds_text? and BufState.dirty?(state) ->
        :ok = take_over_recovered_swap(state, swap_path)
        {:reply, :ok, state}

      holds_text? ->
        :ok = remove_recovered_swap(state, swap_path, nil)
        {:reply, :ok, state}

      BufState.dirty?(state) ->
        {:reply, {:error, :modified}, state}

      true ->
        state = put_recovered_text(state, content)
        :ok = take_over_recovered_swap(state, swap_path)
        {:reply, :ok, state}
    end
  end

  # The swap name carries the OS process id, and a later run can get the id of a run that crashed.
  # Its leftover swap then looks like this run's own. The text is still shown, never saved unasked,
  # and the log says that the file is newer, so the user knows which of the two to keep.
  @spec warn_if_file_is_newer(state(), Minga.Session.Swap.metadata()) :: :ok
  defp warn_if_file_is_newer(%{file_path: path}, %{mtime: kept_at} = meta) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: saved_at}} when saved_at > kept_at ->
        hint =
          if Map.has_key?(meta, :kind),
            do: "reload with :e! to bring back the file's text",
            else: "undo brings back the file's text"

        Minga.Log.warning(:editor, "#{path} was saved after that unsaved text was kept: #{hint}")

      _older_or_missing ->
        :ok
    end
  end

  # Recovered text is shown, never saved on its own. Auto-save would write it over the file about a second
  # after it appears, before anyone has looked at it, and over a change the file got in the meantime.
  # The next edit or an explicit save is the user's decision, and auto-save resumes from there.
  @spec put_recovered_text(state(), binary()) :: state()
  defp put_recovered_text(state, content) do
    state |> replace_content_state(content, :recovery) |> cancel_auto_save_timer()
  end

  # Makes this buffer's own swap file hold the recovered text before the swap it came from is removed.
  # The text is on disk at every moment: in the old swap, in both, or in the new one.
  @spec take_over_recovered_swap(state(), String.t()) :: :ok
  defp take_over_recovered_swap(%{file_path: path} = state, recovered_from)
       when is_binary(path) do
    if SwapState.configured?(state.swap) do
      opts = SwapState.backend_options(state.swap, state.swap.generation)

      case write_swap_now(state, path, opts) do
        :ok ->
          remove_recovered_swap(state, recovered_from, Minga.Session.Swap.swap_path(path, opts))

        {:error, reason} ->
          log_swap_failure(state, {:recovery_takeover_failed, reason})
      end
    else
      # Without a swap directory nothing else would remove the old swap.
      remove_recovered_swap(state, recovered_from, nil)
    end
  end

  defp take_over_recovered_swap(_state, _recovered_from), do: :ok

  @spec remove_recovered_swap(state(), String.t(), String.t() | nil) :: :ok
  defp remove_recovered_swap(_state, own_swap, own_swap), do: :ok

  defp remove_recovered_swap(state, recovered_from, _own_swap) do
    case File.rm(recovered_from) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> log_swap_failure(state, {:recovered_swap_not_removed, reason})
    end
  end

  # A raising callback exits with `{error, stacktrace}`.
  # Its message reads better than the raw term, and the stacktrace is in the crash report.
  @spec crash_summary(term()) :: String.t()
  defp crash_summary({error, stacktrace}) when is_list(stacktrace) do
    :error |> Exception.normalize(error, stacktrace) |> Exception.message()
  rescue
    _not_an_error -> inspect(error, limit: 5, printable_limit: 200)
  end

  defp crash_summary(reason), do: inspect(reason, limit: 5, printable_limit: 200)

  # ── Find and Replace helpers ──

  # ── Registry helpers ──

  @spec register_path(
          BufState.storage(),
          BufState.buffer_type(),
          String.t() | nil,
          String.t() | nil
        ) :: :ok
  defp register_path(:local, kind, path, swap_directory) when is_binary(path) do
    abs_path = Path.expand(path)

    case Registry.register(Minga.Buffer.Registry, abs_path, nil) do
      {:ok, _} -> :ok
      {:error, {:already_registered, _}} -> :ok
    end

    register_file_path(:local, kind, abs_path)
    put_swap_path(abs_path, swap_directory)
  end

  defp register_path(_storage, _kind, _path, _swap_directory), do: :ok

  # Swap ownership is by writer, even when two buffers visit the same path.
  @spec put_swap_path(String.t(), String.t() | nil) :: :ok
  defp put_swap_path(path, directory) when is_binary(directory) do
    entry = {directory, path}
    pid = self()

    case Registry.update_value(Minga.Buffer.SwapRegistry, pid, fn _ -> entry end) do
      :error ->
        {:ok, _owner} = Registry.register(Minga.Buffer.SwapRegistry, pid, entry)
        :ok

      {_new, _old} ->
        :ok
    end
  end

  defp put_swap_path(_path, nil), do: :ok

  @spec local_file_navigation(BufState.t()) ::
          {:ok, String.t(), String.t(), local_file_visit()} | :unavailable
  defp local_file_navigation(%BufState{storage: :local, buffer_type: :file, file_path: path})
       when is_binary(path) do
    with {:ok, identity} <- Minga.Project.Root.canonical_path(path),
         {:ok, %File.Stat{type: :regular}} <- File.stat(identity),
         {_, _} = visit <- registered_local_file_visit() do
      {:ok, identity, path, visit}
    else
      _ -> :unavailable
    end
  end

  defp local_file_navigation(%BufState{}), do: :unavailable

  # A direct entry's exact path is its key; an indirect entry carries its
  # backing spelling even when it shares the same canonical key.
  @spec registered_local_file_visit() :: local_file_visit() | nil
  defp registered_local_file_visit do
    buffer = self()

    case Registry.keys(Minga.Buffer.FileRegistry, buffer) do
      [key] ->
        Enum.find_value(Registry.lookup(Minga.Buffer.FileRegistry, key), fn
          {^buffer, {:file, indirection}} -> {key, indirection}
          _other -> nil
        end)

      _no_exact_registration ->
        nil
    end
  end

  @spec register_file_path(BufState.storage(), BufState.buffer_type(), String.t()) :: :ok
  defp register_file_path(:local, kind, abs_path) do
    {key, indirection} = file_registration(abs_path)
    {:ok, _} = Registry.register(Minga.Buffer.FileRegistry, key, {kind, indirection})
    :ok
  end

  defp register_file_path(_storage, _kind, _path), do: :ok

  # Every local file acquisition or identity change holds the same canonical
  # destination reservation until it either publishes its owner or fails.
  # A busy destination is rejected rather than exposing a not-yet-owned path.
  @spec with_path_admission(BufState.storage(), String.t() | nil, (-> result)) ::
          result | {:error, :destination_open}
        when result: term()
  defp with_path_admission(:local, path, action) when is_binary(path) do
    key = file_key(path)

    case Registry.register(Minga.Buffer.PathAdmission, key, nil) do
      {:ok, _owner} ->
        try do
          action.()
        after
          Registry.unregister(Minga.Buffer.PathAdmission, key)
        end

      {:error, {:already_registered, _pid}} ->
        {:error, :destination_open}
    end
  end

  defp with_path_admission(_storage, _path, action), do: action.()

  @spec admitted_reply(state(), String.t(), (-> result | {:error, term()})) ::
          result | {:reply, {:error, term()}, state()}
        when result: term()
  defp admitted_reply(state, path, action) do
    case with_path_admission(state.storage, path, action) do
      {:error, reason} -> {:reply, {:error, reason}, state}
      reply -> reply
    end
  end

  @spec existing_open_owner(
          BufState.storage(),
          String.t() | nil,
          :allow_duplicate | :exact_path | :backing_file
        ) :: {:ok, pid()} | :not_found
  defp existing_open_owner(:local, path, :exact_path) when is_binary(path),
    do: pid_for_path(path)

  defp existing_open_owner(:local, path, :backing_file) when is_binary(path) do
    case pid_for_path(path) do
      :not_found -> pid_for_file(path)
      existing -> existing
    end
  end

  defp existing_open_owner(_storage, _path, _policy), do: :not_found

  @spec open_destination_available(state(), String.t()) :: :ok | {:error, :destination_open}
  defp open_destination_available(%{file_path: path}, path), do: :ok

  defp open_destination_available(state, path),
    do: destination_available(state.storage, path)

  # Overwrite consent applies to the file on disk, not to another live buffer's identity.
  @spec destination_available(BufState.storage(), String.t()) ::
          :ok | {:error, :destination_open}
  defp destination_available(:local, path) do
    case pid_for_path(path) do
      {:ok, pid} when pid != self() ->
        {:error, :destination_open}

      _ ->
        canonical_destination_available(path)
    end
  end

  defp destination_available(_storage, _path), do: :ok

  @spec canonical_destination_available(String.t()) :: :ok | {:error, :destination_open}
  defp canonical_destination_available(path) do
    if Enum.any?(registered_file_pids(file_key(path), :_), fn pid ->
         pid != self() and Process.alive?(pid)
       end) do
      {:error, :destination_open}
    else
      :ok
    end
  end

  @spec reserve_retarget_path(BufState.storage(), String.t()) :: :ok | {:error, :destination_open}
  defp reserve_retarget_path(:local, path) do
    with :ok <- destination_available(:local, path) do
      case Registry.register(Minga.Buffer.Registry, path, nil) do
        {:ok, _owner} -> :ok
        {:error, {:already_registered, _pid}} -> {:error, :destination_open}
      end
    end
  end

  defp reserve_retarget_path(_storage, _path), do: :ok

  # A path that is already its real path registers `nil`; any other path
  # registers itself so `pid_for_file/1` resolves it again at lookup.
  @spec file_registration(String.t()) :: {String.t(), String.t() | nil}
  defp file_registration(abs_path) do
    case Minga.Project.Root.canonical_path(abs_path) do
      {:ok, ^abs_path} -> {abs_path, nil}
      {:ok, real_path} -> {real_path, abs_path}
      {:error, _reason} -> {file_key(abs_path), abs_path}
    end
  end

  # The file key is computed when the path is registered, so it may differ from
  # a key computed now if a symlink changed since; remove every key this buffer
  # holds instead of recomputing the old one.
  @spec unregister_path(state()) :: :ok
  defp unregister_path(%BufState{storage: :local, file_path: path}) when is_binary(path) do
    abs_path = Path.expand(path)
    Registry.unregister(Minga.Buffer.Registry, abs_path)

    Minga.Buffer.FileRegistry
    |> Registry.keys(self())
    |> Enum.each(&Registry.unregister(Minga.Buffer.FileRegistry, &1))

    :ok
  end

  defp unregister_path(%BufState{}), do: :ok

  # Names the file a path visits: the path with every symlink followed. A
  # missing tail (a new file not yet saved) keeps its names under the resolved
  # existing parent, so the key does not change when the file is created.
  @spec file_key(String.t()) :: String.t()
  defp file_key(path) do
    expanded = Path.expand(path)

    case Minga.Project.Root.canonical_path(expanded, allow_missing: true) do
      {:ok, real_path} -> real_path
      {:error, _reason} -> missing_tail_file_key(expanded)
    end
  end

  @spec missing_tail_file_key(String.t()) :: String.t()
  defp missing_tail_file_key(path) do
    case Path.dirname(path) do
      ^path -> path
      parent -> Path.join(file_key(parent), Path.basename(path))
    end
  end

  # ── Private ──

  # Defers a :content_replaced broadcast to a subsequent handle_info turn.
  # Broadcasting inside handle_call would deadlock if any subscriber calls
  # back into this GenServer. The self-send pattern unblocks the caller
  # immediately; the broadcast happens after the reply.
  # The text change itself reaches change-log consumers through `record_replacement/2`.
  @spec defer_content_replaced(BufState.t()) :: :ok
  @spec display_name_from_state(BufState.t()) :: String.t()
  defp display_name_from_state(%{name: name, read_only: ro}) when is_binary(name) do
    name <> if(ro, do: " [RO]", else: "")
  end

  defp display_name_from_state(%{file_path: path, read_only: ro}) when is_binary(path) do
    Path.basename(path) <> if(ro, do: " [RO]", else: "")
  end

  defp display_name_from_state(_state), do: "[no file]"

  defp defer_content_replaced(state) do
    path = state.file_path || ""

    send(
      self(),
      {:deferred_broadcast, :content_replaced, %Events.BufferEvent{buffer: self(), path: path}}
    )

    :ok
  end

  @spec defer_filetype_changed(state(), state()) :: :ok
  defp defer_filetype_changed(%{filetype: filetype}, %{filetype: filetype}), do: :ok

  defp defer_filetype_changed(_previous, _next) do
    send(
      self(),
      {:deferred_broadcast, :buffer_filetype_changed,
       %Events.BufferFiletypeChangedEvent{buffer: self()}}
    )

    :ok
  end

  # The buffer alone decides which parse result is current. A syntax that changed is published at once: this is a
  # handle_info turn, so no caller waits on it, and every :buffer_changed of the edits up to now was queued before it.
  # Injection ranges change nothing a subscriber holds, so they are not published. Fold ranges are published by the
  # parse's completion, which follows them, so taking them adds no publication of its own.
  @spec receive_syntax(state(), syntax_delivery()) :: state()
  defp receive_syntax(state, {:result, parse, {:injections, ranges}}),
    do: take_silently(state, Syntax.accept_injections(state.syntax, parse, ranges))

  defp receive_syntax(state, {:result, parse, {:folds, ranges}}),
    do: take_silently(state, Syntax.accept_folds(state.syntax, parse, ranges))

  defp receive_syntax(state, {:result, parse, {:conceals, conceals}}) do
    case Syntax.accept_conceals(state.syntax, parse) do
      {:accepted, syntax} -> place_conceals(%{state | syntax: syntax}, parse, conceals)
      :stale -> state
    end
  end

  defp receive_syntax(state, delivery) do
    case next_syntax(state, delivery) do
      {:accepted, syntax} ->
        previous = state.syntax
        state = %{state | syntax: syntax}
        publish_syntax(state)
        withdraw_conceals(state, previous)

      :ahead ->
        Minga.Log.warning(
          :editor,
          "Buffer: a parse result for text the buffer never held was dropped: #{inspect(elem(delivery, 1))}"
        )

        state

      _stale ->
        state
    end
  end

  @spec take_silently(state(), {:accepted, Syntax.t()} | :stale) :: state()
  defp take_silently(state, {:accepted, syntax}), do: %{state | syntax: syntax}
  defp take_silently(state, :stale), do: state

  # Places the conceals of `parse`, read from the text at its sequence, on the text now. A conceal an edit since
  # touched is dropped; with those edits gone from the log, none is placed. The next parse places them again.
  @spec place_conceals(state(), Syntax.parse(), [conceal()]) :: state()
  defp place_conceals(state, {_generation, _version, parsed}, conceals) do
    shifted =
      case ChangeLog.changes_since(state.change_log, parsed) do
        {:ok, _sequence, deltas} -> shift_conceals(conceals, deltas)
        {:reset_required, _sequence} -> []
      end

    document = state.document
    position_at = &grapheme_position_at_byte(document, &1)

    decorations =
      Decorations.batch(state.decorations, fn decorations ->
        decorations
        |> Decorations.remove_conceal_group(:ts_conceal)
        |> add_conceals(shifted, position_at)
      end)

    announce_conceals(%{state | decorations: decorations})
  end

  @spec shift_conceals([conceal()], [EditDelta.t()]) :: [conceal()]
  defp shift_conceals(conceals, []), do: conceals

  defp shift_conceals(conceals, deltas) do
    for conceal <- conceals,
        {first, stop} <- [
          EditDelta.shift_byte_range(deltas, {conceal.start_byte, conceal.end_byte})
        ],
        do: %{conceal | start_byte: first, end_byte: stop}
  end

  # Maps a document byte offset to `{line, grapheme_column}`; an offset past the end is column 0 of the final line.
  @typep byte_position_resolver :: (non_neg_integer() -> {non_neg_integer(), non_neg_integer()})

  @spec add_conceals(Decorations.t(), [conceal()], byte_position_resolver()) :: Decorations.t()
  defp add_conceals(decorations, conceals, position_at) do
    Enum.reduce(conceals, decorations, fn conceal, acc ->
      replacement = if conceal.replacement == "", do: nil, else: conceal.replacement

      {_id, acc} =
        Decorations.add_conceal(
          acc,
          position_at.(conceal.start_byte),
          position_at.(conceal.end_byte),
          replacement: replacement,
          replacement_style: %Face{name: "_"},
          group: :ts_conceal,
          priority: 5
        )

      acc
    end)
  end

  # A syntax that no longer shows the conceals of a parse takes them off the text: a parse that completed without
  # any, syntax turned off, a new registration, an unregistration or a parser restart.
  @spec withdraw_conceals(state(), Syntax.t()) :: state()
  defp withdraw_conceals(state, previous) do
    if Syntax.concealed?(previous) and not Syntax.concealed?(state.syntax) do
      decorations = Decorations.remove_conceal_group(state.decorations, :ts_conceal)
      announce_conceals(%{state | decorations: decorations})
    else
      state
    end
  end

  @spec announce_conceals(state()) :: state()
  defp announce_conceals(state) do
    Events.broadcast(
      :buffer_conceals_changed,
      %Events.BufferConcealsChangedEvent{buffer: self()},
      state.events_registry
    )

    state
  end

  @spec next_syntax(state(), syntax_delivery()) ::
          {:accepted, Syntax.t()} | :stale | :ahead | :foreign
  defp next_syntax(_state, {:registered, generation}),
    do: {:accepted, Syntax.for_registration(generation)}

  defp next_syntax(state, {:result, parse, {:names, names}}),
    do: Syntax.accept_names(state.syntax, parse, names)

  defp next_syntax(state, {:result, parse, {:line_spans, lines}}),
    do:
      Syntax.accept_result(
        state.syntax,
        parse,
        lines,
        ChangeLog.sequence(state.change_log)
      )

  defp next_syntax(state, {:result, parse, :parse_complete}),
    do: Syntax.accept_completion(state.syntax, parse)

  defp next_syntax(state, {:unavailable, generation}) do
    case Syntax.clear_syntax(state.syntax, generation) do
      {:ok, syntax} -> {:accepted, syntax}
      :foreign -> :foreign
    end
  end

  defp next_syntax(state, :parser_restarted),
    do: {:accepted, Syntax.reset_parser_version(state.syntax)}

  defp next_syntax(_state, :unregistered), do: {:accepted, Syntax.new()}

  # The publication carries the edits since the records' sequence, so a subscriber can carry them to the text it has.
  @spec publish_syntax(state()) :: :ok
  defp publish_syntax(state) do
    Events.broadcast(
      :buffer_syntax_changed,
      %Events.BufferSyntaxEvent{
        buffer: self(),
        syntax: Syntax.for_publication(state.syntax),
        deltas: syntax_deltas(state)
      },
      state.events_registry
    )
  end

  @spec syntax_deltas(state()) :: Syntax.deltas()
  defp syntax_deltas(%{syntax: %Syntax{lines: nil}}), do: []

  defp syntax_deltas(state) do
    case ChangeLog.changes_since(state.change_log, Syntax.sequence(state.syntax)) do
      {:ok, _sequence, deltas} -> deltas
      {:reset_required, _sequence} -> :unavailable
    end
  end

  # Defers a :buffer_changed broadcast with delta and source to a
  # subsequent handle_info turn. Same pattern as defer_content_replaced.
  @spec defer_buffer_changed(state(), EditDelta.t() | nil, EditSource.t()) :: :ok
  defp defer_buffer_changed(state, delta, source),
    do: defer_buffer_changed(state, delta, source, ChangeLog.sequence(state.change_log))

  @spec defer_buffer_changed(
          state(),
          EditDelta.t() | nil,
          EditSource.t(),
          ChangeLog.sequence(),
          CursorShift.t() | nil
        ) :: :ok
  defp defer_buffer_changed(state, delta, source, sequence, shift \\ nil) do
    send(
      self(),
      {:deferred_broadcast, :buffer_changed,
       %Events.BufferChangedEvent{
         buffer: self(),
         delta: delta,
         cursor_shift: shift,
         source: source,
         version: BufState.version(state),
         sequence: sequence
       }}
    )

    :ok
  end

  # Broadcasts a face_overrides_changed event so any subscriber (typically
  # the Editor) can pre-compute the merged face registry. Using Events
  # decouples Buffer.Process from the Editor module.
  @spec notify_face_overrides_changed(BufState.t(), %{String.t() => keyword()}) :: :ok
  defp notify_face_overrides_changed(state, overrides) do
    Minga.Events.broadcast(
      :face_overrides_changed,
      %Minga.Events.FaceOverridesChangedEvent{
        buffer: self(),
        overrides: overrides
      },
      state.events_registry
    )

    :ok
  end

  # Resolves an option using the chain: buffer-local → filetype → global.
  # With eager seeding, the buffer-local map already contains filetype/global
  # defaults, so the fallback path is rarely hit (only for options not in
  # the seed list, or if the Options agent was unavailable at init time).
  @spec resolve_option(BufState.t(), atom()) :: term()
  defp resolve_option(%{options: opts, filetype: ft, options_server: options_server}, name) do
    case Map.fetch(opts, name) do
      {:ok, value} -> value
      :error -> fallback_option(options_server, name, ft)
    end
  end

  @spec fallback_option(Minga.Config.Options.server() | nil, atom(), atom() | nil) :: term()
  defp fallback_option(options_server, name, filetype) do
    case safe_get_for_filetype(options_server, name, filetype) do
      {:ok, value} -> value
      :error -> Minga.Config.Options.default(name)
    end
  end

  @spec safe_get_for_filetype(Minga.Config.Options.server() | nil, atom(), atom() | nil) ::
          {:ok, term()} | :error
  defp safe_get_for_filetype(nil, name, filetype),
    do: safe_get_for_filetype(Minga.Config.Options.default_server(), name, filetype)

  defp safe_get_for_filetype(server, name, filetype) when is_pid(server) do
    if Process.alive?(server) do
      {:ok, Minga.Config.Options.get_for_filetype(server, name, filetype)}
    else
      :error
    end
  end

  defp safe_get_for_filetype(server, name, filetype) when is_atom(server) do
    table = :"#{server}_ets"

    if :ets.whereis(table) == :undefined do
      :error
    else
      {:ok, Minga.Config.Options.get_for_filetype(server, name, filetype)}
    end
  end

  # Buffer-local option names that get pre-populated from filetype/global
  # defaults at buffer creation time. This avoids cross-process calls to
  # the global Options agent on every keystroke or render frame.
  @buffer_local_options [
    :tab_width,
    :indent_with,
    :wrap,
    :linebreak,
    :breakindent,
    :scroll_margin,
    :autopair,
    :autopair_block,
    :clipboard,
    :show_invisible,
    :trim_trailing_whitespace,
    :insert_final_newline,
    :format_on_save,
    :auto_save_delay_ms,
    :formatter,
    :line_numbers
  ]

  @spec resolved_buffer_local_options(state()) :: %{atom() => term()}
  defp resolved_buffer_local_options(state) do
    Map.new(@buffer_local_options, fn name -> {name, resolve_option(state, name)} end)
  end

  @spec normalize_options_server(term() | nil) :: Minga.Config.Options.server()
  defp normalize_options_server(nil), do: Minga.Config.Options.default_server()
  defp normalize_options_server(server), do: Minga.Config.Options.validate_server!(server)

  @spec seed_options(Minga.Config.Options.server() | nil, atom()) :: %{atom() => term()}
  defp seed_options(options_server, filetype) do
    Map.new(@buffer_local_options, fn name ->
      {name,
       case safe_get_for_filetype(options_server, name, filetype) do
         {:ok, value} -> value
         :error -> Minga.Config.Options.default(name)
       end}
    end)
  end

  @spec reseed_options(BufState.t(), atom()) :: %{atom() => term()}
  defp reseed_options(%{options: options, explicit_options: explicit_options} = state, filetype) do
    explicit_values = Map.take(options, MapSet.to_list(explicit_options))

    seed_options(state.options_server, filetype)
    |> Map.merge(explicit_values)
  end

  @spec stage_fork_content(
          (String.t() -> :ok | {:conflict, term()} | {:error, term()}) | nil,
          String.t()
        ) :: :ok | {:conflict, term()} | {:error, term()}
  defp stage_fork_content(nil, _fork_content), do: :ok

  defp stage_fork_content(staging, fork_content) do
    staging.(fork_content)
  catch
    :exit, reason -> {:error, {:fork_staging_failed, reason}}
  end

  @spec mutation_generation(FileMutation.identity(), state()) :: non_neg_integer() | nil
  defp mutation_generation({:project_view, _source_id}, _state), do: nil
  defp mutation_generation(_identity, state), do: BufState.version(state)

  @spec replace_content_state(state(), String.t(), BufState.edit_source()) :: state()
  defp replace_content_state(state, new_content, source) do
    replace_content_document_state(state, Document.new(new_content), source)
  end

  @spec replace_content_preserving_cursor_state(state(), String.t(), BufState.edit_source()) ::
          state()
  defp replace_content_preserving_cursor_state(state, new_content, source) do
    new_document =
      new_content
      |> Document.new()
      |> Document.move_to(Document.cursor(state.document))

    replace_content_document_state(state, new_document, source)
  end

  # An agent replacement records its changed regions; any other keeps the whole-buffer patch.
  @spec replace_content_at_version(state(), String.t(), BufState.edit_source()) :: state()
  defp replace_content_at_version(state, new_content, source)
       when source == :agent or Author.is_key(source),
       do: replace_content_by_changes(state, new_content, source)

  defp replace_content_at_version(state, new_content, source),
    do: replace_content_preserving_cursor_state(state, new_content, source)

  # Records an agent's whole-content replacement as one undo entry with one patch per changed
  # region, so each change keeps its author and step. The document, cursor, decorations, dirty
  # state, version and change event match `replace_content_preserving_cursor_state/3`, and an
  # unchanged replacement is no edit, as on that path.
  @spec replace_content_by_changes(
          state(),
          String.t(),
          BufState.edit_source(),
          FileMutation.geometry(),
          :direct | [DraftOrigins.range()]
        ) :: state()
  defp replace_content_by_changes(
         state,
         new_content,
         source,
         geometry \\ :whole,
         origins \\ :direct
       ) do
    new_document =
      new_content
      |> Document.new()
      |> Document.move_to(Document.cursor(state.document))

    if unchanged_replacement?(state, new_document) do
      keep_unchanged_content(state, new_document)
    else
      patches = replacement_patches(state.document, new_document, geometry)

      state
      |> record_replacement(new_document, source, patches, origins, geometry)
      |> mark_dirty()
      |> Map.put(:decorations, Decorations.new())
      |> record_installed(state, EditSource.from_undo_source(source))
    end
  end

  @spec record_replacement(
          state(),
          Document.t(),
          BufState.edit_source(),
          nonempty_list(UndoPatch.t()),
          :direct | [DraftOrigins.range()],
          FileMutation.geometry()
        ) :: state()
  defp record_replacement(state, document, source, patches, :direct, {:positioned, _}) do
    version = BufState.version(state)

    install_document(state, document, fn history ->
      UndoHistory.record_positioned_batch(
        history,
        version,
        patches,
        source,
        now_ms(),
        edit_wall_time(source)
      )
    end)
  end

  defp record_replacement(state, document, source, patches, :direct, _geometry),
    do: push_undo_batch(state, document, source, patches)

  defp record_replacement(state, document, source, patches, origins, geometry) do
    version = BufState.version(state)
    alignment = if geometry == :whole, do: :derived, else: :exact

    install_document(
      state,
      document,
      &UndoHistory.record_publication(&1, version, patches, source, origins, alignment)
    )
  end

  @spec fork_publication(
          :base | Minga.Core.Diff.projected_merge(),
          {Document.t(), binary()},
          Document.t(),
          Document.t(),
          binary(),
          DraftOrigins.t()
        ) :: {binary(), FileMutation.geometry(), [DraftOrigins.range()]}
  defp fork_publication(:base, {_document, ancestor}, _parent, _fork, fork_content, origins) do
    splices = DraftOrigins.splices_from_base(origins, ancestor, fork_content)
    {fork_content, splices, DraftOrigins.ranges(origins)}
  end

  defp fork_publication(
         {{lines, placements}, alignment},
         {ancestor, _content},
         parent,
         fork,
         _bytes,
         origins
       ) do
    merged = Enum.join(lines, "\n")

    {geometry, attribution} =
      DraftOrigins.replay(
        origins,
        ancestor,
        parent,
        fork,
        merged,
        placements,
        alignment
      )

    {merged, geometry, attribution}
  end

  @spec replacement_patches(Document.t(), Document.t(), FileMutation.geometry()) ::
          nonempty_list(UndoPatch.t())
  defp replacement_patches(old, new, :whole), do: region_patches(old, new)

  defp replacement_patches(old, new, {:positioned, splices}),
    do: replacement_patches(old, new, splices)

  defp replacement_patches(old, new, []), do: [UndoPatch.from_documents(old, new)]

  defp replacement_patches(old, _new, [_ | _] = splices) do
    cursor = Document.cursor(old)

    Enum.map(splices, fn {start, removed, inserted} ->
      UndoPatch.replacement(start, removed, inserted, cursor)
    end)
  end

  @spec replace_content_document_state(state(), Document.t(), BufState.edit_source()) :: state()
  defp replace_content_document_state(state, new_document, source) do
    if unchanged_replacement?(state, new_document) do
      keep_unchanged_content(state, new_document)
    else
      event_source = EditSource.from_undo_source(source)
      apply_operation(state, {:full, new_document}, event_source, {:force_full, source, :clear})
    end
  end

  # A replacement with the text the buffer already holds is no edit: no undo entry, no new version, no dirty mark
  # and no change for consumers, so the parser, the renderer and language servers keep what they have. Only the
  # cursor moves where the replacement would have put it.
  @spec unchanged_replacement?(state(), Document.t()) :: boolean()
  defp unchanged_replacement?(state, new_document),
    do: Document.content(state.document) == Document.content(new_document)

  @spec keep_unchanged_content(state(), Document.t()) :: state()
  defp keep_unchanged_content(state, new_document),
    do: %{state | document: Document.move_to(state.document, Document.cursor(new_document))}

  @spec current_overwrite_marker(state()) :: overwrite_marker()
  defp current_overwrite_marker(state),
    do:
      {BufState.version(state), ChangeLog.sequence(state.change_log),
       Document.cursor(state.document)}

  @spec char_line_identity(state()) :: char_line_target()
  defp char_line_identity(state), do: {self(), state.file_path, current_overwrite_marker(state)}

  @spec commit_current_char_line_edit(state(), char_line_edit()) ::
          {:reply, :ok | {:error, :invalid_range}, state()}
  defp commit_current_char_line_edit(state, edit) do
    {line, _} = Document.cursor(state.document)
    doc = Cursor.place(state.document, {line, edit.undo_col})

    case Operation.replace_byte_range(
           doc,
           {line, edit.start_col},
           edit.remove_bytes,
           edit.replacement
         ) do
      {:error, :invalid_range} = error ->
        {:reply, error, state}

      result ->
        state =
          %{state | document: doc}
          |> break_operator_coalescing()
          |> record_operation(result, EditSource.user())

        {:reply, :ok, %{state | document: Cursor.place(state.document, {line, edit.cursor_col})}}
    end
  end

  @spec break_operator_coalescing(state()) :: state()
  defp break_operator_coalescing(state) do
    %{state | undo_history: UndoHistory.break_coalescing(state.undo_history)}
  end

  @spec commit_char_operator_range(state(), Char.operator_range(), :delete | :change | :yank) ::
          {:reply, char_operator_result(), state()}
  defp commit_char_operator_range(state, :no_motion, _action),
    do: {:reply, :no_motion, state}

  defp commit_char_operator_range(state, :empty, _action),
    do: {:reply, {:ok, :empty}, break_operator_coalescing(state)}

  defp commit_char_operator_range(state, {:charwise, first, last}, action) do
    text = Document.content_between_inclusive(state.document, first, last)
    state = apply_char_operator_range(break_operator_coalescing(state), action, first, last)
    {:reply, {:ok, text, first, last}, state}
  end

  @spec commit_around_word(
          state(),
          :delete | :change | :yank,
          Document.position(),
          Document.position(),
          Minga.Core.WidthOracle.t()
        ) ::
          {:reply, around_word_operator_result(), state()}
  defp commit_around_word(state, :delete, first, last, oracle) do
    case TextObject.around_word_delete_range(state.document, first, last) do
      {:charwise, first, last} ->
        commit_around_word_chars(state, :delete, first, last)

      {:linewise, first_line, last_line} ->
        commit_around_word_rows(state, first_line, last_line, oracle)
    end
  end

  defp commit_around_word(state, action, first, last, _oracle),
    do: commit_around_word_chars(state, action, first, last)

  @spec commit_around_word_chars(
          state(),
          :delete | :change | :yank,
          Document.position(),
          Document.position()
        ) ::
          {:reply, around_word_operator_result(), state()}
  defp commit_around_word_chars(state, action, first, last) do
    {:reply, {:ok, text, first, last}, state} =
      commit_char_operator_range(state, {:charwise, first, last}, action)

    {:reply, {:ok, :charwise, text, first, last}, state}
  end

  @spec commit_around_word_rows(
          state(),
          non_neg_integer(),
          non_neg_integer(),
          Minga.Core.WidthOracle.t()
        ) ::
          {:reply, around_word_operator_result(), state()}
  defp commit_around_word_rows(state, first, last, oracle) do
    text = Selection.linewise_register_text(state.document, first, last)
    opts = [oracle: oracle, tab_width: resolve_option(state, :tab_width)]
    result = Operation.delete_around_word_rows(state.document, first, last, opts)

    state =
      state
      |> break_operator_coalescing()
      |> record_operation(result, EditSource.user())

    {:reply, {:ok, :linewise, text, {first, 0}, {last, 0}}, state}
  end

  @spec apply_char_operator_range(
          state(),
          :delete | :change | :yank,
          Document.position(),
          Document.position()
        ) ::
          state()
  defp apply_char_operator_range(state, :yank, first, _last),
    do: %{state | document: Cursor.place(state.document, first)}

  defp apply_char_operator_range(state, action, {line, col} = first, last) do
    result = Operation.delete_range(state.document, first, last)
    state = record_operation(state, result, EditSource.user())

    if action == :delete do
      {_, end_col} = Minga.Editing.line_end(state.document, {line, 0})
      %{state | document: Cursor.place(state.document, {line, min(col, end_col)})}
    else
      state
    end
  end

  @spec record_operation(state(), Operation.result(), EditSource.t()) :: state()
  defp record_operation(state, :unchanged, _event_source), do: state

  defp record_operation(state, {:edited, doc, delta}, event_source) do
    state
    |> push_undo(doc, EditSource.to_undo_source(event_source), delta)
    |> mark_dirty()
    |> record_review_edit(state, [delta], event_source)
    |> record_edit(delta, event_source)
  end

  # A line shift is one undo step, but subscribers see one delta per changed line.
  # Each delta advances the version and the change sequence exactly as a separate edit of that line would.
  # Subscribers order changes by sequence.
  @spec record_shift(state(), Document.t(), [EditDelta.t()], UndoPatch.t(), EditSource.t()) ::
          state()
  defp record_shift(state, new_doc, deltas, patch, source) do
    version = BufState.version(state)
    undo_source = EditSource.to_undo_source(source)
    first_sequence = ChangeLog.sequence(state.change_log) + 1
    previous = state

    state =
      state
      |> install_document(
        new_doc,
        &UndoHistory.record_edit(
          &1,
          version,
          patch,
          undo_source,
          now_ms(),
          edit_wall_time(undo_source)
        )
      )
      |> publish_change_log(ChangeLog.record_changes(state.change_log, deltas))

    deltas
    |> Enum.with_index(first_sequence)
    |> Enum.reduce(state, fn {delta, sequence}, acc ->
      acc |> BufState.mark_dirty() |> track_edit(delta, source, sequence)
    end)
    |> record_review_edit(previous, deltas, source)
    |> schedule_swap_write()
    |> schedule_auto_save()
  end

  @spec apply_operation(state(), operation_result(), EditSource.t(), operation_opts()) :: state()
  defp apply_operation(
         state,
         {:delta, new_buf, delta},
         source,
         {:force_delta, undo_source, :record_delta}
       ) do
    state
    |> push_undo_force(new_buf, undo_source, delta)
    |> mark_dirty()
    |> record_review_edit(state, [delta], source)
    |> record_edit(delta, source)
  end

  defp apply_operation(state, {:batch, new_buf, patches}, source, {:batch, undo_source, :clear}) do
    state
    |> push_undo_batch(new_buf, undo_source, patches)
    |> mark_dirty()
    |> record_installed(state, source)
  end

  defp apply_operation(
         state,
         {:delta, new_buf, delta},
         source,
         {:force_delta, undo_source, :clear}
       ) do
    state
    |> push_undo_force(new_buf, undo_source, delta)
    |> mark_dirty()
    |> record_installed(state, source)
  end

  defp apply_operation(state, {:full, new_buf}, source, {:force_full, undo_source, :clear}) do
    state
    |> push_undo_force_full(new_buf, undo_source)
    |> mark_dirty()
    # Reset decorations so search highlights, diagnostics, and agent
    # decorations don't stay anchored to text that no longer exists, matching
    # replace_generated_content and accept_saved_content. They are reset before
    # the change is recorded, so recording it has nothing to move.
    |> Map.put(:decorations, Decorations.new())
    |> record_installed(state, source)
  end

  defp apply_operation(state, {:full, new_buf}, source, {:full, undo_source, :clear}) do
    state
    |> push_undo_full(new_buf, undo_source)
    |> mark_dirty()
    |> clear_edits(source)
  end

  @spec push_undo(state(), Document.t(), BufState.edit_source(), EditDelta.t()) :: state()
  defp push_undo(state, new_buf, source, delta) do
    patch = UndoPatch.from_delta(delta, state.document)
    version = BufState.version(state)

    install_document(
      state,
      new_buf,
      &UndoHistory.record_edit(&1, version, patch, source, now_ms(), edit_wall_time(source))
    )
  end

  @spec push_undo_full(state(), Document.t(), BufState.edit_source()) :: state()
  defp push_undo_full(state, new_buf, source) do
    patches = region_patches(state.document, new_buf)
    version = BufState.version(state)

    install_document(
      state,
      new_buf,
      &UndoHistory.record_edit(&1, version, patches, source, now_ms(), edit_wall_time(source))
    )
  end

  @spec push_undo_batch(state(), Document.t(), BufState.edit_source(), [UndoPatch.t()]) :: state()
  defp push_undo_batch(state, new_buf, source, patches) do
    version = BufState.version(state)

    install_document(
      state,
      new_buf,
      &UndoHistory.record_edit_batch(
        &1,
        version,
        patches,
        source,
        now_ms(),
        edit_wall_time(source)
      )
    )
  end

  @spec push_undo_force(state(), Document.t(), BufState.edit_source(), EditDelta.t()) :: state()
  defp push_undo_force(state, new_buf, source, delta) do
    patch = UndoPatch.from_delta(delta, state.document)
    version = BufState.version(state)

    install_document(
      state,
      new_buf,
      &UndoHistory.record_edit_force(&1, version, patch, source, now_ms(), edit_wall_time(source))
    )
  end

  @spec push_undo_force_full(state(), Document.t(), BufState.edit_source()) :: state()
  defp push_undo_force_full(state, new_buf, source) do
    patches = replacement_history(state.document, new_buf, source)
    version = BufState.version(state)

    install_document(
      state,
      new_buf,
      &UndoHistory.record_edit_batch(
        &1,
        version,
        patches,
        source,
        now_ms(),
        edit_wall_time(source)
      )
    )
  end

  # The one place a content change installs its document and history.
  # The history must describe the document before the change, and the recorded history the document after it.
  # Both size checks are O(1). When either fails, or recording raises, authorship is lost but the buffer survives.
  @spec install_document(state(), Document.t(), (UndoHistory.t() -> UndoHistory.t())) :: state()
  defp install_document(state, document, record) do
    history =
      state.undo_history
      |> history_in_step(state, state.document, :before)
      |> UndoHistory.before_change(state.document)
      |> record_history(state, document, record)
      |> UndoHistory.before_change(nil)
      |> history_in_step(state, document, :after)
      |> UndoHistory.checkpoint_local_marks(state.undo_history, state.local_marks)

    {merged, history} = UndoHistory.take_inline_merges(history)
    state = %{state | document: document, undo_history: history}
    log_inline_merges(state, merged)
    schedule_compaction(state)
  end

  # Steps recording merged on the edit path (past twice the run budget) get the same *Messages* line as a slice's.
  @spec log_inline_merges(state(), [{UndoHistory.minga_group(), UndoHistory.minga_group()}]) ::
          :ok
  defp log_inline_merges(_state, []), do: :ok

  defp log_inline_merges(state, merged) do
    runs = state.undo_history |> UndoHistory.provenance() |> Provenance.run_count()

    log_to_messages(
      state,
      "Compacted Minga's history in #{display_name_from_state(state)} while recording: " <>
        "merged #{merged_steps(merged)}; #{runs} runs remain",
      :info
    )
  end

  # A Minga step left the history over its run budget: compact it in slices between messages, off the edit path.
  @spec schedule_compaction(state()) :: state()
  defp schedule_compaction(%{compaction_scheduled: false} = state) do
    if UndoHistory.compaction_wanted?(state.undo_history) do
      send(self(), :compact_history)
      %{state | compaction_scheduled: true}
    else
      state
    end
  end

  defp schedule_compaction(state), do: state

  # One *Messages* line for what SPC a u reverted, and one for each edit of yours it dropped from undo.
  @spec log_reverted_steps(state(), Document.t(), UndoHistory.reject_summary()) :: :ok
  defp log_reverted_steps(state, document, summary) do
    name = display_name_from_state(state)
    others = Enum.map_join(summary.tasks, ", ", &task_label/1)
    with_others = if others == "", do: "", else: ", with #{others},"

    case summary.held do
      nil ->
        log_to_messages(
          state,
          "Reverted #{task_label(summary.task)}#{with_others} in #{name} (#{summary.reverted} step(s))",
          :info
        )

      {kind, offset} ->
        {line, _column} = Position.from_point(document, offset)

        log_to_messages(
          state,
          "Reverted #{summary.reverted} of #{summary.total} steps of #{task_label(summary.task)}#{with_others} in " <>
            "#{name}; " <> hold_advice(kind, line, "the rest"),
          :info
        )
    end

    for offset <- summary.dropped do
      {line, _column} = Position.from_point(document, offset)

      log_to_messages(
        state,
        "Dropped your edit near line #{line + 1} of #{name} from undo: " <>
          "Minga had rewritten all of it inside the reverted change",
        :info
      )
    end

    :ok
  end

  # What the user can do about the edit that holds a task's steps: undo it, or nothing when it left the undo history.
  @spec hold_advice(:yours | :permanent, non_neg_integer(), String.t()) :: String.t()
  defp hold_advice(:yours, line, held),
    do: "your edit near line #{line + 1} holds #{held}; undo it (u), then SPC a u again"

  defp hold_advice(:permanent, line, held),
    do:
      "an edit near line #{line + 1} that is no longer in your undo history holds #{held}, " <>
        "so they cannot be reverted exactly"

  # Names the steps a compaction slice merged, the first few in full.
  @spec merged_steps([{UndoHistory.minga_group(), UndoHistory.minga_group()}]) :: String.t()
  defp merged_steps(pairs) do
    {shown, rest} = Enum.split(pairs, 3)

    named =
      Enum.map_join(shown, ", ", fn {old, new} -> "#{step_label(old)} into #{step_label(new)}" end)

    if rest == [], do: named, else: named <> " and #{length(rest)} more"
  end

  @spec step_label(UndoHistory.minga_group()) :: String.t()
  defp step_label({:minga, task_id, step_id}), do: "task #{task_id} step #{step_id}"
  defp step_label({:untasked, n}), do: "untasked edit #{n}"

  @spec task_label(UndoHistory.task()) :: String.t()
  defp task_label({:minga, :untasked}), do: "Minga's edits without a task"
  defp task_label({:minga, task_id}), do: "Minga task #{task_id}"

  # Reloading the saved bytes abandons dirty decisions as well as dirty text.
  @spec reload_history(state(), Document.t(), binary()) :: UndoHistory.t()
  defp reload_history(state, new_document, bytes) do
    checkpoint = if BufState.dirty?(state), do: state.swap.saved

    with {_, snapshot} <- checkpoint,
         {:ok, saved} <- UndoHistory.restore_snapshot(state.undo_history, snapshot, bytes) do
      saved
    else
      _no_matching_checkpoint -> reload_changed_history(state, new_document)
    end
  end

  @spec reload_changed_history(state(), Document.t()) :: UndoHistory.t()
  defp reload_changed_history(state, new_document) do
    state.undo_history
    |> history_in_step(state, state.document, :before)
    |> record_history(state, new_document, &UndoHistory.reload(&1, state.document, new_document))
    |> history_in_step(state, new_document, :after)
  end

  @spec with_history_in_step(state()) :: state()
  defp with_history_in_step(state),
    do: %{
      state
      | undo_history: history_in_step(state.undo_history, state, state.document, :before)
    }

  @spec record_history(
          UndoHistory.t(),
          state(),
          Document.t(),
          (UndoHistory.t() -> UndoHistory.t())
        ) :: UndoHistory.t()
  defp record_history(history, state, document, record) do
    record.(history)
  rescue
    exception -> lost_history(state, document, Exception.message(exception))
  end

  @spec history_in_step(UndoHistory.t(), state(), Document.t(), :before | :after) ::
          UndoHistory.t()
  defp history_in_step(history, state, document, moment) do
    if UndoHistory.size(history) == Document.content_byte_size(document),
      do: history,
      else:
        lost_history(
          state,
          document,
          "history describes #{UndoHistory.size(history)} bytes #{moment} an edit, " <>
            "the document #{Document.content_byte_size(document)}"
        )
  end

  # Runs a history operation the buffer process cannot let crash it: on an exception the history starts again, as a
  # failed recording does, and the caller refuses the operation. The text is never touched.
  @spec guarded(state(), (UndoHistory.t() -> result)) ::
          result | {:history_reset, UndoHistory.t()}
        when result: term()
  defp guarded(state, operation) do
    operation.(state.undo_history)
  rescue
    exception ->
      {:history_reset, lost_history(state, state.document, Exception.message(exception))}
  end

  @spec move_history(state(), :undo | :redo, :plain | :review) ::
          {:reply, :ok | UndoHistory.blocked() | blocked_review() | {:error, history_error()},
           state()}
  defp move_history(state, operation, response) do
    state = with_history_in_step(state)
    version = BufState.version(state)
    step = if operation == :undo, do: &UndoHistory.undo/4, else: &UndoHistory.redo/4

    case guarded(state, &step.(&1, version, state.document, state.local_marks)) do
      {:history_reset, history} ->
        {:reply, {:error, :history_reset}, %{state | undo_history: history}}

      :empty ->
        {:reply, :ok, state}

      {:blocked, {:overlaps, _key}} = blocked ->
        {:reply, history_blocked(state.undo_history, blocked, response), state}

      {:error, reason} = error ->
        log_history_failure(operation, reason)
        {:reply, error, state}

      {:ok, restore, undo_history} ->
        log_undo_source(operation, restore.source)
        # History knows which rows were actually removed or restored. A text
        # diff cannot distinguish identical rows and must not move these marks.
        next =
          install_restore(
            %{state | local_marks: %{}, line_traversals: %{}},
            restore,
            undo_history
          )

        traversals = adjust_line_traversals(state.line_traversals, restore.mark_changes)
        {:reply, :ok, %{next | local_marks: restore.local_marks, line_traversals: traversals}}
    end
  end

  @spec history_blocked(UndoHistory.t(), UndoHistory.blocked(), :plain | :review) ::
          UndoHistory.blocked() | blocked_review()
  defp history_blocked(_history, blocked, :plain), do: blocked

  defp history_blocked(_history, {:blocked, {:overlaps, :you} = overlap}, :review),
    do: {:blocked, overlap, nil}

  defp history_blocked(history, {:blocked, {:overlaps, key} = overlap}, :review) do
    target =
      case UndoHistory.prepare_review(history, {:step, key}) do
        {:ok, target} -> {self(), target}
        :empty -> nil
      end

    {:blocked, overlap, target}
  end

  @spec admit_keep(state(), UndoHistory.review_target(), GenServer.from()) ::
          {:reply, :ok | {:error, review_error()}, state()} | {:noreply, state()}
  defp admit_keep(%{read_only: true} = state, _target, _from),
    do: {:reply, {:error, :read_only}, state}

  defp admit_keep(%{keep_observation: {_worker, _, _, _, _}} = state, _target, _from),
    do: {:reply, {:error, :review_in_progress}, state}

  defp admit_keep(%{storage: :local, file_path: path, buffer_type: :file} = state, target, from)
       when is_binary(path) do
    buffer = self()
    observe = state.keep_observer
    dirty? = BufState.dirty?(state)

    {worker, monitor} =
      spawn_monitor(fn -> send(buffer, {:keep_observed, self(), observe.(path, dirty?)}) end)

    {:noreply, %{state | keep_observation: {worker, monitor, from, path, target}}}
  end

  defp admit_keep(state, target, _from), do: publish_keep(state, target, :unproven)

  @spec publish_keep(state(), UndoHistory.review_target(), Observation.capture()) ::
          {:reply, :ok | {:error, review_error()}, state()}
  defp publish_keep(state, target, capture) do
    observation = saved_observation(capture)

    with {:ok, history} <- run_review(state, :keep, target, capture),
         {:ok, saved, evidence} <- projected_checkpoint(state, target, observation) do
      history = UndoHistory.bind_saved_keep(history, evidence)
      finish_keep(state, %{state | undo_history: history}, saved, target)
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  @spec saved_observation(Observation.capture()) :: UndoHistory.saved_observation()
  defp saved_observation({baseline, bytes}) when is_binary(bytes), do: {baseline, bytes}
  defp saved_observation(_unproven), do: :unproven

  @spec run_review(
          state(),
          :keep | :reject | :reject_preserving_cursor | :restore,
          review_target_input(),
          Observation.capture()
        ) ::
          {:ok, UndoHistory.t()}
          | {:ok, Restore.t(), UndoHistory.t()}
          | {:ok, Restore.t(), UndoHistory.t(), nonempty_list(UndoHistory.rejected_unit())}
          | UndoHistory.blocked()
          | {:error, review_error()}
  defp run_review(state, operation, input, capture \\ :unproven)
  defp run_review(%{read_only: true}, _operation, _input, _capture), do: {:error, :read_only}

  defp run_review(%{document: document, undo_history: history}, operation, input, capture) do
    if UndoHistory.size(history) == Document.content_byte_size(document) do
      case operation do
        :keep ->
          keep_with_observation(history, input, document, capture)

        reject when reject in [:reject, :reject_preserving_cursor] ->
          UndoHistory.reject_review(
            history,
            input,
            document,
            :crypto.strong_rand_bytes(16),
            reject == :reject_preserving_cursor
          )

        :restore ->
          UndoHistory.restore_review(history, input, document)
      end
    else
      {:error, :inconsistent_review}
    end
  rescue
    exception ->
      Minga.Log.error(:editor, "Buffer review refused: #{Exception.message(exception)}")
      {:error, :inconsistent_review}
  end

  @spec keep_with_observation(
          UndoHistory.t(),
          UndoHistory.review_target(),
          Document.t(),
          Observation.capture()
        ) :: {:ok, UndoHistory.t()} | {:error, :stale_review}
  defp keep_with_observation(history, target, document, :unproven),
    do: UndoHistory.keep_review(history, target, document)

  defp keep_with_observation(history, target, document, {baseline, _bytes}),
    do: UndoHistory.keep_review(history, target, document, baseline)

  # Starts the history again for `document`, logs why, and tells the user in *Messages*.
  @spec lost_history(state(), Document.t(), String.t()) :: UndoHistory.t()
  defp lost_history(state, document, reason) do
    Minga.Log.error(:editor, "Buffer history and authorship reset: #{reason}")

    name = display_name_from_state(state)
    message = "Undo history and authorship for #{name} were reset after an internal error."
    log_to_messages(state, message <> " Your text is unchanged.", :error)

    UndoHistory.reset(state.undo_history, document)
  end

  # Tests shrink the run budget to exercise draft compaction on small buffers.
  @spec history_options(keyword()) :: [
          {:run_budget, pos_integer()} | {:origin_scope, non_neg_integer()}
        ]
  defp history_options(opts) do
    <<scope::128>> = :crypto.strong_rand_bytes(16)

    case Keyword.fetch(opts, :history_run_budget) do
      {:ok, budget} when is_integer(budget) and budget > 0 ->
        [origin_scope: scope, run_budget: budget]

      _default ->
        [origin_scope: scope]
    end
  end

  # A formatter or a save transform keeps the author of every byte it did not change, so a line Minga wrote keeps its
  # mark when only its whitespace changed (ADR-0012 decision 11). Any other writer records changed regions.
  @spec replacement_history(Document.t(), Document.t(), BufState.edit_source()) ::
          nonempty_list(UndoPatch.t())
  defp replacement_history(old_document, new_document, source)
       when source in [:formatter, :save_transform] do
    case UndoPatch.whitespace_changes(old_document, new_document) do
      [] -> [UndoPatch.from_documents(old_document, new_document)]
      changes -> changes
    end
  end

  defp replacement_history(old_document, new_document, _source),
    do: region_patches(old_document, new_document)

  # A whole-content replacement records one patch per changed region.
  # The lines it left alone keep their authors, and nobody's text between two changes counts as rewritten.
  # An unchanged replacement still records one empty patch.
  @spec region_patches(Document.t(), Document.t()) :: nonempty_list(UndoPatch.t())
  defp region_patches(old_document, new_document) do
    case UndoPatch.changes(old_document, new_document) do
      [] -> [UndoPatch.from_documents(old_document, new_document)]
      changes -> changes
    end
  end

  @spec line_authors_in(state(), non_neg_integer(), non_neg_integer()) :: [[Provenance.author()]]
  defp line_authors_in(state, first_line, count) do
    line_count = Document.line_count(state.document)
    last_line = min(first_line + count, line_count) - 1

    if first_line > last_line,
      do: [],
      else: authors_in_lines(state, first_line, last_line, line_count)
  end

  @spec authors_in_lines(state(), non_neg_integer(), non_neg_integer(), pos_integer()) :: [
          [Provenance.author()]
        ]
  defp authors_in_lines(state, first_line, last_line, line_count) do
    document = state.document

    bounds =
      Enum.map(first_line..last_line//1, fn line ->
        {Lines.start_of(document, line), line_end(document, line, line_count)}
      end)

    spans =
      state.undo_history
      |> UndoHistory.provenance()
      |> Provenance.spans(
        Lines.start_of(document, first_line),
        line_end(document, last_line, line_count)
      )

    authors_by_line(bounds, spans)
  end

  @spec byte_on_line(Document.t(), Document.position()) :: non_neg_integer() | nil
  defp byte_on_line(document, {line, column}) do
    line_count = Document.line_count(document)

    if line < line_count do
      offset = Lines.start_of(document, line) + column
      if offset < line_end(document, line, line_count), do: offset
    end
  end

  # A line's bytes run up to the next line's start, so they include its newline.
  @spec line_end(Document.t(), non_neg_integer(), pos_integer()) :: non_neg_integer()
  defp line_end(document, line, line_count) when line + 1 < line_count,
    do: Lines.start_of(document, line + 1)

  defp line_end(document, _line, _line_count), do: Document.content_byte_size(document)

  # Both lists are in document order, so one walk assigns every span to the lines it covers.
  @spec authors_by_line([{non_neg_integer(), non_neg_integer()}], [Provenance.span()]) :: [
          [Provenance.author()]
        ]
  defp authors_by_line([], _spans), do: []

  defp authors_by_line([{line_start, line_end} | lines], spans) do
    spans = Enum.drop_while(spans, fn {_from, to, _author, _key} -> to <= line_start end)

    authors =
      spans
      |> Enum.take_while(fn {from, _to, _author, _key} -> from < line_end end)
      |> Enum.map(fn {_from, _to, author, _key} -> author end)
      |> Enum.uniq()

    [authors | authors_by_line(lines, spans)]
  end

  # Installs the document an undo, redo or agent revert produced.
  # It takes back its earlier version only when the history returned exactly to that state; otherwise it is new.
  @spec install_restore(state(), Restore.t(), UndoHistory.t()) :: state()
  defp install_restore(state, restore, history) do
    state
    |> restore_candidate(restore, history)
    |> restore_swap()
    |> record_installed(state, EditSource.from_undo_source(restore.source))
  end

  # An undo, a redo, a batch, a find and replace or a content replacement installs a whole document. Its consumers
  # are told the edits that lead there, so the parser, the renderer, decorations and a window's folds follow it as
  # they follow typing. A change too large to describe resets them.
  # Invariant: whenever the version changes, consumers are told, and unchanged text never makes them start over.
  # So a change that leaves every byte as it was and keeps the version is not published at all, and one that moves
  # the version is published as one zero-width edit at the start of the document, which every consumer follows as
  # an edit that changed nothing.
  @spec record_installed(state(), state(), EditSource.t()) :: state()
  defp record_installed(state, previous, source) do
    case DocumentChange.describe(previous.document, state.document, @max_described_bytes) do
      {:ok, deltas} -> record_described(state, deltas, source)
      {:cursor_only, shift} -> clear_edits(state, source, shift)
      :unchanged -> record_unchanged(state, previous, source)
      :too_large -> clear_edits(state, source)
    end
  end

  # A whole-text replacement (a reload, an agent's write the buffer adopts, generated content) knows the text before
  # and after it, so it tells change-log consumers what changed like any other edit: the regions
  # `DocumentChange.describe/3` finds, one change per region, each advancing the sequence by one, with no consumer
  # starting over; or an unknown change when the change is too large. Identical text is no change when the
  # version stayed, and one empty edit when the producer moved it. Only the text is described: undo, saved state
  # and decorations are the producer's own, so its new decorations, made for the new text, are not moved.
  # The source is unknown: the buffer cannot tell who wrote the text, only that no keystroke did.
  @spec record_replacement(state(), state()) :: state()
  defp record_replacement(state, previous) do
    decorations = state.decorations

    %{state | decorations: Decorations.new()}
    |> record_installed(previous, EditSource.unknown())
    |> Map.put(:decorations, decorations)
  end

  @spec record_unchanged(state(), state(), EditSource.t()) :: state()
  defp record_unchanged(state, previous, source) do
    if BufState.version(state) == BufState.version(previous),
      do: state,
      else: record_described(state, [EditDelta.insertion(0, {0, 0}, "", {0, 0})], source)
  end

  # Records deltas that describe a document already installed, each under its own change-log sequence.
  # The conflict index is read from the final document, and review state is rebuilt: the restore changed authorship
  # in ways the deltas do not describe.
  @spec record_described(state(), [EditDelta.t(), ...], EditSource.t()) :: state()
  defp record_described(state, deltas, source) do
    first_sequence = ChangeLog.sequence(state.change_log) + 1

    state =
      %{
        state
        | review_damage: nil,
          review_position_index: nil,
          conflict_index: ConflictIndex.new(state.document)
      }
      |> publish_change_log(ChangeLog.record_changes(state.change_log, deltas))
      |> adjust_local_marks(Enum.flat_map(deltas, &List.wrap(LocalMarks.geometry(&1))))

    deltas
    |> Enum.with_index(first_sequence)
    |> Enum.reduce(state, fn {delta, sequence}, acc ->
      acc = adjust_decorations(acc, delta)
      defer_buffer_changed(acc, delta, source, sequence)
      acc
    end)
  end

  @spec restore_candidate(state(), Restore.t(), UndoHistory.t()) :: state()
  defp restore_candidate(state, restore, history) do
    history = history_in_step(history, state, restore.document, :after)
    state = %{state | document: restore.document, undo_history: history}

    case restore.version do
      :advance -> BufState.mark_dirty(state)
      version -> state |> BufState.restore_version(version) |> BufState.sync_dirty()
    end
  end

  @spec restore_swap(state()) :: state()
  defp restore_swap(state) do
    if BufState.dirty?(state),
      do: state |> schedule_swap_write() |> schedule_auto_save(),
      else: state |> checkpoint_saved() |> cancel_auto_save_timer() |> retry_minga_waits_soon()
  end

  # Undoing back to the saved text leaves nothing to save, so Minga's waiting edits run once this request is done.
  @spec retry_minga_waits_soon(state()) :: state()
  defp retry_minga_waits_soon(state) do
    unless MingaWaits.empty?(state.minga_waits), do: send(self(), :retry_minga_waits)
    state
  end

  @spec projected_checkpoint(
          state(),
          UndoHistory.review_target(),
          UndoHistory.saved_observation()
        ) ::
          {:ok, UndoHistory.saved_checkpoint() | nil, Ledger.t() | nil}
          | {:error, UndoHistory.review_error()}
  defp projected_checkpoint(%{swap: %{saved: {_, _} = saved}} = state, target, observation) do
    if BufState.dirty?(state),
      do: UndoHistory.keep_in_checkpoint(state.undo_history, target, saved, observation),
      else: {:ok, saved, nil}
  end

  defp projected_checkpoint(_state, _target, _observation), do: {:ok, nil, nil}

  @spec finish_review_restore(state(), Restore.t(), UndoHistory.t(), result) ::
          {:reply, result | {:error, review_error()}, state()}
        when result: :ok | {:ok, nonempty_list(UndoHistory.rejected_unit())}
  defp finish_review_restore(state, restore, history, reply) do
    next = restore_candidate(state, restore, history)

    case commit_review_swap(state, next, state.swap.saved) do
      {:ok, next} ->
        # The review checkpoint is durable, but a review decision must not save the project file.
        next = cancel_auto_save_timer(next)
        publish_review_changed(next)

        {:reply, reply, clear_edits(next, EditSource.from_undo_source(restore.source))}

      {:error, reason, previous} ->
        {:reply, {:error, {:checkpoint_failed, reason}}, previous}
    end
  end

  @spec finish_keep(
          state(),
          state(),
          UndoHistory.saved_checkpoint() | nil,
          UndoHistory.review_target()
        ) :: {:reply, :ok | {:error, review_error()}, state()}
  defp finish_keep(previous, next, saved, target) do
    case commit_review_swap(previous, next, saved) do
      {:ok, next} ->
        next =
          next
          |> bind_kept_without_swap()
          |> then(&record_keep_damage(previous, &1, target))
          |> reconcile_kept()

        publish_review_changed(next)

        {:reply, :ok, next}

      {:error, reason, previous} ->
        {:reply, {:error, {:checkpoint_failed, reason}}, previous}
    end
  end

  @spec record_keep_damage(state(), state(), UndoHistory.review_target()) :: state()
  defp record_keep_damage(%{review_damage: nil, review_position_index: nil}, next, _target),
    do: next

  defp record_keep_damage(previous, next, target) do
    sites = UndoHistory.keep_sites(previous.undo_history, target)
    record_review_damage(previous, next, sites)
  end

  @spec record_review_damage(state(), state(), [Provenance.byte_range()]) :: state()
  defp record_review_damage(previous, next, sites) do
    before = renderer_review_lease(previous)
    after_keep = renderer_review_lease(next)

    next =
      revise_review_position(next, previous.review_position_index, before, after_keep, sites, [])

    if previous.review_damage do
      ranges = ReviewRibbon.damage_rows(previous.document, sites)

      damage = ReviewDamage.keep(previous.review_damage, before, after_keep, ranges)
      %{next | review_damage: damage}
    else
      next
    end
  end

  @spec bind_kept_without_swap(state(), binary() | nil) :: state()
  defp bind_kept_without_swap(state, saved_bytes \\ nil) do
    if not review_swap?(state) and not BufState.dirty?(state) and
         Ledger.has_witnesses?(UndoHistory.kept_review(state.undo_history)) do
      content = saved_bytes || Document.content(state.document)
      history = UndoHistory.bind_kept_after_save(state.undo_history, content)
      %{state | undo_history: history}
    else
      state
    end
  end

  @spec reconcile_kept(state()) :: state()
  defp reconcile_kept(state) do
    ledger = UndoHistory.kept_review(state.undo_history)
    state = watch_kept_repo(state, Ledger.bound?(ledger))

    case state do
      %{watching_kept_repo?: true, file_path: path, kept_proof: nil} when is_binary(path) ->
        buffer = self()
        saved = state.swap.saved
        prove = state.kept_proof_observer

        cache =
          case state.kept_proof_cache do
            {^path, ^ledger, cached} -> cached
            _new_projection -> nil
          end

        {worker, monitor} =
          spawn_monitor(fn ->
            send(buffer, {:kept_proved, self(), prove.(path, ledger, cache)})
          end)

        %{state | kept_proof: {worker, monitor, path, ledger, saved, false}}

      %{watching_kept_repo?: true, kept_proof: {worker, monitor, path, ledger, saved, false}} ->
        %{state | kept_proof: {worker, monitor, path, ledger, saved, true}}

      _unchanged ->
        state
    end
  end

  @spec watch_kept_repo(state(), boolean()) :: state()
  defp watch_kept_repo(%{watching_kept_repo?: watching?} = state, watching?), do: state

  defp watch_kept_repo(state, true) do
    Events.subscribe(:git_head_changed, registry: state.events_registry)
    %{state | watching_kept_repo?: true}
  end

  defp watch_kept_repo(state, false) do
    Events.unsubscribe(:git_head_changed, registry: state.events_registry)
    %{state | watching_kept_repo?: false, kept_proof_cache: nil}
  end

  @spec apply_kept_proof(state(), [Provenance.keep_interval()]) :: state()
  defp apply_kept_proof(state, []), do: state

  defp apply_kept_proof(state, intervals) do
    supplied_saved = if BufState.dirty?(state), do: state.swap.saved

    case UndoHistory.retire_kept_checkpoint(state.undo_history, supplied_saved, intervals) do
      {:ok, saved, saved_placements} ->
        {history, sites} = UndoHistory.retire_kept(state.undo_history, intervals)
        history = UndoHistory.prune_kept(history, saved_placements)
        saved = saved || state.swap.saved

        if history === state.undo_history and saved === state.swap.saved do
          state
        else
          install_kept_proof(state, history, saved, sites)
        end

      {:error, reason} ->
        log_swap_failure(state, {:review_checkpoint_failed, reason})
        state
    end
  end

  @spec install_kept_proof(
          state(),
          UndoHistory.t(),
          UndoHistory.saved_checkpoint() | nil,
          [Provenance.byte_range()]
        ) :: state()
  defp install_kept_proof(previous, history, saved, sites) do
    next = %{previous | undo_history: history}

    case commit_review_swap(previous, next, saved) do
      {:ok, next} ->
        if sites != [], do: publish_review_changed(next)

        next = record_review_damage(previous, next, sites)
        watch_kept_repo(next, Ledger.bound?(UndoHistory.kept_review(next.undo_history)))

      {:error, _reason, previous} ->
        previous
    end
  end

  @spec publish_review_changed(state()) :: :ok
  defp publish_review_changed(%{file_path: path} = state) when is_binary(path) do
    event = %Events.BufferEvent{buffer: self(), path: path}
    Events.broadcast(:buffer_review_changed, event, state.events_registry)
  end

  defp publish_review_changed(_scratch), do: :ok

  @spec install_git_authorship(state(), String.t(), GitAuthorship.observation()) :: state()
  defp install_git_authorship(state, path, ranges) do
    projection = GitAuthorship.new(ranges)
    sequence = ChangeLog.sequence(state.change_log)
    next = %{state | git_authorship: {path, sequence, projection}}

    case GitAuthorship.damage(current_git_authorship(state), projection) do
      [] ->
        next

      damage ->
        next = %{next | git_authorship_revision: state.git_authorship_revision + 1}
        before = renderer_review_lease(state)
        after_git = renderer_review_lease(next)

        review_damage =
          case damage do
            :reset -> nil
            ranges -> ReviewDamage.keep(state.review_damage, before, after_git, ranges)
          end

        publish_review_changed(next)
        %{next | review_damage: review_damage}
    end
  end

  @spec current_git_authorship(state()) :: GitAuthorship.t()
  defp current_git_authorship(%{file_path: path, git_authorship: {path, sequence, ink}} = state) do
    case ChangeLog.changes_since(state.change_log, sequence) do
      {:ok, _, deltas} -> GitAuthorship.through_edits(ink, deltas)
      {:reset_required, _} -> :unknown
    end
  end

  defp current_git_authorship(_state), do: :unknown

  @spec revise_review_position(
          state(),
          {non_neg_integer(), pos_integer(), ReviewPosition.t()} | nil,
          RendererConsume.review_lease(),
          RendererConsume.review_lease(),
          [Provenance.byte_range()],
          [EditDelta.t()]
        ) :: state()
  defp revise_review_position(
         state,
         {before, revision, index},
         {_buf, before, {revision, _}},
         {_owner, version, {next_revision, _}},
         sites,
         deltas
       ) do
    index = ReviewPosition.revise(index, state.undo_history, state.document, sites, deltas)
    %{state | review_position_index: {version, next_revision, index}}
  end

  defp revise_review_position(state, _index, _before, _after, _sites, _deltas),
    do: %{state | review_position_index: nil}

  @spec renderer_review_lease(state()) :: RendererConsume.review_lease()
  defp renderer_review_lease(state) do
    revision = UndoHistory.review_revision(state.undo_history)
    {self(), BufState.version(state), {revision, state.git_authorship_revision}}
  end

  @spec commit_review_swap(state(), state(), UndoHistory.saved_checkpoint() | nil) ::
          {:ok, state()} | {:error, term(), state()}
  defp commit_review_swap(previous, next, saved) do
    if review_swap?(next) do
      previous = revoke_swap_writes(previous)
      next = %{next | swap: SwapState.put_saved(previous.swap, saved)}

      case write_review_decision(next) do
        {:ok, next} ->
          {:ok, next}

        {:error, reason} ->
          failed_review_publication(previous, reason)
      end
    else
      {:ok, next}
    end
  end

  @spec failed_review_publication(state(), term()) :: {:error, term(), state()}
  defp failed_review_publication(previous, reason) do
    log_swap_failure(previous, {:review_checkpoint_failed, reason})
    previous = if BufState.dirty?(previous), do: schedule_swap_write(previous), else: previous
    {:error, reason, previous}
  end

  @spec write_review_decision(state()) :: {:ok, state()} | {:error, term()}
  defp write_review_decision(state) do
    if BufState.dirty?(state) do
      opts = SwapState.backend_options(state.swap, state.swap.generation)

      with :ok <- write_swap_now(state, state.file_path, opts),
           do: {:ok, review_swap_published(state)}
    else
      {state, saved} = capture_saved_review(state, Document.content(state.document))

      with :ok <- write_saved_swap(state, saved), do: {:ok, review_swap_published(state)}
    end
  end

  # UndoHistory is clock-free; the process owns the coalescing clock.
  @spec now_ms() :: integer()
  defp now_ms, do: System.monotonic_time(:millisecond)

  @spec edit_wall_time(BufState.edit_source()) :: integer() | nil
  defp edit_wall_time(:agent), do: System.system_time(:millisecond)
  defp edit_wall_time(source) when Author.is_key(source), do: System.system_time(:millisecond)
  defp edit_wall_time(_source), do: nil

  # Logs an undo or redo that was refused because its patch no longer applies.
  @spec log_history_failure(:undo | :redo | :undo_agent_session, UndoPatch.apply_error()) :: :ok
  defp log_history_failure(operation, reason) do
    Minga.Log.warning(
      :editor,
      "Buffer #{operation} refused: its patch does not apply (#{reason}); content and history are unchanged"
    )
  end

  # Logs undo/redo source for non-user edits (diagnostic, gated by :log_level_editor).
  @spec log_undo_source(:undo | :redo, BufState.edit_source()) :: :ok
  defp log_undo_source(_action, :user), do: :ok

  defp log_undo_source(:undo, source) do
    Minga.Log.debug(:editor, "Undo: #{undo_source_label(source)} edit")
  end

  defp log_undo_source(:redo, source) do
    Minga.Log.debug(:editor, "Redo: #{undo_source_label(source)} edit")
  end

  @spec undo_source_label(BufState.edit_source()) :: String.t()
  defp undo_source_label({kind, task_id, step}), do: "#{kind} (task #{task_id}, step #{step})"
  defp undo_source_label(source), do: Atom.to_string(source)

  @swap_debounce_ms 5_000

  @spec admit_current_swap(state()) :: state()
  defp admit_current_swap(%{swap: %{held_for_recovery: true}} = state), do: state

  defp admit_current_swap(%{buffer_type: :file, file_path: path} = state)
       when is_binary(path) do
    if BufState.dirty?(state) and SwapState.configured?(state.swap) do
      # Capture the bytes and the immutable history together. The worker encodes the history.
      content =
        Minga.Telemetry.span([:minga, :swap, :write], %{stage: :snapshot}, fn ->
          Document.content(state.document)
        end)

      case SwapState.admit(state.swap, path, capture_swap(state, content)) do
        {:start, snapshot, swap} -> start_swap_worker(%{state | swap: swap}, snapshot)
        {:pending, swap} -> %{state | swap: swap}
      end
    else
      state
    end
  end

  defp admit_current_swap(state), do: state

  @spec capture_swap(state(), binary()) :: SwapState.capture()
  defp capture_swap(state, content) do
    history =
      if UndoHistory.review_history?(state.undo_history), do: state.undo_history, else: nil

    {content, history, SwapState.committed(state.swap), BufState.file_hash(state)}
  end

  @spec prepare_swap(module(), String.t(), SwapState.capture(), keyword()) ::
          {:ok, term()} | {:error, term()}
  defp prepare_swap(backend, path, {content, nil, nil, _disk_hash}, opts),
    do: backend.prepare(path, content, opts)

  defp prepare_swap(backend, path, {content, history, committed, disk_hash}, opts) do
    dirty = if history, do: UndoHistory.snapshot(history, content), else: nil
    review = committed_review(:dirty, dirty, committed, Keyword.get(opts, :pending_checkpoint))

    opts =
      opts
      |> Keyword.delete(:pending_checkpoint)
      |> Keyword.put(:disk_base, disk_hash || :missing)
      |> Keyword.put(:review, review)

    backend.prepare(path, content, opts)
  end

  @spec committed_review(
          :clean | :dirty,
          binary() | nil,
          Swap.checkpoint() | nil,
          Swap.checkpoint() | nil
        ) :: Swap.review()
  defp committed_review(kind, dirty, nil, pending),
    do: %{kind: kind, dirty: dirty, saved: nil, text: nil, unreviewed: false, pending: pending}

  defp committed_review(kind, dirty, committed, pending),
    do: %{
      kind: kind,
      dirty: dirty,
      saved: committed.saved,
      text: committed.text,
      unreviewed: committed.unreviewed,
      pending: pending
    }

  @spec start_swap_worker(state(), SwapState.snapshot()) :: state()
  defp start_swap_worker(state, {generation, path, capture} = snapshot) do
    owner = self()
    backend = SwapState.backend(state.swap)
    opts = SwapState.backend_options(state.swap, generation)

    {worker, monitor} =
      spawn_monitor(fn ->
        run_swap_preparation(owner, generation, path, capture, backend, opts)
      end)

    %{state | swap: SwapState.worker_started(state.swap, snapshot, worker, monitor)}
  end

  @spec run_swap_preparation(
          pid(),
          SwapState.generation(),
          String.t(),
          SwapState.capture(),
          module(),
          keyword()
        ) :: :ok
  defp run_swap_preparation(owner, generation, path, {content, _, _, _} = capture, backend, opts) do
    owner_monitor = Process.monitor(owner)
    coordinator = self()

    io_worker =
      spawn_link(fn ->
        result =
          Minga.Telemetry.span(
            [:minga, :swap, :write],
            %{stage: :prepare, byte_count: byte_size(content)},
            fn -> prepare_swap(backend, path, capture, opts) end
          )

        send(coordinator, {:swap_prepare_result, result})
      end)

    receive do
      {:swap_prepare_result, result} ->
        Process.demonitor(owner_monitor, [:flush])
        send(owner, {:swap_prepared, self(), generation, result})
        :ok

      {:DOWN, ^owner_monitor, :process, ^owner, _reason} ->
        Process.exit(io_worker, :kill)
        :ok
    end
  end

  @spec handle_prepared_swap(state(), pid(), SwapState.generation(), term()) :: state()
  defp handle_prepared_swap(state, worker, generation, {:ok, prepared}) do
    case SwapState.publication_status(state.swap, worker, generation) do
      :current ->
        state
        |> publish_prepared_swap(prepared)
        |> handle_publication_result()
        |> complete_swap_work(worker, generation)

      :obsolete ->
        discard_prepared_swap(state, prepared)
        complete_swap_work(state, worker, generation)

      :unknown ->
        discard_prepared_swap(state, prepared)
        state
    end
  end

  defp handle_prepared_swap(state, worker, generation, {:error, reason}) do
    if SwapState.publication_status(state.swap, worker, generation) == :current do
      log_swap_failure(state, reason)
    end

    complete_swap_work(state, worker, generation)
  end

  @spec publish_prepared_swap(state(), term()) :: {state(), :ok | {:error, term()}}
  defp publish_prepared_swap(state, prepared) do
    backend = SwapState.backend(state.swap)

    result =
      Minga.Telemetry.span([:minga, :swap, :write], %{stage: :publish}, fn ->
        swap_backend_call(fn -> backend.publish(prepared) end)
      end)

    {state, result}
  end

  @spec handle_publication_result({state(), :ok | {:error, term()}}) :: state()
  defp handle_publication_result({state, :ok}), do: review_swap_published(state)

  defp handle_publication_result({state, {:error, reason}}) do
    log_swap_failure(state, reason)

    if not UndoHistory.review_history?(state.undo_history) and is_nil(state.swap.saved) do
      _result = delete_swap_file(state)
    end

    state
  end

  @spec discard_prepared_swap(state(), term()) :: :ok
  defp discard_prepared_swap(state, prepared) do
    backend = SwapState.backend(state.swap)

    case swap_backend_call(fn -> backend.discard(prepared) end) do
      :ok -> :ok
      {:error, reason} -> log_swap_failure(state, {:discard_failed, reason})
    end
  end

  @spec complete_swap_work(state(), pid(), SwapState.generation()) :: state()
  defp complete_swap_work(state, worker, generation) do
    case SwapState.complete(state.swap, worker, generation) do
      {:ok, monitor, pending, swap} ->
        Process.demonitor(monitor, [:flush])
        start_pending_swap(%{state | swap: swap}, pending)

      :unknown ->
        state
    end
  end

  @spec start_pending_swap(state(), SwapState.snapshot() | nil) :: state()
  defp start_pending_swap(state, nil), do: state
  defp start_pending_swap(state, snapshot), do: start_swap_worker(state, snapshot)

  @spec maybe_log_swap_worker_failure(state(), term()) :: :ok
  defp maybe_log_swap_worker_failure(state, reason) do
    log_swap_failure(state, {:worker_stopped, reason})
  end

  @spec log_swap_failure(state(), term()) :: :ok
  defp log_swap_failure(state, reason) do
    name = if is_binary(state.file_path), do: Path.basename(state.file_path), else: "buffer"
    Minga.Log.warning(:editor, "Failed to write swap file for #{name}: #{inspect(reason)}")
  end

  @spec swap_backend_call((-> term())) :: :ok | {:error, term()}
  defp swap_backend_call(operation) when is_function(operation, 0) do
    case operation.() do
      :ok -> :ok
      {:error, _reason} = error -> error
      other -> {:error, {:invalid_backend_result, other}}
    end
  rescue
    exception -> {:error, {exception.__struct__, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @spec revoke_swap_writes(state()) :: state()
  defp revoke_swap_writes(state) do
    {timer, active, swap} = SwapState.invalidate(state.swap)

    if is_reference(timer), do: Process.cancel_timer(timer)

    state = %{state | swap: swap}
    revoke_active_swap(state, active)
  end

  @spec revoke_active_swap(state(), SwapState.active_work() | nil) :: state()
  defp revoke_active_swap(state, nil), do: state

  defp revoke_active_swap(state, {{generation, _path, _content}, worker, monitor}) do
    Process.exit(worker, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^worker, _reason} -> :ok
    end

    discard_prepared_message(state, worker, generation)
    state
  end

  @spec discard_prepared_message(state(), pid(), SwapState.generation()) :: :ok
  defp discard_prepared_message(state, worker, generation) do
    receive do
      {:swap_prepared, ^worker, ^generation, {:ok, prepared}} ->
        discard_prepared_swap(state, prepared)

      {:swap_prepared, ^worker, ^generation, {:error, _reason}} ->
        :ok
    after
      0 -> :ok
    end
  end

  @spec clear_swap(state()) :: state()
  defp clear_swap(state) do
    state = revoke_swap_writes(state)
    state = %{state | swap: SwapState.put_saved(state.swap, nil)}

    case delete_swap_file(state) do
      :ok ->
        {_result, state} = retire_review_sources(state)
        state

      {:error, _reason} ->
        state
    end
  end

  @spec leave_file_swap(state()) :: state()
  defp leave_file_swap(state) do
    state = revoke_swap_writes(state)
    {_result, state} = discard_unsaved_swap(state)
    %{state | swap: SwapState.put_saved(state.swap, nil)}
  end

  @spec retarget_file_swap(state(), String.t()) :: state()
  defp retarget_file_swap(state, new_path) do
    if review_swap?(state) or map_size(state.swap.sources) > 0 do
      state = revoke_swap_writes(state)
      source = owned_review_source(state)

      state
      |> register_buffer_move(new_path)
      |> track_review_source(source)
      |> publish_retargeted_review()
    else
      state = state |> clear_swap() |> register_buffer_move(new_path)
      if BufState.dirty?(state), do: schedule_swap_write(state), else: state
    end
  end

  @spec register_buffer_move(state(), String.t()) :: state()
  defp register_buffer_move(state, path) do
    unregister_path(state)
    register_file_path(state.storage, state.buffer_type, path)
    put_swap_path(path, state.swap.directory)
    %{BufState.retarget_path(state, path) | swap: SwapState.published(state.swap)}
  end

  @spec owned_review_source(state()) :: Swap.identity() | nil
  defp owned_review_source(%{swap: %{held_for_recovery: true}}), do: nil

  defp owned_review_source(state) do
    source_path = Swap.swap_path(state.file_path, SwapState.backend_options(state.swap, 0))

    case Swap.read(source_path) do
      {:ok, meta, bytes} -> Swap.identity(meta, bytes)
      {:error, _reason} -> nil
    end
  end

  @spec publish_retargeted_review(state()) :: state()
  defp publish_retargeted_review(state) do
    case write_review_decision(state) do
      {:ok, state} ->
        state

      {:error, reason} ->
        log_swap_failure(state, {:review_retarget_failed, reason})

        log_to_messages(
          state,
          "Moved the buffer to #{state.file_path}, but could not move its review swap. The previous swap was left in place.",
          :warning
        )

        if BufState.dirty?(state), do: schedule_swap_write(state), else: state
    end
  end

  @spec mark_dirty(state()) :: state()
  defp mark_dirty(state) do
    state = BufState.mark_dirty(state)
    state = schedule_swap_write(state)
    schedule_auto_save(state)
  end

  @spec mark_saved(state(), Minga.Buffer.SaveState.metadata(), String.t()) :: state()
  defp mark_saved(state, metadata, content) do
    state
    |> BufState.mark_saved(metadata, content)
    |> checkpoint_saved(content)
    |> finish_saved(content)
  end

  # The save already captured its checkpoint and wrote it as pending before the file write. This promotes it.
  @spec mark_saved_staged(state(), Minga.Buffer.SaveState.metadata(), String.t()) :: state()
  defp mark_saved_staged(state, metadata, content) do
    state
    |> BufState.mark_saved(metadata, content)
    |> revoke_swap_writes()
    |> publish_saved_checkpoint(state.swap.saved)
    |> finish_saved(content)
  end

  @spec finish_saved(state(), String.t()) :: state()
  defp finish_saved(state, content) do
    state
    |> cancel_auto_save_timer()
    |> bind_kept_without_swap(content)
    |> reconcile_kept()
  end

  # Writes `content` to `path` through `write` and marks the buffer saved.
  # For the buffer's own file with unreviewed Minga changes, the checkpoint for `content` is written as pending first.
  # Then the file is written, then the checkpoint is promoted.
  # A run that stops between the two writes still finds a checkpoint for whichever bytes the file holds.
  # A failed file write drops the pending checkpoint and leaves the buffer as it was.
  # A failed pending write does not stop your save: the committed checkpoint and its text can still be rebased.
  @spec write_and_mark_saved(state(), String.t(), binary(), (-> :ok | {:error, term()})) ::
          {:ok, state()} | {:error, term(), state()}
  defp write_and_mark_saved(state, path, content, write) do
    case stage_save_checkpoint(state, path, content) do
      {:staged, next, previous} ->
        case write.() do
          :ok -> {:ok, mark_saved_staged(next, Persistence.file_metadata(next, path), content)}
          {:error, reason} -> {:error, reason, drop_pending_checkpoint(previous)}
        end

      :unstaged ->
        case write.() do
          :ok -> {:ok, mark_saved(state, Persistence.file_metadata(state, path), content)}
          {:error, reason} -> {:error, reason, state}
        end
    end
  end

  @spec stage_save_checkpoint(state(), String.t(), binary()) ::
          {:staged, state(), state()} | :unstaged
  defp stage_save_checkpoint(
         %{file_path: path, swap: %{held_for_recovery: false}} = state,
         path,
         content
       ) do
    # Only a buffer whose current or committed checkpoint has unreviewed Minga changes pays for the extra record write.
    if review_swap?(state) and
         (UndoHistory.unreviewed?(state.undo_history) or state.swap.saved_unreviewed) do
      previous = revoke_swap_writes(state)
      {next, _saved} = capture_saved_review(previous, content)

      case write_pending_record(previous, SwapState.committed(next.swap)) do
        :ok -> :ok
        {:error, reason} -> log_swap_failure(previous, {:pending_checkpoint_failed, reason})
      end

      {:staged, next, previous}
    else
      :unstaged
    end
  end

  defp stage_save_checkpoint(_state, _path, _content), do: :unstaged

  # Keeps whatever the record already protects (unsaved text, the committed checkpoint) and adds the pending one.
  @spec write_pending_record(state(), Swap.checkpoint()) :: :ok | {:error, term()}
  defp write_pending_record(state, pending) do
    if BufState.dirty?(state),
      do: write_dirty_pending_record(state, pending),
      else: write_clean_record(state.file_path, state.swap, pending)
  end

  @spec write_dirty_pending_record(state(), Swap.checkpoint()) :: :ok | {:error, term()}
  defp write_dirty_pending_record(state, pending) do
    opts =
      state.swap
      |> SwapState.backend_options(state.swap.generation)
      |> Keyword.put(:pending_checkpoint, pending)

    backend = SwapState.backend(state.swap)
    capture = capture_swap(state, Document.content(state.document))

    swap_backend_call(fn ->
      with {:ok, prepared} <- prepare_swap(backend, state.file_path, capture, opts),
           do: backend.publish(prepared)
    end)
  end

  # The file write failed, so the record goes back to what it held before the pending checkpoint.
  @spec drop_pending_checkpoint(state()) :: state()
  defp drop_pending_checkpoint(state) do
    cond do
      BufState.dirty?(state) ->
        schedule_swap_write(state)

      is_tuple(state.swap.saved) ->
        publish_saved_checkpoint(state, state.swap.saved)

      true ->
        _result = delete_swap_file(state)
        state
    end
  end

  @spec review_swap?(state()) :: boolean()
  defp review_swap?(%{buffer_type: :file, file_path: path} = state) when is_binary(path),
    do: SwapState.configured?(state.swap) and UndoHistory.review_history?(state.undo_history)

  defp review_swap?(_state), do: false

  @spec checkpoint_saved(state(), binary() | nil) :: state()
  defp checkpoint_saved(state, content \\ nil) do
    if review_swap?(state) do
      state = revoke_swap_writes(state)
      {state, saved} = capture_saved_review(state, content || Document.content(state.document))
      publish_saved_checkpoint(state, saved)
    else
      clear_swap(state)
    end
  end

  @spec publish_saved_checkpoint(state(), UndoHistory.saved_checkpoint()) :: state()
  defp publish_saved_checkpoint(state, saved) do
    case write_saved_swap(state, saved) do
      :ok ->
        review_swap_published(state)

      {:error, reason} ->
        log_swap_failure(state, {:review_checkpoint_failed, reason})

        log_to_messages(
          state,
          "The file text at #{state.file_path} is on disk, but its review history could not be saved: #{inspect(reason)}",
          :warning
        )

        state
    end
  end

  @spec capture_saved_review(state(), binary()) :: {state(), UndoHistory.saved_checkpoint()}
  defp capture_saved_review(state, content) do
    {history, saved} = UndoHistory.checkpoint(state.undo_history, content)
    unreviewed = UndoHistory.unreviewed?(history)

    swap =
      SwapState.put_checkpoint(
        state.swap,
        saved,
        Swap.review_text(content, unreviewed),
        unreviewed
      )

    {%{state | undo_history: history, swap: swap}, saved}
  end

  # Schedule a debounced swap file write. Cancels any pending timer
  # so rapid edits only produce one write after 5 seconds of quiet.
  @spec schedule_swap_write(state()) :: state()
  defp schedule_swap_write(%{buffer_type: :file, file_path: path} = state)
       when is_binary(path) do
    if SwapState.configured?(state.swap) do
      state = cancel_swap_timer(state)
      token = make_ref()
      timer_start = SwapState.timer_start(state.swap)
      timer = timer_start.(self(), {:write_swap, token}, @swap_debounce_ms)
      %{state | swap: SwapState.schedule(state.swap, timer, token)}
    else
      state
    end
  end

  defp schedule_swap_write(state), do: state

  @spec cancel_swap_timer(state()) :: state()
  defp cancel_swap_timer(state) do
    {timer, swap} = SwapState.take_timer(state.swap)

    if is_reference(timer), do: Process.cancel_timer(timer)

    %{state | swap: swap}
  end

  @spec apply_option_change(state(), atom()) :: state()
  defp apply_option_change(state, :auto_save_delay_ms) do
    if BufState.dirty?(state), do: schedule_auto_save(state), else: cancel_auto_save_timer(state)
  end

  defp apply_option_change(state, _name), do: state

  @typep auto_save_reply ::
           {:noreply, state()} | {:noreply, state(), {:continue, :retry_minga_waits}}

  @spec auto_save_file(state(), String.t()) :: auto_save_reply()
  defp auto_save_file(state, path) do
    case Persistence.file_info(state, path) do
      {:ok, %{mtime: disk_mtime, size: disk_size}} ->
        maybe_write_auto_save_file(state, path, disk_mtime, disk_size)

      {:error, :enoent} ->
        if is_nil(BufState.mtime(state)) do
          write_auto_save_file(state, path)
        else
          skip_auto_save(state, path, "file was deleted on disk")
        end

      {:error, reason} ->
        skip_auto_save(state, path, "could not stat file: #{inspect(reason)}")
    end
  end

  @spec maybe_write_auto_save_file(state(), String.t(), integer(), non_neg_integer()) ::
          auto_save_reply()
  defp maybe_write_auto_save_file(state, path, disk_mtime, disk_size) do
    if Persistence.changed_since_saved?(state, disk_mtime, disk_size) do
      skip_auto_save(state, path, "file changed on disk")
    else
      write_auto_save_file(state, path)
    end
  end

  @spec skip_auto_save(state(), String.t(), String.t()) :: {:noreply, state()}
  defp skip_auto_save(state, path, reason) do
    log_to_messages(
      state,
      "Auto-save skipped for #{display_path(path)}: #{reason}; reload or save explicitly.",
      :warning
    )

    {:noreply, clear_auto_save_timer(state)}
  end

  @spec write_auto_save_file(state(), String.t()) :: auto_save_reply()
  defp write_auto_save_file(state, path) do
    content = Document.content(state.document)

    case write_and_mark_saved(state, path, content, fn ->
           Persistence.write_content(state, path, content)
         end) do
      {:ok, new_state} ->
        broadcast_buffer_saved(new_state, path, :you, :auto)
        {:noreply, new_state, {:continue, :retry_minga_waits}}

      {:error, reason, state} ->
        log_to_messages(
          state,
          "Failed to auto-save #{display_path(path)}: #{inspect(reason)}",
          :warning
        )

        {:noreply, clear_auto_save_timer(state)}
    end
  end

  @spec broadcast_buffer_saved(
          state(),
          String.t(),
          Events.BufferEvent.author(),
          Events.BufferEvent.save_origin()
        ) :: :ok
  defp broadcast_buffer_saved(state, path, author \\ :you, save_origin \\ :manual) do
    Events.broadcast(
      :buffer_saved,
      %Events.BufferEvent{buffer: self(), path: path, author: author, save_origin: save_origin},
      state.events_registry
    )
  end

  # Who wrote the file in a Minga write: its task and step, or Minga without a task.
  @spec written_by(BufState.edit_source()) :: Events.BufferEvent.author()
  defp written_by(source) when Author.is_key(source), do: source
  defp written_by(:user), do: :you
  defp written_by(_untasked), do: :minga

  @spec broadcast_buffer_path_changed(String.t() | nil, state()) :: :ok
  defp broadcast_buffer_path_changed(path, %{file_path: path}), do: :ok

  defp broadcast_buffer_path_changed(_old_path, state) do
    Events.broadcast(
      :buffer_path_changed,
      %Events.BufferEvent{buffer: self(), path: state.file_path},
      state.events_registry
    )
  end

  @spec log_to_messages(state(), String.t(), Events.LogMessageEvent.level()) :: :ok
  defp log_to_messages(state, text, level) do
    Events.broadcast(
      :log_message,
      %Events.LogMessageEvent{text: text, level: level},
      state.events_registry
    )
  end

  @spec display_path(String.t()) :: String.t()
  defp display_path(path), do: Path.relative_to_cwd(path)

  @spec auto_save_enabled?(state()) :: boolean()
  defp auto_save_enabled?(state) do
    case resolve_option(state, :auto_save_delay_ms) do
      delay when is_integer(delay) and delay > 0 -> true
      _ -> false
    end
  end

  # Schedule a debounced auto-save. A value of 0 disables auto-save.
  @spec schedule_auto_save(state()) :: state()
  defp schedule_auto_save(%{buffer_type: :file, file_path: path} = state) when is_binary(path) do
    delay_ms = resolve_option(state, :auto_save_delay_ms)

    case delay_ms do
      delay when is_integer(delay) and delay > 0 ->
        state = cancel_auto_save_timer(state)
        token = make_ref()
        timer = Process.send_after(self(), {:auto_save, token}, delay)
        %{state | auto_save_timer: timer, auto_save_token: token}

      _ ->
        cancel_auto_save_timer(state)
    end
  end

  defp schedule_auto_save(state), do: state

  @spec cancel_auto_save_timer(state()) :: state()
  defp cancel_auto_save_timer(%{auto_save_timer: nil} = state), do: clear_auto_save_timer(state)

  defp cancel_auto_save_timer(%{auto_save_timer: timer, auto_save_token: token} = state)
       when is_reference(timer) and is_reference(token) do
    Process.cancel_timer(timer)
    flush_auto_save_message(token)
    clear_auto_save_timer(state)
  end

  @spec clear_auto_save_timer(state()) :: state()
  defp clear_auto_save_timer(state), do: %{state | auto_save_timer: nil, auto_save_token: nil}

  @spec flush_auto_save_message(reference()) :: :ok
  defp flush_auto_save_message(token) do
    receive do
      {:auto_save, ^token} -> :ok
    after
      0 -> :ok
    end
  end

  @spec delete_swap_file(state()) :: :ok | {:error, term()}
  defp delete_swap_file(%{swap: %{held_for_recovery: true}}), do: :ok

  defp delete_swap_file(%{file_path: path} = state) when is_binary(path) do
    if SwapState.configured?(state.swap) do
      delete_configured_swap(state, path)
    else
      :ok
    end
  end

  defp delete_swap_file(_state), do: :ok

  @spec delete_configured_swap(state(), String.t()) :: :ok | {:error, term()}
  defp delete_configured_swap(state, path) do
    backend = SwapState.backend(state.swap)
    opts = SwapState.backend_options(state.swap, 0)

    case swap_backend_call(fn -> backend.delete(path, opts) end) do
      :ok ->
        :ok

      {:error, reason} = error ->
        log_swap_failure(state, {:delete_failed, reason})
        error
    end
  end

  # ── Conflict selection ──

  @spec conflict_region(Entry.t()) :: Conflict.region()
  defp conflict_region(%Entry{start_line: start_line, end_line: end_line}),
    do: %{start_line: start_line, end_line: end_line}

  @spec find_conflict([Entry.t()], Conflict.target()) :: {Entry.t(), non_neg_integer()} | nil
  defp find_conflict(entries, {:cursor, line}) do
    case MergeConflict.at_line(entries, line) do
      %Entry{} = entry -> {entry, line}
      nil -> nil
    end
  end

  defp find_conflict(entries, {:region, %{start_line: start_line, end_line: end_line}}) do
    case Enum.find(entries, &match?(%Entry{start_line: ^start_line, end_line: ^end_line}, &1)) do
      %Entry{} = entry -> {entry, start_line}
      nil -> nil
    end
  end

  # ── Edit delta tracking ──

  @spec inspection_snapshot_reply(
          state(),
          non_neg_integer(),
          pos_integer(),
          :live | Document.position()
        ) :: {:reply, InspectionSnapshot.t(), state()}
  defp inspection_snapshot_reply(state, viewport_start, viewport_count, cursor_source) do
    cursor = inspection_cursor(state.document, cursor_source)
    {cursor_line, _cursor_column} = cursor

    snapshot = %InspectionSnapshot{
      version: BufState.version(state),
      line_count: Document.line_count(state.document),
      cursor: cursor,
      cursor_line_text: Document.line_at(state.document, cursor_line),
      display_name: display_name_from_state(state),
      file_path: state.file_path,
      viewport_start: viewport_start,
      viewport_lines: Document.lines(state.document, viewport_start, viewport_count)
    }

    {:reply, snapshot, state}
  end

  @spec inspection_cursor(Document.t(), :live | Document.position()) :: Document.position()
  defp inspection_cursor(document, :live), do: Document.cursor(document)

  defp inspection_cursor(document, {requested_line, requested_column}) do
    line = min(requested_line, Document.line_count(document) - 1)
    line_text = Document.line_at(document, line)
    {line, Cursor.caret_column(line_text, requested_column)}
  end

  @spec record_review_edit(state(), state(), [EditDelta.t()], EditSource.t()) :: state()
  defp record_review_edit(
         state,
         %{review_damage: nil, review_position_index: nil},
         _deltas,
         _source
       ),
       do: state

  defp record_review_edit(state, previous, deltas, :user) do
    if UndoHistory.local_user_review_edit?(previous.undo_history, state.undo_history) do
      before = renderer_review_lease(previous)
      after_edit = renderer_review_lease(state)
      damage = ReviewDamage.edit(previous.review_damage, before, after_edit, deltas)

      state
      |> Map.put(:review_damage, damage)
      |> revise_review_position(previous.review_position_index, before, after_edit, [], deltas)
    else
      %{state | review_damage: nil, review_position_index: nil}
    end
  end

  defp record_review_edit(state, _previous, _deltas, _source),
    do: %{state | review_damage: nil, review_position_index: nil}

  @spec publish_change_log(state(), ChangeLog.t()) :: state()
  defp publish_change_log(state, change_log) do
    :ok = RenderRevision.publish(state.render_revision, ChangeLog.sequence(change_log))
    %{state | change_log: change_log}
  end

  @spec record_edit(state(), EditDelta.t(), EditSource.t()) :: state()
  defp record_edit(state, delta, source) do
    state = publish_change_log(state, ChangeLog.record_change(state.change_log, delta))
    track_edit(state, delta, source, ChangeLog.sequence(state.change_log))
  end

  # Applies one recorded delta to the buffer's derived state and queues its
  # change event under the delta's own change-log sequence.
  @spec track_edit(state(), EditDelta.t(), EditSource.t(), ChangeLog.sequence()) :: state()
  defp track_edit(state, delta, source, sequence) do
    state = %{
      state
      | conflict_index: ConflictIndex.apply_edit(state.conflict_index, state.document, delta)
    }

    state = adjust_local_marks(state, List.wrap(LocalMarks.geometry(delta)))

    state = adjust_decorations(state, delta)
    defer_buffer_changed(state, delta, source, sequence)
    state
  end

  @spec adjust_local_marks(state(), [LocalMarks.change()]) :: state()
  defp adjust_local_marks(state, []), do: state

  defp adjust_local_marks(state, changes) do
    %{
      state
      | local_marks: LocalMarks.apply_changes(state.local_marks, changes),
        line_traversals: adjust_line_traversals(state.line_traversals, changes),
        undo_history: UndoHistory.record_local_mark_changes(state.undo_history, changes)
    }
  end

  @spec adjust_line_traversals(%{reference() => LineTraversal.t()}, [LocalMarks.change()]) ::
          %{reference() => LineTraversal.t()}
  defp adjust_line_traversals(traversals, []), do: traversals

  defp adjust_line_traversals(traversals, changes) do
    Map.new(traversals, fn {ref, tree} -> {ref, LineTraversal.adjust(tree, changes)} end)
  end

  # Moves decoration anchors with one edit.
  @spec adjust_decorations(state(), EditDelta.t()) :: state()
  defp adjust_decorations(state, delta) do
    if Decorations.empty?(state.decorations) do
      state
    else
      adjusted =
        Decorations.adjust_for_edit(
          state.decorations,
          delta.start_position,
          delta.old_end_position,
          delta.new_end_position
        )

      %{state | decorations: adjusted}
    end
  end

  # Clear pending edits to force HighlightSync into full content sync.
  # Used for operations that publish no description of their change (a swap takeover, a committed snapshot, a
  # review decision), and for any other change too large to describe.
  @spec clear_edits(state(), EditSource.t(), CursorShift.t() | nil) :: state()
  defp clear_edits(state, source, shift \\ nil) do
    state =
      %{
        state
        | review_damage: nil,
          review_position_index: nil,
          conflict_index: ConflictIndex.new(state.document)
      }
      |> publish_change_log(ChangeLog.clear(state.change_log, shift))
      |> adjust_local_marks([LocalMarks.shift_geometry(shift) || :unknown])

    defer_buffer_changed(state, nil, source, ChangeLog.sequence(state.change_log), shift)
    state
  end

  @spec end_position(Document.t()) :: Document.position()
  defp end_position(doc) do
    last_line = Document.line_count(doc) - 1
    {last_line, Document.content_byte_size(doc) - Lines.start_of(doc, last_line)}
  end

  @spec rebuild_conflict_index(state()) :: state()
  defp rebuild_conflict_index(state) do
    %{state | conflict_index: ConflictIndex.new(state.document)}
  end

  # Returns the minimum number of leading lines whose cumulative byte
  # offset reaches `min_bytes`. Used by bounded_append to satisfy a byte
  # capacity limit after the line-count trim.
  @spec lines_for_byte_target(Document.t(), non_neg_integer()) :: non_neg_integer()
  defp lines_for_byte_target(_doc, min_bytes) when min_bytes <= 0, do: 0

  defp lines_for_byte_target(doc, min_bytes) do
    total = Document.line_count(doc)
    do_lines_for_byte_target(doc, min_bytes, 1, total)
  end

  defp do_lines_for_byte_target(_doc, _target, line, total) when line >= total, do: total

  defp do_lines_for_byte_target(doc, target, line, total) do
    if Lines.start_of(doc, line) >= target do
      line
    else
      do_lines_for_byte_target(doc, target, line + 1, total)
    end
  end

  @spec sync_snapshot_changes(state(), :full | ChangeLog.sequence()) :: SyncSnapshot.changes()
  defp sync_snapshot_changes(state, :full), do: {:full, Document.content(state.document)}

  defp sync_snapshot_changes(state, cursor) do
    case ChangeLog.changes_since(state.change_log, cursor) do
      {:ok, _sequence, []} -> :unchanged
      {:ok, _sequence, edits} -> {:edits, edits}
      {:reset_required, _sequence} -> {:full, Document.content(state.document)}
    end
  end

  # ── move_if_possible helpers ──

  @spec renderer_changed_snapshot(
          BufState.t(),
          {:ok, [Minga.Buffer.EditDelta.t()]} | :reset_required,
          [{non_neg_integer(), non_neg_integer()}]
        ) :: RenderSnapshot.t() | nil
  defp renderer_changed_snapshot(_state, :reset_required, _prior_ranges), do: nil

  defp renderer_changed_snapshot(state, {:ok, changes}, prior_ranges) do
    document = state.document

    changes
    |> EditDelta.affected_line_ranges(prior_ranges)
    |> EditDelta.clamp_line_ranges(Document.line_count(document))
    |> case do
      [] ->
        nil

      [{first_line, last_line} | rest] ->
        extra_ranges =
          Enum.map(rest, fn {first, last} ->
            {first, Position.point_for(document, {first, 0}),
             snapshot_lines(document, first, last - first + 1)}
          end)

        {cursor_line, _col} = Document.cursor(document)

        %{
          bounded_render_snapshot(state, first_line, last_line - first_line + 1)
          | extra_ranges: extra_ranges,
            cursor_text: document |> snapshot_lines(cursor_line, 1) |> List.first()
        }
    end
  end

  @spec snapshot_lines(Document.t(), non_neg_integer(), non_neg_integer()) :: [String.t()]
  @spec bounded_render_snapshot(BufState.t(), non_neg_integer(), non_neg_integer()) ::
          RenderSnapshot.t()
  defp bounded_render_snapshot(state, first_line, count) do
    document = state.document

    %RenderSnapshot{
      cursor: Document.cursor(document),
      line_count: Document.line_count(document),
      lines: snapshot_lines(document, first_line, count),
      first_line: first_line,
      file_path: state.file_path,
      filetype: state.filetype,
      buffer_type: state.buffer_type,
      dirty: BufState.dirty?(state),
      name: state.name,
      read_only: state.read_only,
      first_line_byte_offset: Position.point_for(document, {first_line, 0}),
      version: BufState.version(state),
      review_revision: UndoHistory.review_revision(state.undo_history),
      options: resolved_buffer_local_options(state),
      decorations: state.decorations,
      change_sequence: ChangeLog.sequence(state.change_log),
      revision_handle: state.render_revision,
      ends_with_newline: Document.ends_with_newline?(document)
    }
  end

  defp snapshot_lines(_document, _first_line, 0), do: []
  defp snapshot_lines(document, first_line, count), do: Lines.slice(document, first_line, count)

  @spec prepare_review_offer(state(), review_selection(), :target_only | :with_extent) ::
          {:ok, review_target(), UndoHistory.review_scope(), pos_integer()}
          | {:ok, review_target(), UndoHistory.review_scope(), pos_integer(),
             ReviewRibbon.extent()}
          | :empty
          | {:error, review_selection_error()}
  defp prepare_review_offer(state, {:visual, kind, anchor, cursor, version}, detail) do
    if version == BufState.version(state) do
      case visual_review_bounds(state.document, kind, anchor, cursor) do
        {first, stop, include_eof?} = bounds ->
          result = UndoHistory.prepare_review_range(state.undo_history, first, stop, include_eof?)
          review_offer(state, result, detail, bounds)

        {:error, :invalid_range} = error ->
          error
      end
    else
      {:error, :stale_selection}
    end
  end

  defp prepare_review_offer(state, selection, detail) do
    review_offer(state, prepare_review_selection(state, selection), detail, nil)
  end

  @spec review_offer(
          state(),
          {:ok, UndoHistory.review_target()} | :empty | {:error, review_selection_error()},
          :target_only | :with_extent,
          {non_neg_integer(), non_neg_integer(), boolean()} | nil
        ) ::
          {:ok, review_target(), UndoHistory.review_scope(), pos_integer()}
          | {:ok, review_target(), UndoHistory.review_scope(), pos_integer(),
             ReviewRibbon.extent()}
          | :empty
          | {:error, review_selection_error()}
  defp review_offer(state, {:ok, target}, :with_extent, bounds) do
    {scope, unit_count} = UndoHistory.review_summary(target)

    count =
      if bounds,
        do: length(ReviewRibbon.regions(state.undo_history, state.document, [bounds])),
        else: unit_count

    {:ok, sources} = UndoHistory.keep_sources(state.undo_history, target)
    extent = ReviewRibbon.extent(state.document, sources)
    {:ok, {self(), target}, scope, count, extent}
  end

  defp review_offer(_state, {:ok, target}, :target_only, _bounds) do
    {scope, count} = UndoHistory.review_summary(target)
    {:ok, {self(), target}, scope, count}
  end

  defp review_offer(_state, result, _detail, _bounds), do: result

  @spec prepare_review_selection(state(), review_selection()) ::
          {:ok, UndoHistory.review_target()} | :empty | {:error, review_selection_error()}
  defp prepare_review_selection(state, {:lines, lines, expected}) do
    if expected == :current or expected == BufState.version(state),
      do: prepare_review_lines(state, lines),
      else: {:error, :stale_selection}
  end

  defp prepare_review_selection(state, {:cursor, count}) do
    document = state.document
    ReviewRibbon.prepare(state.undo_history, document, Document.cursor_offset(document), count)
  end

  defp prepare_review_selection(state, {:presented_ribbon, lease, head}) do
    with ^lease <- renderer_review_lease(state),
         {:ok, _target} = prepared <-
           ReviewRibbon.prepare_presented(state.undo_history, state.document, head) do
      prepared
    else
      _stale -> {:error, :stale_selection}
    end
  end

  defp prepare_review_selection(state, selection),
    do: UndoHistory.prepare_review(state.undo_history, selection)

  @spec visual_review_bounds(
          Document.t(),
          :line | :char,
          Document.position(),
          Document.position()
        ) ::
          {non_neg_integer(), non_neg_integer(), boolean()} | {:error, :invalid_range}
  defp visual_review_bounds(document, :line, {anchor_row, _}, {cursor_row, _}) do
    first = min(anchor_row, cursor_row)
    last = max(anchor_row, cursor_row)

    if first >= 0 and last < Document.line_count(document),
      do: ReviewRibbon.byte_bounds(document, first, last),
      else: {:error, :invalid_range}
  end

  defp visual_review_bounds(document, :char, anchor, cursor) do
    %{span: %{start: first, stop: stop}} = Selection.characterwise(document, anchor, cursor)
    eof = Document.content_byte_size(document)
    {first, stop, Position.point_for(document, max(anchor, cursor)) == eof}
  end

  @spec prepare_review_lines(state(), review_lines()) ::
          {:ok, UndoHistory.review_target()} | :empty | {:error, :invalid_range}
  defp prepare_review_lines(state, lines) do
    document = state.document
    line_count = Document.line_count(document)

    {first, last} =
      case lines do
        :whole ->
          {0, line_count - 1}

        :last ->
          {line_count - 1, line_count - 1}

        :current ->
          {line, _col} = Document.cursor(document)
          {line, line}

        {first, last} ->
          {first, last}
      end

    if first >= 0 and first <= last and last < line_count do
      {from, to, include_eof?} = review_byte_bounds(document, first, last, line_count)
      UndoHistory.prepare_review_range(state.undo_history, from, to, include_eof?)
    else
      {:error, :invalid_range}
    end
  end

  @spec render_review_region_ranges(state(), [RendererConsume.line_range()]) ::
          [RendererConsume.review_region()]
  defp render_review_region_ranges(state, ranges) do
    document = state.document
    line_count = Document.line_count(document)

    bounds =
      for {first, last} <- ranges, first >= 0 and first <= last and first < line_count do
        review_byte_bounds(document, first, min(last, line_count - 1), line_count)
      end

    history = state.undo_history
    provenance = UndoHistory.provenance(history)

    pending =
      for {[unit | _], start, stop} <- ReviewRibbon.regions(history, document, bounds) do
        anchor = Position.from_point(document, start)

        if start == stop do
          {:gap, unit, anchor}
        else
          {last_line, _line_start} = Lines.containing(document, stop - 1)
          {:text, unit, anchor, last_line}
        end
      end

    strands =
      for {from, to, include_eof?} <- bounds,
          {role, start, stop} <- Provenance.strand_spans(provenance, from, to, include_eof?),
          uniq: true do
        {line, _column} = anchor = Position.from_point(document, start)

        last_line =
          if start == stop, do: line, else: elem(Lines.containing(document, stop - 1), 0)

        {role, anchor, last_line}
      end

    pending ++ GitAuthorship.project(strands, current_git_authorship(state))
  end

  @spec move_to_pending_review_unit(BufState.t(), UndoHistory.review_location()) ::
          {:reply, {:ok, Document.position()} | :unavailable, BufState.t()}
  defp move_to_pending_review_unit(state, unit) do
    case review_unit_position(state, unit) do
      {:ok, position} ->
        {:reply, {:ok, position}, %{state | document: Cursor.place(state.document, position)}}

      :unavailable ->
        {:reply, :unavailable, state}
    end
  end

  @spec review_move_before_deadline(integer() | :infinity) ::
          :ok | {:error, :review_source_timeout}
  defp review_move_before_deadline(deadline) do
    # A call timeout does not remove a queued request from the buffer mailbox.
    if deadline == :infinity or System.monotonic_time(:millisecond) < deadline,
      do: :ok,
      else: {:error, :review_source_timeout}
  end

  @spec validate_local_review_backing(state(), String.t()) ::
          :ok | {:error, :review_source_unavailable}
  defp validate_local_review_backing(
         %BufState{storage: :local, buffer_type: :file, file_path: path},
         path
       ) do
    with {identity, _} <- registered_local_file_visit(),
         {:ok, ^identity} <- Minga.Project.Root.canonical_path(path),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(identity),
         {:ok, ^identity} <- Minga.Project.Root.canonical_path(path) do
      :ok
    else
      _unavailable -> {:error, :review_source_unavailable}
    end
  end

  defp validate_local_review_backing(_state, _path), do: {:error, :review_source_unavailable}

  @spec review_unit_position(state(), UndoHistory.review_location()) ::
          {:ok, Document.position()} | :unavailable
  defp review_unit_position(state, unit) do
    case UndoHistory.locate_review_unit(state.undo_history, unit) do
      {:ok, offset} -> {:ok, Position.from_point(state.document, offset)}
      :unavailable -> :unavailable
    end
  end

  @spec review_excerpt(Document.t(), [{non_neg_integer(), non_neg_integer()}]) :: review_excerpt()
  defp review_excerpt(_document, []), do: :unlocated
  defp review_excerpt(_document, [{point, point} | _]), do: :deletion

  defp review_excerpt(document, [{first, last} | _]) do
    # A small slice of the offered bytes, not of the surrounding line or a
    # reconstructed file. The pane chooses a single visible excerpt from it.
    sample = Document.slice_byte_range(document, first, min(last - first, 128))
    {:snippet, String.replace_invalid(sample)}
  end

  @spec move_to_review_change_at_cursor(state(), :next | :previous, pos_integer()) ::
          {:reply, {:ok, Document.position()} | :at_boundary, state()}
  defp move_to_review_change_at_cursor(state, direction, count) do
    document = state.document
    current = Document.cursor_offset(document)

    case ReviewRibbon.move(state.undo_history, document, current, direction, count) do
      nil ->
        {:reply, :at_boundary, state}

      point ->
        document = Cursor.place(document, Position.from_point(document, point))
        {:reply, {:ok, Document.cursor(document)}, %{state | document: document}}
    end
  end

  @spec review_object_at_cursor(state(), :inner | :around) ::
          {review_object_kind(), Document.position(), Document.position()} | nil
  defp review_object_at_cursor(state, modifier) do
    doc = state.document
    point = Document.cursor_offset(doc)

    case ReviewRibbon.at(state.undo_history, doc, point) do
      {_units, first, stop} -> TextObject.review_change(doc, {first, stop}, modifier)
      nil -> nil
    end
  end

  @spec apply_review_object(
          state(),
          review_object_action(),
          {review_object_kind(), Document.position(), Document.position()}
        ) :: {:reply, review_object_result(), state()}
  defp apply_review_object(state, :select, {kind, start, last}) do
    {:reply, {:selected, kind, start}, %{state | document: Cursor.place(state.document, last)}}
  end

  defp apply_review_object(state, :range, {_kind, start, last}),
    do: {:reply, {:range, start, last}, state}

  defp apply_review_object(state, :change, {:linewise, {first, _} = start, {last, _} = stop}) do
    {text, result} = Operation.change_lines(state.document, first, last)
    state = record_operation(state, result, EditSource.user())
    {:reply, {:operated, :linewise, text, {start, stop}}, state}
  end

  defp apply_review_object(state, action, {kind, start, last}) do
    doc = state.document

    text =
      case kind do
        :charwise -> Document.content_between_inclusive(doc, start, last)
        :linewise -> Selection.linewise_register_text(doc, elem(start, 0), elem(last, 0))
      end

    state = operate_review_object(state, action, kind, start, last)
    {:reply, {:operated, kind, text, {start, last}}, state}
  end

  @spec operate_review_object(
          state(),
          :yank | :delete | :change,
          review_object_kind(),
          Document.position(),
          Document.position()
        ) :: state()
  defp operate_review_object(state, :yank, _kind, _start, _last), do: state

  defp operate_review_object(state, _edit, :charwise, start, last) do
    record_operation(
      state,
      Operation.delete_range(state.document, start, last),
      EditSource.user()
    )
  end

  defp operate_review_object(state, :delete, :linewise, {first, _}, {last, _}) do
    record_operation(
      state,
      Operation.delete_lines(state.document, first, last),
      EditSource.user()
    )
  end

  @spec review_byte_bounds(Document.t(), non_neg_integer(), non_neg_integer(), pos_integer()) ::
          {non_neg_integer(), non_neg_integer(), boolean()}
  defp review_byte_bounds(document, first, last, _line_count),
    do: ReviewRibbon.byte_bounds(document, first, last)

  @spec right_boundary(Document.t(), non_neg_integer()) :: non_neg_integer()
  defp right_boundary(doc, line) do
    case Lines.slice(doc, line, 1) do
      [text] when byte_size(text) > 0 -> Position.last_character_on_line(text)
      _ -> 0
    end
  end

  @spec do_move_right(non_neg_integer(), non_neg_integer(), Document.t(), BufState.t()) ::
          {:reply, {:ok, Document.position()} | :at_boundary, BufState.t()}
  defp do_move_right(col, max_col, doc, state) when col < max_col do
    new_doc = Cursor.move(doc, :right)
    {:reply, {:ok, Document.cursor(new_doc)}, %{state | document: new_doc}}
  end

  defp do_move_right(_col, _max_col, _doc, state) do
    {:reply, :at_boundary, state}
  end

  # The line at `index` of a text split at its line breaks, or nil past the last line.
  @spec line_at(tuple(), non_neg_integer()) :: String.t() | nil
  defp line_at(lines, index) when index < tuple_size(lines), do: elem(lines, index)
  defp line_at(_lines, _index), do: nil
end
