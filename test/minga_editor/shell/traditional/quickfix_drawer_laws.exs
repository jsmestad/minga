defmodule MingaEditor.Shell.Traditional.QuickfixDrawerLaws do
  # Lynx runs Lake in an external process for each law group.
  use ExUnit.Case, async: false
  use Lynx.Case

  @moduletag timeout: 120_000

  alias MingaEditor.Quickfix
  alias MingaEditor.Shell.Traditional.QuickfixDrawer, as: Drawer

  defp cycle(a, b, c) do
    list = %Quickfix{id: 7, source: :captured, entries: {a, b, c}}
    {_, first} = Quickfix.move(list, :next)
    drawer = Drawer.new() |> Drawer.move(first, :next) |> Drawer.move(first, :next)
    manual = Drawer.selected(drawer, first)
    {_, second} = Quickfix.move(first, :next)
    before_clear = Drawer.selected(drawer, second)
    drawer = Drawer.clear_choice(drawer)
    {_, again} = Quickfix.move(second, :previous)

    {manual, before_clear, again.current, Drawer.selected(drawer, again)}
  end

  laws "true quickfix movement drops a stale manual highlight" do
    law(revisited(a, b, c), expects: cycle(a, b, c) === {2, 1, 0, 0}, proof: ~LEAN"rfl")
  end
end
