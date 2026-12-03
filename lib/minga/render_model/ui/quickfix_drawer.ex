defmodule Minga.RenderModel.UI.QuickfixDrawer do
  @moduledoc """
  The quickfix drawer for one published quickfix list. The offer is the list's identity, so rows stay resident for the offer; focus, the highlighted row and the current entry can change without replacing them.

  Rows are `{location, text}` pairs in list order, and a row's id is its index plus one. Offer 0 hides the drawer.
  """

  @typedoc "Where the entry is, as `path:line`, and the text found there."
  @type row :: {String.t(), String.t()}

  @type t :: %__MODULE__{
          offer: non_neg_integer(),
          title: String.t(),
          rows: tuple(),
          selected: pos_integer() | nil,
          current: pos_integer() | nil,
          focused?: boolean()
        }

  defstruct offer: 0, title: "", rows: {}, selected: nil, current: nil, focused?: false
end
