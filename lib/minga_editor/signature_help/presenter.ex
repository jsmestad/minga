defmodule MingaEditor.SignatureHelp.Presenter do
  @moduledoc "Builds signature-help geometry from its immutable value."

  alias MingaEditor.FloatingWindow
  alias MingaEditor.SignatureHelp

  @doc "Returns the tooltip's conservative outer rect in screen cells."
  @spec box(SignatureHelp.t(), {pos_integer(), pos_integer()}) ::
          MingaEditor.Layout.rect() | nil
  def box(%SignatureHelp{} = signature_help, viewport) do
    case spec(signature_help, viewport) do
      nil -> nil
      window_spec -> FloatingWindow.box(window_spec)
    end
  end

  @spec spec(SignatureHelp.t(), {pos_integer(), pos_integer()}) ::
          FloatingWindow.Spec.t() | nil
  defp spec(%SignatureHelp{signatures: []}, _viewport), do: nil

  defp spec(%SignatureHelp{} = help, {rows, cols} = viewport) do
    above = min(help.anchor_row, rows)
    below = max(0, rows - help.anchor_row - 1)
    aperture = max(above, below)

    if aperture > 0 and cols > 4 do
      {_signature_index, parameter_index, signature} = SignatureHelp.selection(help)
      height = min(min(content_height(signature, parameter_index), 10), aperture)
      width = min(max(String.length(signature.label) + 6, 32), cols - 2)

      %FloatingWindow.Spec{
        width: {:cols, width},
        height: {:rows, height},
        position: {:anchor, help.anchor_row, help.anchor_col, :above},
        viewport: viewport
      }
    end
  end

  @spec content_height(SignatureHelp.signature(), non_neg_integer()) :: pos_integer()
  defp content_height(signature, active_parameter) do
    parameter = Enum.at(signature.parameters, active_parameter)
    docs? = signature.documentation != "" or (parameter != nil and parameter.documentation != "")
    1 + length(signature.parameters) + if(docs?, do: 1, else: 0)
  end
end
