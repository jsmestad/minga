defmodule Minga.Buffer.State do
  @moduledoc """
  Internal state for the Buffer GenServer.

  Holds the document, file path, dirty flag, and buffer-local runtime state.
  """

  alias Minga.Buffer.ChangeLog
  alias Minga.Buffer.ConflictIndex
  alias Minga.Buffer.Document
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.KeptReview.{Ledger, Observation}
  alias Minga.Buffer.LineTraversal
  alias Minga.Buffer.LocalMarks
  alias Minga.Buffer.SaveState
  alias Minga.Buffer.Syntax
  alias Minga.Buffer.State.Leases
  alias Minga.Buffer.State.LocalPersistence
  alias Minga.Buffer.State.MingaWaits
  alias Minga.Buffer.State.Swap, as: SwapState
  alias Minga.Buffer.UndoHistory
  alias Minga.Core.Decorations

  @default_change_log ChangeLog.new()
  @default_conflict_index ConflictIndex.new(Document.new(""))
  @default_save_state SaveState.new()

  @typedoc """
  Buffer type controlling behavior:

  * `:file`: (default) normal file buffer, supports save/dirty/undo
  * `:nofile`: no file association, implicitly read-only, no save
  * `:nowrite`: has a file path for display but cannot save
  * `:prompt`: like `:nofile` but the last line is editable (for agent input, command input)
  * `:terminal`: backed by an external process writing into the buffer
  """
  @type buffer_type :: :file | :nofile | :nowrite | :prompt | :terminal

  @typedoc "File storage backend for buffer file I/O. Remote buffers still edit locally, but open/save/stat calls route through Erlang distribution."
  @type storage :: :local | {:remote, node(), String.t()}

  @typedoc "The source of an edit for undo/redo attribution."
  @type edit_source :: EditSource.undo_source()

  @enforce_keys [:document]
  defstruct document: nil,
            file_path: nil,
            filetype: :text,
            options_server: Minga.Config.Options.default_server(),
            storage: :local,
            local_persistence: %LocalPersistence{},
            buffer_type: :file,
            save_state: @default_save_state,
            # The process builds the history for its document; an opaque history has no literal default.
            undo_history: nil,
            review_position_index: nil,
            review_damage: nil,
            git_authorship: nil,
            git_authorship_revision: 0,
            keep_observer: nil,
            keep_observation: nil,
            kept_proof: nil,
            kept_proof_cache: nil,
            kept_proof_observer: nil,
            watching_kept_repo?: false,
            name: nil,
            read_only: false,
            unlisted: false,
            persistent: false,
            conflict_index: @default_conflict_index,
            change_log: @default_change_log,
            local_marks: %{},
            line_traversals: %{},
            render_revision: nil,
            syntax: %Syntax{},
            decorations: %Decorations{},
            face_overrides: %{},
            options: %{},
            explicit_options: MapSet.new(),
            swap: %SwapState{},
            minga_waits: %MingaWaits{},
            leases: %Leases{},
            auto_save_timer: nil,
            auto_save_token: nil,
            compaction_scheduled: false,
            events_registry: Minga.Events.default_registry()

  @type options_server :: Minga.Config.Options.server()

  @type keep_observer :: (String.t(), boolean() -> Observation.capture())
  @type keep_observation ::
          {pid(), reference(), GenServer.from(), String.t(), UndoHistory.review_target()}

  @type kept_proof ::
          {pid(), reference(), String.t(), Ledger.t(), UndoHistory.saved_checkpoint() | nil,
           boolean()}

  @type kept_proof_cache :: {String.t(), Ledger.t(), Observation.cache()}
  @type kept_proof_observer ::
          (String.t(), Ledger.t(), Observation.cache() -> Observation.result())

  @type t :: %__MODULE__{
          document: Document.t(),
          file_path: String.t() | nil,
          filetype: atom(),
          options_server: options_server(),
          storage: storage(),
          local_persistence: LocalPersistence.t(),
          buffer_type: buffer_type(),
          save_state: SaveState.t(),
          undo_history: UndoHistory.t(),
          review_position_index:
            {non_neg_integer(), pos_integer(), Minga.Buffer.ReviewPosition.t()} | nil,
          review_damage: Minga.Buffer.ReviewDamage.t() | nil,
          git_authorship:
            {String.t(), ChangeLog.sequence(), Minga.Buffer.GitAuthorship.t()} | nil,
          git_authorship_revision: non_neg_integer(),
          keep_observer: keep_observer(),
          keep_observation: keep_observation() | nil,
          kept_proof: kept_proof() | nil,
          kept_proof_cache: kept_proof_cache() | nil,
          kept_proof_observer: kept_proof_observer(),
          watching_kept_repo?: boolean(),
          name: String.t() | nil,
          read_only: boolean(),
          unlisted: boolean(),
          persistent: boolean(),
          conflict_index: ConflictIndex.t(),
          change_log: ChangeLog.t(),
          local_marks: LocalMarks.t(),
          line_traversals: %{reference() => LineTraversal.t()},
          render_revision: :ets.tid() | nil,
          syntax: Syntax.t(),
          decorations: Decorations.t(),
          face_overrides: %{String.t() => keyword()},
          options: %{atom() => term()},
          explicit_options: MapSet.t(atom()),
          swap: SwapState.t(),
          minga_waits: MingaWaits.t(),
          leases: Leases.t(),
          auto_save_timer: reference() | nil,
          auto_save_token: reference() | nil,
          compaction_scheduled: boolean(),
          events_registry: Minga.Events.registry()
        }

  @doc "Marks the buffer as having unsaved changes and advances the mutation version."
  @spec mark_dirty(t()) :: t()
  def mark_dirty(%__MODULE__{} = state) do
    %{state | save_state: SaveState.mark_changed(state.save_state)}
  end

  @doc "Records a content change that should not by itself make a clean buffer dirty."
  @spec record_clean_change(t()) :: t()
  def record_clean_change(%__MODULE__{} = state) do
    %{state | save_state: SaveState.record_clean_change(state.save_state)}
  end

  @doc "Restores the mutation version and recalculates dirty state from the saved version."
  @spec restore_version(t(), non_neg_integer()) :: t()
  def restore_version(%__MODULE__{} = state, version) do
    %{state | save_state: SaveState.restore_version(state.save_state, version)}
  end

  @doc "Recalculates dirty state from the current mutation version and saved version."
  @spec sync_dirty(t()) :: t()
  def sync_dirty(%__MODULE__{} = state) do
    restore_version(state, version(state))
  end

  @doc "Retargets the buffer to a new file path without changing content or dirty state."
  @spec retarget_path(t(), String.t()) :: t()
  def retarget_path(%__MODULE__{} = state, file_path) when is_binary(file_path) do
    %{state | file_path: file_path}
  end

  @doc """
  Adopts a file path as the buffer's identity after save-as.

  Clears the display `name` so tab, picker, and statusline derive from the
  path basename instead of a stale scratch name (e.g., `Untitled-1`), and
  adopts the given filetype detected from the new path.
  """
  @spec adopt_saved_path(t(), String.t(), atom()) :: t()
  def adopt_saved_path(%__MODULE__{} = state, file_path, filetype)
      when is_binary(file_path) and is_atom(filetype) do
    %{state | file_path: file_path, name: nil, filetype: filetype}
  end

  @doc "Returns save state for content loaded from storage."
  @spec loaded_save_state(String.t() | nil, SaveState.metadata(), String.t()) :: SaveState.t()
  def loaded_save_state(path, metadata, content) do
    SaveState.loaded(path, metadata, content)
  end

  @doc "Adopts opened file content as a new saved baseline without resetting revision allocation."
  @spec open_saved_content(t(), String.t(), SaveState.metadata(), String.t()) :: t()
  def open_saved_content(%__MODULE__{} = state, path, metadata, content)
      when is_binary(path) and is_binary(content) do
    %{
      state
      | file_path: path,
        save_state: SaveState.accept_saved_content(state.save_state, metadata, content)
    }
  end

  @doc "Acknowledges disk metadata without changing dirty, version, or the saved content fingerprint."
  @spec acknowledge_disk_metadata(t(), SaveState.metadata()) :: t()
  def acknowledge_disk_metadata(%__MODULE__{} = state, metadata) do
    %{state | save_state: SaveState.acknowledge_disk_metadata(state.save_state, metadata)}
  end

  @doc "Returns true when the backing file differs from the saved baseline."
  @spec changed_since_saved?(
          t(),
          integer() | nil,
          non_neg_integer() | nil,
          SaveState.saved_content_status()
        ) :: boolean()
  def changed_since_saved?(%__MODULE__{} = state, disk_mtime, disk_size, status) do
    SaveState.changed_since_saved?(state.save_state, disk_mtime, disk_size, status)
  end

  @doc "Records the current version as the save point for dirty tracking."
  @spec mark_saved(t(), SaveState.metadata(), String.t()) :: t()
  def mark_saved(%__MODULE__{} = state, metadata, content) do
    %{state | save_state: SaveState.mark_saved(state.save_state, metadata, content)}
  end

  @doc "Records the current version as the save point of a file that was deleted."
  @spec mark_deleted(t()) :: t()
  def mark_deleted(%__MODULE__{} = state) do
    %{state | save_state: SaveState.mark_deleted(state.save_state)}
  end

  @doc "Accepts replacement content as a new saved baseline and advances the mutation version once."
  @spec accept_saved_content(t(), SaveState.metadata(), String.t()) :: t()
  def accept_saved_content(%__MODULE__{} = state, metadata, content) do
    %{state | save_state: SaveState.accept_saved_content(state.save_state, metadata, content)}
  end

  @doc "Returns whether the buffer differs from its saved version."
  @spec dirty?(t()) :: boolean()
  def dirty?(%__MODULE__{} = state), do: SaveState.dirty?(state.save_state)

  @doc "Returns the current mutation version."
  @spec version(t()) :: non_neg_integer()
  def version(%__MODULE__{} = state), do: SaveState.version(state.save_state)

  @doc "Returns the saved file mtime."
  @spec mtime(t()) :: integer() | nil
  def mtime(%__MODULE__{} = state), do: SaveState.mtime(state.save_state)

  @doc "Returns the saved file size."
  @spec file_size(t()) :: non_neg_integer() | nil
  def file_size(%__MODULE__{} = state), do: SaveState.file_size(state.save_state)

  @doc "Returns the saved content fingerprint, if one is known."
  @spec file_hash(t()) :: binary() | nil
  def file_hash(%__MODULE__{} = state), do: SaveState.file_hash(state.save_state)
end
