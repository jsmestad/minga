defmodule Minga.Credo.EditorStateOwnership.Ownership do
  @moduledoc """
  A validated value-owner declaration consumed by EX9012 rules.

  Keeping this shape typed prevents each rule from interpreting raw Credo
  keyword parameters independently.
  """

  @enforce_keys [:struct, :owners, :paths, :pure?, :generic_api?, :boundary, :workflow]
  defstruct [:struct, :owners, :paths, :pure?, :generic_api?, :boundary, :workflow]

  @type t :: %__MODULE__{
          struct: String.t() | nil,
          owners: [String.t(), ...],
          paths: [[atom()]],
          pure?: boolean(),
          generic_api?: boolean(),
          boundary: String.t(),
          workflow: String.t()
        }

  @doc "Names the struct, or the owner of a protected field without a struct."
  @spec subject(t()) :: String.t()
  def subject(%__MODULE__{struct: nil, owners: owners}), do: Enum.join(owners, " or ")
  def subject(%__MODULE__{struct: struct}), do: struct
end
