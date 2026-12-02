defmodule Minga.Session.ReviewIndex.ChangedEvent do
  @moduledoc "Payload for `:review_index_changed`: the list of files with unreviewed Minga changes in the project at `root` changed, and now has `count` files."

  @enforce_keys [:root, :count]
  defstruct [:root, :count]

  @type t :: %__MODULE__{root: String.t(), count: non_neg_integer()}
end
