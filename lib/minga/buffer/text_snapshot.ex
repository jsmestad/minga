defmodule Minga.Buffer.TextSnapshot do
  @moduledoc """
  A buffer's whole text, with the content version and the change sequence of that text, read in one buffer mailbox turn.

  The two counters answer different questions. The version names the text for save and request validation, and it can repeat: an undo that returns the buffer to an earlier state takes back that state's version. The change sequence (`Minga.Buffer.ChangeLog`) only grows, one step per published change, so it orders two texts read at different times and tells a consumer which published changes a text already contains.
  """

  alias Minga.Buffer.ChangeLog

  @enforce_keys [:content, :version, :sequence]
  defstruct [:content, :version, :sequence]

  @type t :: %__MODULE__{
          content: String.t(),
          version: non_neg_integer(),
          sequence: ChangeLog.sequence()
        }
end
