defmodule Minga.Buffer.TextSnapshot do
  @moduledoc """
  A buffer's whole text, file path, content version and change sequence, read in one buffer mailbox turn.

  The two counters answer different questions. The version names the text for save and request validation, and it can repeat: an undo that returns the buffer to an earlier state takes back that state's version. The change sequence (`Minga.Buffer.ChangeLog`) only grows, one step per published change, so it orders two texts read at different times and tells a consumer which published changes a text already contains.
  """

  alias Minga.Buffer.ChangeLog

  @enforce_keys [:content, :version, :sequence]
  defstruct [:content, :version, :sequence, :file_path]

  @type identity :: {String.t() | nil, non_neg_integer(), ChangeLog.sequence()}

  @type t :: %__MODULE__{
          content: String.t(),
          version: non_neg_integer(),
          sequence: ChangeLog.sequence(),
          file_path: String.t() | nil
        }

  @doc "Returns the file and exact text revision without retaining the text."
  @spec identity(t()) :: identity()
  def identity(%__MODULE__{file_path: path, version: version, sequence: sequence}),
    do: {path, version, sequence}
end
