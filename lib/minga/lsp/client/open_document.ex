defmodule Minga.LSP.Client.OpenDocument do
  @moduledoc """
  Keeps the client's account of a language server's copy of one document, so each buffer change reaches that copy exactly once.

  A document bound to a buffer records three facts about the server's copy:

  * `version`: the LSP wire version of the last notification sent for the document. `textDocument/didOpen` sends 1 and every `textDocument/didChange` sends one more, so the server never sees a version go down.
  * `buffer_sequence`: the buffer change sequence (`Minga.Buffer.ChangeLog`) the server's text corresponds to. It only grows.
  * `buffer_revision`: the buffer version reported with that text. It names the text for request validation. It is not an ordering key: an undo can return the buffer to an earlier version.

  Every rule here compares change sequences. A text read at sequence S contains every change up to S and none after it, and each published change advances the sequence by one. So a change at or below `buffer_sequence` is already in the server's text and must not be sent again, and a change above it is not, and must be sent. The transitions are pure; `Minga.LSP.Client` performs the sends they ask for.

  A document opened without a buffer (`Minga.LSP.Client.did_open/4`) is unbound. It has no change sequence, so every change sent to it is applied.
  """

  alias Minga.Buffer.ChangeLog
  alias Minga.Buffer.TextSnapshot

  @enforce_keys [:uri, :version, :buffer, :buffer_revision, :buffer_sequence]
  defstruct [:uri, :version, :buffer, :buffer_revision, :buffer_sequence]

  @typedoc "One incremental content change: start line, start column, end line, end column, new text."
  @type change ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer(), String.t()}

  @typedoc "An incremental content change paired with the buffer change sequence it advances to."
  @type sequenced_change :: {ChangeLog.sequence(), change()}

  @type t :: %__MODULE__{
          uri: String.t(),
          version: pos_integer(),
          buffer: pid() | nil,
          buffer_revision: non_neg_integer() | nil,
          buffer_sequence: ChangeLog.sequence() | nil
        }

  @typedoc """
  How a request for the buffer state in a snapshot relates to the server's copy.

  `:held` means the server holds exactly that text. `:behind` means the server holds older text, which the snapshot's text replaces. `:stale_document` means the server already holds newer text than the request was made for. `:document_replaced` means the document belongs to another buffer or to none.
  """
  @type admission ::
          {:held, t()} | :behind | {:error, :stale_document | :document_replaced}

  @doc "Records a document opened without a buffer, at wire version 1."
  @spec open(String.t()) :: t()
  def open(uri) when is_binary(uri) do
    %__MODULE__{uri: uri, version: 1, buffer: nil, buffer_revision: nil, buffer_sequence: nil}
  end

  @doc "Records a document opened with a buffer's text, at wire version 1."
  @spec open(String.t(), pid(), TextSnapshot.t()) :: t()
  def open(uri, buffer, %TextSnapshot{} = snapshot) when is_binary(uri) and is_pid(buffer) do
    %__MODULE__{
      uri: uri,
      version: 1,
      buffer: buffer,
      buffer_revision: snapshot.version,
      buffer_sequence: snapshot.sequence
    }
  end

  @doc """
  Decides whether a whole-text change is sent.

  A bound document takes the text of its own buffer only when the text is newer than the one the server holds. An unbound document takes every change. Returns the record after the send, at the next wire version.
  """
  @spec full_change(t(), pid() | nil, TextSnapshot.t() | nil) :: {:send, t()} | :ignore
  def full_change(%__MODULE__{buffer: nil} = doc, _buffer, _snapshot) do
    {:send, %{doc | version: doc.version + 1}}
  end

  def full_change(
        %__MODULE__{buffer: buffer, buffer_sequence: held} = doc,
        buffer,
        %TextSnapshot{sequence: sequence} = snapshot
      )
      when sequence > held do
    {:send,
     %{
       doc
       | version: doc.version + 1,
         buffer_revision: snapshot.version,
         buffer_sequence: sequence
     }}
  end

  def full_change(%__MODULE__{}, _buffer, _snapshot), do: :ignore

  @doc """
  Decides which incremental changes are sent.

  Changes at or below the held sequence are already in the server's text and are skipped. The rest are sent when the first follows the held sequence directly; the record then holds the last one's sequence and `revision`. Returns `:gap` when a change is missing between the held text and the first unseen change: the remaining changes cannot be applied to the server's text, and the server needs the buffer's whole text instead.

  An unbound document takes every change. A document of another buffer takes none.
  """
  @spec incremental_change(
          t(),
          pid() | nil,
          [sequenced_change()] | [change()],
          non_neg_integer() | nil
        ) ::
          {:send, t(), [change()]} | :ignore | :gap
  def incremental_change(%__MODULE__{buffer: nil} = doc, _buffer, changes, _revision) do
    {:send, %{doc | version: doc.version + 1}, Enum.map(changes, &unsequenced/1)}
  end

  def incremental_change(%__MODULE__{buffer: buffer} = doc, buffer, changes, revision)
      when is_integer(revision) do
    held = doc.buffer_sequence

    case Enum.drop_while(changes, fn {sequence, _change} -> sequence <= held end) do
      [] ->
        :ignore

      [{first, _change} | _rest] = unseen when first == held + 1 ->
        {changes, last} =
          Enum.map_reduce(unseen, held, fn {sequence, change}, _ -> {change, sequence} end)

        {:send,
         %{doc | version: doc.version + 1, buffer_revision: revision, buffer_sequence: last},
         changes}

      [_first | _rest] ->
        :gap
    end
  end

  def incremental_change(%__MODULE__{}, _buffer, _changes, _revision), do: :ignore

  @doc """
  Admits a request for the buffer state in `snapshot`.

  When the server holds that text, the record takes the snapshot's version as the buffer revision the text is known by. A version can name the same text again after an undo and a redo, so the revision follows the latest read.
  """
  @spec admit(t(), pid(), TextSnapshot.t()) :: admission()
  def admit(
        %__MODULE__{buffer: buffer, buffer_sequence: sequence} = doc,
        buffer,
        %TextSnapshot{sequence: sequence} = snapshot
      ) do
    {:held, %{doc | buffer_revision: snapshot.version}}
  end

  def admit(%__MODULE__{buffer: buffer, buffer_sequence: held}, buffer, %TextSnapshot{
        sequence: sequence
      })
      when held < sequence,
      do: :behind

  def admit(%__MODULE__{buffer: buffer}, buffer, %TextSnapshot{}),
    do: {:error, :stale_document}

  def admit(%__MODULE__{}, _buffer, %TextSnapshot{}), do: {:error, :document_replaced}

  @doc "Returns whether the server holds the text of `buffer` at change sequence `sequence`."
  @spec holds?(t(), pid(), ChangeLog.sequence()) :: boolean()
  def holds?(%__MODULE__{buffer: buffer, buffer_sequence: sequence}, buffer, sequence), do: true
  def holds?(%__MODULE__{}, _buffer, _sequence), do: false

  @doc """
  Checks that a wire version a server reported names the server's copy of `buffer` at `buffer_revision` and change sequence `buffer_sequence`.

  The sequence is what proves the text: one operation can publish several changes that all carry the operation's final buffer version, so between them the server holds a text that the version alone would name too.
  """
  @spec validate(t(), non_neg_integer(), pid(), non_neg_integer(), ChangeLog.sequence()) ::
          :ok | {:error, :version_mismatch}
  def validate(
        %__MODULE__{
          version: version,
          buffer: buffer,
          buffer_revision: revision,
          buffer_sequence: sequence
        },
        version,
        buffer,
        revision,
        sequence
      ),
      do: :ok

  def validate(%__MODULE__{}, _version, _buffer, _revision, _sequence),
    do: {:error, :version_mismatch}

  @spec unsequenced(sequenced_change() | change()) :: change()
  defp unsequenced({_sequence, change}), do: change
  defp unsequenced(change), do: change
end
