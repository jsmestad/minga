defmodule Minga.Buffer.LinesLaws do
  # Lynx invokes Lake in an external process to check each group of laws.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Minga.Buffer.Lines

  @moduletag timeout: 120_000

  laws "physical text rows exclude the terminal newline's empty EOF position" do
    law(
      terminator_does_not_add_line(count),
      requires: is_integer(count) and count > 0,
      expects: Lines.last_text_line(count + 1, true) === Lines.last_text_line(count, false),
      proof: ~LEAN"""
      cases count <;>
        simp [«terminator_does_not_add_line:requires/1», Erlang.erlang.«is_integer/1»,
          Lynx.Except.andAlso, Lynx.Term.true, Lynx.Term.false] at requires
      case integer n =>
        have positive : 0 < n := by
          by_cases h : 0 < n
          · exact h
          · simp [h] at requires
        have extra : 1 < n + 1 := by omega
        simp [«terminator_does_not_add_line:ensures/1», Elixir.Minga.Buffer.Lines.«last_text_line/2»,
          positive, extra, Erlang.erlang.«=:=/2», Lynx.Term.true] <;> omega
      """
    )
  end
end
