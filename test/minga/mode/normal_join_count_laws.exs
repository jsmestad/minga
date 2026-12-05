defmodule Minga.Mode.NormalJoinCountLaws do
  # Lynx launches Lake for each law and therefore cannot run in an async ExUnit case.
  use ExUnit.Case, async: false
  @moduletag timeout: 120_000
  use Lynx.Case

  alias Minga.Mode.Normal
  alias Minga.Mode.State

  {:continue, counted} = Normal.handle_key({?2, 0}, %State{})
  @counted counted

  laws "J carries total line count in one command rather than repeating seams" do
    # Other normal-key branches use these helpers; the J branch does not reach them.
    cutoff(Access)
    cutoff(Enum)
    cutoff(&Minga.Keymap.Bindings.format_key/1)

    law(
      counted_j(count),
      requires: is_integer(count) and count > 0,
      expects:
        match?(
          {:execute, {:join_lines, ^count}, %State{count: nil}},
          Normal.handle_key({?J, 0}, %{@counted | count: count})
        ),
      proof: ~LEAN"""
      cases count <;>
        simp [«counted_j:requires/1», Erlang.erlang.«is_integer/1»,
          Lynx.Except.andAlso, Lynx.Term.true, Lynx.Term.false] at requires
      case integer n =>
        have same : Erlang.erlang.«=:=/2» (.integer n) (.integer n) =
            .ok Lynx.Term.true := by simp [Erlang.erlang.«=:=/2»]
        change Lynx.Except.guard
          (Erlang.erlang.«=:=/2» (.integer n) (.integer n))
          (fun _ => pure Lynx.Term.true) (fun _ => pure Lynx.Term.false) = _
        rw [same]
        rfl
      """
    )
  end
end
