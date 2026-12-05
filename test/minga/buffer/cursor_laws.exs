defmodule Minga.Buffer.CursorLaws do
  # Lynx invokes Lake in an external process to check each group of laws.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Minga.Buffer.{CursorShift, EditDelta}

  @moduletag timeout: 120_000

  @delta %EditDelta{
    start_byte: 0,
    old_end_byte: 0,
    new_end_byte: 1,
    start_position: {0, 0},
    old_end_position: {0, 0},
    new_end_position: {1, 0},
    inserted_text: "\n"
  }

  laws "an insertion above a saved line carries every column unchanged" do
    law(
      shifts(column),
      expects: CursorShift.move(CursorShift.from_delta(@delta), {2, column}) === {3, column},
      proof: ~LEAN"""
      let shifted := Lynx.Term.tuple #[.integer 3, column]
      change Erlang.erlang.«=:=/2» shifted shifted = _
      simp [Erlang.erlang.«=:=/2»]
      """
    )
  end
end
