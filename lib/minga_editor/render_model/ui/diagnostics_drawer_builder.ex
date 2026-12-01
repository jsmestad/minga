defmodule MingaEditor.RenderModel.UI.DiagnosticsDrawerBuilder do
  @moduledoc "Projects the offered diagnostics and its next steps into shared frontend chrome."

  alias Minga.RenderModel.UI.{DiagnosticsDrawer, EmptyList}
  alias Minga.RenderModel.UI.EmptyList.Action
  alias MingaEditor.Shell.Traditional.DiagnosticsDrawer, as: Offer

  @doc "Builds the drawer that is on screen, or the hidden state when one is not offered."
  @spec build(Offer.t() | nil, boolean()) :: DiagnosticsDrawer.t()
  def build(nil, _focused?), do: %DiagnosticsDrawer{}

  def build(drawer, focused?) do
    {offer, rows} = Offer.publication(drawer)

    %DiagnosticsDrawer{
      offer: offer,
      rows: rows,
      focused?: focused?,
      selected: Offer.selected(drawer),
      empty: empty(Offer.recovery(drawer))
    }
  end

  @spec empty(Offer.recovery() | nil) :: EmptyList.t() | nil
  defp empty(nil), do: nil

  defp empty({why, choices, selected}) do
    actions =
      Enum.map(choices, fn {command, label} ->
        key = if command == :lsp_restart, do: "r", else: ""
        %Action{id: Atom.to_string(command), label: label, key: key}
      end)

    %EmptyList{title: "No problems in this file.", why: why, actions: actions, selected: selected}
  end
end
