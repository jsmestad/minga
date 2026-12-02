defmodule Minga.Buffer.FileMutation.Receipt do
  @moduledoc """
  The source and result observed by the owner of a committed conditional mutation.

  `waited?` is true when the owner held the mutation until you saved the file it edits (ADR-0012, decision 4), so the writer can say that it waited.
  """

  @enforce_keys [:before, :after]
  defstruct [:before, :after, waited?: false]

  @type content :: binary() | :absent
  @type t :: %__MODULE__{before: content(), after: content(), waited?: boolean()}

  @doc "Builds a receipt from the validated source and the installed mutation."
  @spec committed({:ok, binary()} | {:error, :enoent}, binary() | :deleted) :: t()
  def committed({:error, :enoent}, content) when is_binary(content),
    do: %__MODULE__{before: :absent, after: content}

  def committed({:ok, content}, :deleted), do: %__MODULE__{before: content, after: :absent}

  def committed({:ok, before}, after_content) when is_binary(after_content),
    do: %__MODULE__{before: before, after: after_content}

  @doc "Marks a receipt for a mutation committed after it waited for your save."
  @spec after_wait(t()) :: t()
  def after_wait(%__MODULE__{} = receipt), do: %{receipt | waited?: true}
end
