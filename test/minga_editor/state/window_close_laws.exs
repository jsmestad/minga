defmodule MingaEditor.State.WindowCloseLaws do
  # Lynx runs Lake in an external process for each law group.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias MingaEditor.State.Windows

  @moduletag timeout: 120_000

  @nested {:split, :vertical, {:leaf, 1}, {:split, :horizontal, {:leaf, 2}, {:leaf, 3}, 0}, 0}
  @left_and_bottom {:split, :vertical, {:leaf, 1}, {:leaf, 3}, 0}
  @left_and_top {:split, :vertical, {:leaf, 1}, {:leaf, 2}, 0}
  @right_subtree {:split, :horizontal, {:leaf, 2}, {:leaf, 3}, 0}

  defp close_projection(active, left, top, bottom) do
    windows = Windows.new(@nested, active, 4, %{1 => left, 2 => top, 3 => bottom})
    {:ok, remaining, survivor} = Windows.remove_active_window(windows)
    {remaining.tree, survivor, remaining.map}
  end

  laws "closing panes in a fixed nested layout preserves arbitrary surviving window values" do
    law(
      upper_right(left, top, bottom),
      expects:
        close_projection(2, left, top, bottom) ===
          {@left_and_bottom, 3, %{1 => left, 3 => bottom}},
      proof: ~LEAN"""
      change Erlang.erlang.«=:=/2» _ _ = _
      simp [Erlang.erlang.«=:=/2»]
      """
    )

    law(
      lower_right(left, top, bottom),
      expects:
        close_projection(3, left, top, bottom) === {@left_and_top, 2, %{1 => left, 2 => top}},
      proof: ~LEAN"""
      change Erlang.erlang.«=:=/2» _ _ = _
      simp [Erlang.erlang.«=:=/2»]
      """
    )

    law(
      left_pane(left, top, bottom),
      expects:
        close_projection(1, left, top, bottom) === {@right_subtree, 2, %{2 => top, 3 => bottom}},
      proof: ~LEAN"""
      change Erlang.erlang.«=:=/2» _ _ = _
      simp [Erlang.erlang.«=:=/2»]
      """
    )
  end

  laws "a single window cannot be removed" do
    law(
      last_window(window),
      expects:
        Windows.remove_active_window(Windows.new({:leaf, 1}, 1, 2, %{1 => window})) === :error,
      proof: ~LEAN"rfl"
    )
  end
end
