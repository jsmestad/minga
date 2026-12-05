defmodule MingaEditor.State.MouseLaws do
  use ExUnit.Case, async: false
  use Lynx.Case

  alias MingaEditor.State.Mouse

  @moduletag timeout: 120_000

  laws "a coordinate drag belongs to the captured pane and buffer" do
    law(only_captured_window_and_buffer(buffer, replacement),
      requires: is_pid(buffer) and is_pid(replacement) and buffer !== replacement,
      expects: ownership(buffer, replacement) === {true, false, false},
      proof: ~LEAN"""
      cases buffer <;>
        simp [«only_captured_window_and_buffer:requires/2», Erlang.erlang.«is_pid/1»,
          Lynx.Except.andAlso, Lynx.Term.true, Lynx.Term.false] at requires
      case pid b =>
        cases replacement <;>
          simp [«only_captured_window_and_buffer:requires/2», Erlang.erlang.«is_pid/1»,
            Lynx.Except.andAlso, Lynx.Term.true, Lynx.Term.false] at requires
        case pid r =>
          simp [Erlang.erlang.«=/=/2», Lynx.Term.true, Lynx.Term.false] at requires
          have same : Erlang.erlang.«=:=/2» (.pid b) (.pid b) = .ok Lynx.Term.true := by
            simp [Erlang.erlang.«=:=/2»]
          have different : Erlang.erlang.«=:=/2» (.pid b) (.pid r) = .ok Lynx.Term.false := by
            simp [Erlang.erlang.«=:=/2», requires]
          change (do
            let a ← Erlang.erlang.«=:=/2» (.pid b) (.pid b)
            let d ← Erlang.erlang.«=:=/2» (.pid b) (.pid r)
            Erlang.erlang.«=:=/2» (.tuple #[a, Lynx.Term.false, d])
              (.tuple #[Lynx.Term.true, Lynx.Term.false, Lynx.Term.false])) = _
          rw [same, different]
          rfl
      """
    )

    law(retired_capture_cannot_reactivate(buffer),
      requires: is_pid(buffer),
      expects: retired_capture(buffer) === {false, :idle, 0},
      proof: ~LEAN"""
      cases buffer <;>
        simp [«retired_capture_cannot_reactivate:requires/1», Erlang.erlang.«is_pid/1»,
          Lynx.Term.true, Lynx.Term.false] at requires
      case pid b => rfl
      """
    )
  end

  defp ownership(buffer, replacement) do
    mouse = Mouse.start_drag(%Mouse{}, {2, 1}, 1, buffer)

    {Mouse.owns_buffer_drag?(mouse, 1, buffer), Mouse.owns_buffer_drag?(mouse, 2, buffer),
     Mouse.owns_buffer_drag?(mouse, 1, replacement)}
  end

  defp retired_capture(buffer) do
    mouse = %Mouse{} |> Mouse.record_press_at(2, 1, 1, 100) |> Mouse.start_drag({2, 1}, 1, buffer)
    retired = Mouse.retire_drag(mouse)

    {Mouse.owns_buffer_drag?(retired, 1, buffer), Mouse.active_drag(retired),
     Mouse.click_count(retired)}
  end
end
