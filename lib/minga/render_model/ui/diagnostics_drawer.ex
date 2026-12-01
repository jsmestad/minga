defmodule Minga.RenderModel.UI.DiagnosticsDrawer do
  @moduledoc """
  The diagnostics drawer for one offered publication. Rows are resident for the offer; focus and selected row can change without replacing it.
  """

  alias Minga.Diagnostics.Diagnostic
  alias Minga.RenderModel.UI.EmptyList

  @type row ::
          {pos_integer(), Diagnostic.position(), Diagnostic.severity(), String.t(),
           String.t() | nil}

  @type t :: %__MODULE__{
          offer: non_neg_integer(),
          rows: tuple(),
          selected: pos_integer() | nil,
          focused?: boolean(),
          empty: EmptyList.t() | nil
        }

  defstruct offer: 0, rows: {}, selected: nil, focused?: false, empty: nil
end
