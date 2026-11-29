defmodule MingaEditor.SignatureHelp do
  @moduledoc """
  Immutable lifecycle value for LSP signature help.

  The value owns response parsing, replacement, dismissal, and overload selection. `MingaEditor.SignatureHelp.Presenter` owns geometry.
  """

  alias Minga.Core.PositionEncoding

  @enforce_keys [:signatures, :active_signature, :active_parameter, :anchor_row, :anchor_col]
  defstruct signatures: [],
            active_signature: 0,
            active_parameter: 0,
            anchor_row: 0,
            anchor_col: 0

  @max_visible_items 255

  @typedoc "A parsed signature."
  @type signature :: %{
          optional(:active_parameter) => non_neg_integer(),
          label: String.t(),
          documentation: String.t(),
          parameters: [parameter()]
        }

  @typedoc "A parsed parameter."
  @type parameter :: %{
          label: String.t(),
          documentation: String.t()
        }

  @typedoc "Signature-help lifecycle value."
  @type t :: %__MODULE__{
          signatures: [signature()],
          active_signature: non_neg_integer(),
          active_parameter: non_neg_integer(),
          anchor_row: non_neg_integer(),
          anchor_col: non_neg_integer()
        }

  @doc "Creates signature-help state from an LSP SignatureHelp response."
  @spec from_response(map(), non_neg_integer(), non_neg_integer()) :: t() | nil
  def from_response(response, cursor_row, cursor_col) do
    signatures = parse_signatures(Map.get(response, "signatures", []))

    case signatures do
      [] ->
        nil

      _ ->
        active_signature = provider_index(Map.get(response, "activeSignature"), signatures)
        active = Enum.at(signatures, active_signature)
        active_parameter = provider_index(Map.get(response, "activeParameter"), active.parameters)

        %__MODULE__{
          signatures: signatures,
          active_signature: active_signature,
          active_parameter: active_parameter,
          anchor_row: cursor_row,
          anchor_col: cursor_col
        }
    end
  end

  @doc "Replaces any prior signature-help value with a fresh response value."
  @spec replace(t() | nil, t()) :: t()
  def replace(nil, %__MODULE__{} = signature_help), do: signature_help

  def replace(%__MODULE__{}, %__MODULE__{} = signature_help),
    do: signature_help

  @doc "Dismisses signature help."
  @spec dismiss(t() | nil) :: nil
  def dismiss(nil), do: nil
  def dismiss(%__MODULE__{}), do: nil

  @doc "Cycles to the next signature overload."
  @spec next_signature(t()) :: t()
  def next_signature(%__MODULE__{signatures: signatures, active_signature: index} = help) do
    %{help | active_signature: rem(index + 1, Enum.count(signatures))}
  end

  @doc "Cycles to the previous signature overload."
  @spec prev_signature(t()) :: t()
  def prev_signature(%__MODULE__{signatures: signatures, active_signature: index} = help) do
    total = Enum.count(signatures)
    %{help | active_signature: rem(index - 1 + total, total)}
  end

  @doc "Returns the overload and argument indices shown in the signature popup."
  @spec selection(t()) :: {non_neg_integer(), non_neg_integer(), signature()} | nil
  def selection(%__MODULE__{signatures: []}), do: nil

  def selection(%__MODULE__{} = help) do
    index = visible_index(help.active_signature, help.signatures)
    signature = Enum.at(help.signatures, index)
    parameter = Map.get(signature, :active_parameter, help.active_parameter)
    {index, visible_index(parameter, signature.parameters), signature}
  end

  @spec visible_index(term(), [term()]) :: non_neg_integer()
  defp visible_index(index, [_ | _] = items) when is_integer(index) and index >= 0,
    do: min(index, min(length(items), @max_visible_items) - 1)

  defp visible_index(_index, _items), do: 0

  @spec provider_index(term(), [term()]) :: non_neg_integer()
  defp provider_index(index, items)
       when is_integer(index) and index >= 0 and index < length(items),
       do: index

  defp provider_index(_index, _items), do: 0

  @spec parse_signatures([map()]) :: [signature()]
  defp parse_signatures(signatures) when is_list(signatures) do
    Enum.map(signatures, &parse_signature/1)
  end

  @spec parse_signature(map()) :: signature()
  defp parse_signature(raw) do
    label =
      case Map.get(raw, "label") do
        text when is_binary(text) -> text
        _other -> ""
      end

    signature = %{
      label: label,
      documentation: extract_doc(Map.get(raw, "documentation")),
      parameters: Enum.map(Map.get(raw, "parameters", []), &parse_parameter(&1, label))
    }

    case Map.get(raw, "activeParameter") do
      index when is_integer(index) and index >= 0 ->
        Map.put(signature, :active_parameter, provider_index(index, signature.parameters))

      _other ->
        signature
    end
  end

  @spec parse_parameter(map(), String.t()) :: parameter()
  defp parse_parameter(raw, signature_label) do
    label =
      case Map.get(raw, "label") do
        label when is_binary(label) -> label
        [start, stop] -> parameter_label(signature_label, start, stop)
        _other -> ""
      end

    %{
      label: label,
      documentation: extract_doc(Map.get(raw, "documentation"))
    }
  end

  @spec parameter_label(String.t(), term(), term()) :: String.t()
  defp parameter_label(label, start, stop)
       when is_integer(start) and is_integer(stop) and start >= 0 and stop > start do
    with {:ok, first} <- PositionEncoding.exact_byte_column(label, start, :utf16),
         {:ok, last} <- PositionEncoding.exact_byte_column(label, stop, :utf16) do
      binary_part(label, first, last - first)
    else
      {:error, _reason} -> ""
    end
  end

  defp parameter_label(_label, _start, _stop), do: ""

  @spec extract_doc(term()) :: String.t()
  defp extract_doc(nil), do: ""
  defp extract_doc(text) when is_binary(text), do: String.trim(text)
  defp extract_doc(%{"value" => value}) when is_binary(value), do: String.trim(value)
  defp extract_doc(_other), do: ""
end
