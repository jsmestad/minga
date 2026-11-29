defmodule Minga.Keymap.Scope.ResultList do
  @moduledoc "Keys that replace normal editing commands in an exported picker buffer."

  use Minga.Keymap.Scope.Builder, name: :result_list, display_name: "Result List"

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Scope

  import Minga.Keymap.Sigil

  @impl true
  @spec keymap(Scope.vim_state(), Scope.context()) :: Bindings.node_t()
  def keymap(mode, _context) when mode in [:normal, :cua] do
    Bindings.new()
    |> Bindings.bind(~k(RET), :result_list_visit, "Open result")
    |> Bindings.bind(~k(q), :result_list_close, "Close result list")
    |> Bindings.bind(~k(ESC), :result_list_close, "Close result list")
  end

  def keymap(_mode, _context), do: Bindings.new()

  @impl true
  @spec shared_keymap() :: Bindings.node_t()
  def shared_keymap, do: Bindings.new()

  @impl true
  @spec help_groups(atom()) :: [Scope.help_group()]
  def help_groups(_focus),
    do: [{"Result List", [{"↩", "Open result"}, {"q / esc", "Close result list"}]}]
end
