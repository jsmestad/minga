defmodule MingaEditor.RenderModel.UI.QuickfixDrawerBuilder do
  @moduledoc "Projects the shared quickfix list and the drawer's highlight into shared frontend chrome."

  alias Minga.RenderModel.UI.QuickfixDrawer
  alias MingaEditor.Quickfix
  alias MingaEditor.Shell.Traditional.QuickfixDrawer, as: Drawer

  @doc "Builds the drawer on screen, or the hidden drawer when it is not showing. The list's labels are passed through, never rebuilt."
  @spec build(Drawer.t() | nil, Quickfix.t(), boolean()) :: QuickfixDrawer.t()
  def build(nil, _list, _focused?), do: %QuickfixDrawer{}
  def build(_drawer, %Quickfix{id: 0}, _focused?), do: %QuickfixDrawer{}

  def build(drawer, %Quickfix{} = list, focused?) do
    %QuickfixDrawer{
      offer: list.id,
      title: title(list),
      rows: Quickfix.labels(list),
      selected: row_id(Drawer.selected(drawer, list)),
      current: row_id(list.current),
      focused?: focused?
    }
  end

  @spec title(Quickfix.t()) :: String.t()
  defp title(%Quickfix{origin: ""} = list), do: "Quickfix #{Quickfix.size(list)}"

  defp title(%Quickfix{origin: origin} = list),
    do: "Quickfix #{Quickfix.size(list)} · from #{origin}"

  @spec row_id(non_neg_integer() | nil) :: pos_integer() | nil
  defp row_id(nil), do: nil
  defp row_id(index), do: index + 1
end
