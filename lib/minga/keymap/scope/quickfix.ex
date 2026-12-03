defmodule Minga.Keymap.Scope.Quickfix do
  @moduledoc """
  Keyboard navigation in the focused quickfix drawer (`*quickfix*`).

  `j` / `k` and the arrows move the highlight, `↩` jumps to the highlighted item and leaves the drawer open, `]q` / `[q` step the list the way they do in a file, and `q` or `esc` closes the drawer. The list stays for `]q` / `[q` after the drawer closes.
  """

  use Minga.Keymap.Scope.Builder, name: :quickfix, display_name: "Quickfix", modal: true

  alias Minga.Keymap.Bindings
  import Minga.Keymap.Sigil

  @impl true
  @spec keymap(Minga.Keymap.Scope.vim_state(), Minga.Keymap.Scope.context()) :: Bindings.node_t()
  def keymap(state, _context) when state in [:normal, :cua] do
    Bindings.new()
    |> Bindings.bind(~k(j), :quickfix_drawer_down, "Next row")
    |> Bindings.bind(~k(k), :quickfix_drawer_up, "Previous row")
    |> Bindings.bind([{57_353, 0}], :quickfix_drawer_down, "Next row")
    |> Bindings.bind([{0xF701, 0}], :quickfix_drawer_down, "Next row")
    |> Bindings.bind([{57_352, 0}], :quickfix_drawer_up, "Previous row")
    |> Bindings.bind([{0xF700, 0}], :quickfix_drawer_up, "Previous row")
    |> Bindings.bind(~k(RET), :quickfix_drawer_jump, "Jump to the item")
    |> Bindings.bind(~k(] q), :quickfix_next, "Next quickfix location")
    |> Bindings.bind(~k([ q), :quickfix_previous, "Previous quickfix location")
    |> Bindings.bind(~k(q), :quickfix_drawer_close, "Close")
    |> Bindings.bind(~k(ESC), :quickfix_drawer_close, "Close")
  end

  def keymap(_state, _context), do: Bindings.new()

  @impl true
  @spec shared_keymap() :: Bindings.node_t()
  def shared_keymap, do: Bindings.new()

  @impl true
  @spec help_groups(atom()) :: [Minga.Keymap.Scope.help_group()]
  def help_groups(_focus) do
    [
      {"Quickfix",
       [
         {"j / k", "Move"},
         {"↩", "Jump to the item"},
         {"]q / [q", "Next / previous item"},
         {"q / esc", "Close"}
       ]}
    ]
  end
end
