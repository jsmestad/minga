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
