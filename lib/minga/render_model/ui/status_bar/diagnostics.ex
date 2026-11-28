defmodule Minga.RenderModel.UI.StatusBar.Diagnostics do
  @moduledoc false

  @type counts :: {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()}

  @type t :: %__MODULE__{counts: counts()}

  defstruct counts: {0, 0, 0, 0}
end
