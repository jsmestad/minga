defmodule MingaEditor.UI.Picker.LspRecoverySource do
  @moduledoc "Selects the exact failed language server and project root to restart."

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.Commands.Lsp
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Picker.{Context, Item}

  @impl true
  @spec title() :: String.t()
  def title, do: "Restart language server"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{picker_ui: %{context: %{instances: instances}}}) do
    for {name, root} = key <- instances do
      %Item{id: key, label: Atom.to_string(name), description: root}
    end
  end

  def candidates(%Context{}), do: []

  @impl true
  @spec on_select(Item.t(), EditorState.t()) :: EditorState.t()
  def on_select(%Item{id: {name, root} = key}, state) when is_atom(name) and is_binary(root),
    do: Lsp.recover(state, key)
end
