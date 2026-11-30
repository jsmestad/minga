defmodule Minga.Keymap.Scope.Diagnostics do
  @moduledoc "Keyboard navigation in the focused Diagnostics drawer."

  use Minga.Keymap.Scope.Builder, name: :diagnostics, display_name: "Diagnostics", modal: true

  alias Minga.Keymap.Bindings
  import Minga.Keymap.Sigil

  @impl true
  @spec keymap(Minga.Keymap.Scope.vim_state(), Minga.Keymap.Scope.context()) :: Bindings.node_t()
  def keymap(state, _context) when state in [:normal, :cua] do
    Bindings.new()
    |> Bindings.bind(~k(j), :diagnostics_next, "Next row")
    |> Bindings.bind(~k(k), :diagnostics_previous, "Previous row")
    |> Bindings.bind([{57_353, 0}], :diagnostics_next, "Next row")
    |> Bindings.bind([{0xF701, 0}], :diagnostics_next, "Next row")
    |> Bindings.bind([{57_352, 0}], :diagnostics_previous, "Previous row")
    |> Bindings.bind([{0xF700, 0}], :diagnostics_previous, "Previous row")
    |> Bindings.bind(~k(RET), :diagnostics_visit, "Open")
    |> Bindings.bind(~k(r), :diagnostics_first_remedy, "Restart language server")
    |> Bindings.bind(~k(q), :diagnostics_close, "Close")
    |> Bindings.bind(~k(ESC), :diagnostics_close, "Close")
  end

  def keymap(_state, _context), do: Bindings.new()

  @impl true
  @spec shared_keymap() :: Bindings.node_t()
  def shared_keymap, do: Bindings.new()

  @impl true
  @spec help_groups(atom()) :: [Minga.Keymap.Scope.help_group()]
  def help_groups(_focus) do
    [{"Diagnostics", [{"j / k", "Move"}, {"↩", "Open"}, {"q / esc", "Close"}]}]
  end
end
