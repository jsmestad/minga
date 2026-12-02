defmodule Minga.Config.LoadFailure do
  @moduledoc "A config load failure and the source location the editor can open to recover."

  @enforce_keys [:path, :message, :detail]
  defstruct [:path, :message, :detail, :line]

  @type t :: %__MODULE__{
          path: String.t(),
          message: String.t(),
          detail: String.t(),
          line: pos_integer() | nil
        }

  @doc "Builds a failure at the configured file, with a line when the evaluator identified one."
  @spec new(String.t(), String.t(), pos_integer() | nil, String.t() | nil) :: t()
  def new(path, message, line \\ nil, detail \\ nil) do
    %__MODULE__{path: Path.expand(path), message: message, detail: detail || message, line: line}
  end

  @doc "The human-readable error, or nil when a file loaded."
  @spec message(t() | nil) :: String.t() | nil
  def message(%__MODULE__{message: message}), do: message
  def message(nil), do: nil
end
