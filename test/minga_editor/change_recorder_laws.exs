defmodule MingaEditor.ChangeRecorderLaws do
  # Lynx invokes Lake in an external process to check each group of laws.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias MingaEditor.ChangeRecorder

  @moduletag timeout: 120_000

  laws "a recorded change replays its buffered prefixes in input order" do
    law(
      preserves_prefix_order(first, second, edit),
      expects: record_change(first, second, edit) === [first, second, edit],
      proof: ~LEAN"""
      let keys := Lynx.Term.cons first (.cons second (.cons edit .nil))
      change Erlang.erlang.«=:=/2» keys keys = _
      simp [Erlang.erlang.«=:=/2»]
      """
    )
  end

  laws "a completed visual shift supersedes every prior recording" do
    law(
      replaces_previous_shift_payload(previous, pending, recorded, height),
      requires: is_integer(height) and height > 0,
      expects:
        shift_payloads(previous, pending, recorded, height) === {
          {{:visual_shift, :indent, height}, [], :idle},
          {{:visual_shift, :dedent, height}, [], :idle},
          {{:visual_shift, :indent, height}, [], :idle},
          {{:visual_shift, :dedent, height}, [], :idle}
        },
      proof: ~LEAN"""
      change Erlang.erlang.«=:=/2» _ _ = _
      simp [Erlang.erlang.«=:=/2»]
      """
    )
  end

  # The prior change and keys are arbitrary, including an older deletion or
  # semantic review action. Cover both idle and active non-replaying phases.
  defp shift_payloads(previous, pending, recorded, height) do
    rec = %ChangeRecorder{
      last_change: previous,
      pending_keys: pending
    }

    recording = %{rec | phase: {:recording, recorded}}

    {shift_payload(rec, :indent, height), shift_payload(rec, :dedent, height),
     shift_payload(recording, :indent, height), shift_payload(recording, :dedent, height)}
  end

  defp shift_payload(rec, direction, height) do
    shifted = ChangeRecorder.record_visual_shift(rec, direction, height)
    {ChangeRecorder.get_last_change(shifted), shifted.pending_keys, shifted.phase}
  end

  defp record_change(first, second, edit) do
    ChangeRecorder.new()
    |> ChangeRecorder.buffer_pending_key(first)
    |> ChangeRecorder.buffer_pending_key(second)
    |> ChangeRecorder.start_recording()
    |> ChangeRecorder.record_key(edit)
    |> ChangeRecorder.stop_recording()
    |> ChangeRecorder.get_last_change()
  end
end
