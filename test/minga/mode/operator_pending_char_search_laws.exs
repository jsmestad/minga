defmodule Minga.Mode.OperatorPendingCharSearchLaws do
  # Lynx launches Lake to verify the group of laws.
  use ExUnit.Case, async: false
  @moduletag timeout: 120_000
  use Lynx.Case

  alias Minga.Mode.OperatorPending
  alias Minga.Mode.OperatorPendingState

  {:continue, pending} = OperatorPending.handle_key({?f, 0}, OperatorPendingState.new(:delete))
  @pending pending

  laws "a pending find consumes its target and retains the operator count" do
    cutoff(Minga.Mode.TextObjectKeys)
    termination_suffix(&List.duplicate/3, ~LEAN"partial_fixpoint")

    law(
      counted_find(count),
      requires: is_integer(count) and count > 0,
      expects:
        match?(
          {:execute_then_transition,
           [{:delete_motion, {:char_search, :f, "w", ^count, :initial}}], :normal,
           %Minga.Mode.State{}},
          OperatorPending.handle_key({?w, 0}, %{@pending | op_count: count})
        ),
      proof: ~LEAN"""
      cases count <;>
        simp [«counted_find:requires/1», Erlang.erlang.«is_integer/1»,
          Lynx.Except.andAlso, Lynx.Term.true, Lynx.Term.false] at requires
      case integer n =>
        change Lynx.Except.guard
          (Erlang.erlang.«=:=/2» (.integer (n * 1)) (.integer n))
          (fun _ => pure Lynx.Term.true) (fun _ => pure Lynx.Term.false) = _
        simp [Erlang.erlang.«=:=/2»]
      """
    )

    law(
      printable_target(codepoint),
      requires: is_integer(codepoint) and codepoint >= 32 and codepoint <= 126,
      expects:
        match?(
          {:execute_then_transition, [{:delete_motion, {:char_search, :f, _, 1, :initial}}],
           :normal, %Minga.Mode.State{}},
          OperatorPending.handle_key({codepoint, 0}, @pending)
        ),
      proof: ~LEAN"""
      cases codepoint <;>
        simp [«printable_target:requires/1», Erlang.erlang.«is_integer/1»,
          Lynx.Except.andAlso, Lynx.Term.true, Lynx.Term.false] at requires
      case integer n =>
        have low : 32 ≤ n := by
          by_cases h : 32 ≤ n
          · exact h
          · simp [h] at requires
        have high : n ≤ 126 := by
          by_cases h : n ≤ 126
          · exact h
          · simp [low, h] at requires
        have notDEL : n ≠ 127 := by omega
        have notKitty : ¬ 57344 ≤ n := by omega
        have notNSEvent : ¬ 63232 ≤ n := by omega
        have valid : 0 ≤ n ∧ n ≤ 0x10ffff ∧ (n < 0xd800 ∨ 0xdfff < n) := by omega
        obtain ⟨b, encoded⟩ : ∃ b, Lynx.Term.Bitstring.utf8Segment (.integer n) = .ok b := by
          simp [Lynx.Term.Bitstring.utf8Segment, valid]
        unfold «printable_target:ensures/1» Elixir.Minga.Mode.OperatorPending.«handle_key/2»
        set_option maxRecDepth 4096 in
          simp [low, notDEL, notKitty, notNSEvent, encoded, Lynx.Except.andAlso,
            Lynx.Term.getMapKeys, Lynx.Except.guard, Erlang.erlang.«is_integer/1»,
            Erlang.erlang.«not/1», Lynx.Term.true, Lynx.Term.false]
          rfl
      """
    )
  end
end
