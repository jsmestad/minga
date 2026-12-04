defmodule MingaEditor.UI.Picker.FolderRecoverySource do
  @moduledoc "Lets keyboard users choose a blocked tool step before choosing its working folder."
  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.Agent.FolderRecovery
  alias MingaEditor.State
  alias MingaEditor.UI.Picker.{Context, Item}

  @impl true
  @spec title() :: String.t()
  def title, do: FolderRecovery.label()

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%{picker_ui: %{context: %{items: items}}}), do: items

  @impl true
  @spec on_select(Item.t(), State.t()) :: State.t()
  def on_select(%Item{id: %FolderRecovery{} = target}, state),
    do: FolderRecovery.open(state, target)
end
