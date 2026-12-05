defmodule MingaAgent.Tool.FileMutationResult do
  @moduledoc "A committed file mutation and its separate, model-visible success text."

  alias Minga.Buffer.FileMutation.Receipt

  @enforce_keys [:path, :receipt, :text]
  defstruct @enforce_keys

  @type t :: %__MODULE__{path: String.t(), receipt: Receipt.t(), text: String.t()}

  @doc """
  Pairs the mutation receipt with its response. Use the owner's checked local
  destination when available; the fallback is only for legacy change attribution.
  """
  @spec new(String.t(), Receipt.t(), String.t()) :: t()
  def new(fallback_path, %Receipt{} = receipt, text) do
    %__MODULE__{path: receipt.path || fallback_path, receipt: receipt, text: text}
  end
end
