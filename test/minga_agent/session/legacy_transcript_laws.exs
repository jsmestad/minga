defmodule MingaAgent.LegacyTranscriptLaws do
  # Lynx invokes Lake in an external process to check each group of laws.
  use ExUnit.Case, async: false
  use Lynx.Case
  @moduletag timeout: 120_000

  alias MingaAgent.Session.Transcript.Legacy

  @time ~U[2026-01-01 00:00:00Z]

  laws "legacy branches share only their recovered history", options: [maxHeartbeats: 400_000] do
    prelude("legacy_transcript_lean")

    cutoff_impls(Enumerable, except: [List, Map])
    cutoff(&Kernel.inspect/1)
    cutoff(&Kernel.inspect/2)
    cutoff(&Enum.OutOfBoundsError.exception/1)
    cutoff(&IO.warn/1)
    cutoff(&IO.warn/2)
    cutoff(&Range.to_list/1)

    law(divergent_messages_never_share_ids(),
      expects: legacy_fork_ids_are_distinct(),
      proof: ~LEAN"""
      refine ⟨24, fun depth deep => ?_⟩
      obtain ⟨k, rfl⟩ : ∃ k : Nat, depth = k + 24 := ⟨depth - 24, by omega⟩
      cbv
      """
    )
  end

  defp legacy_fork_ids_are_distinct do
    prefix = {:user, "shared"}
    ending = {:user, "same words after a fork"}

    {_, [a, b, _archived], _, next_id} =
      Legacy.identify(
        [prefix],
        [7],
        [
          {"a", [prefix, {:assistant, "answer A"}, ending], [], @time},
          {"b", [prefix, {:assistant, "answer B"}, ending], [], @time},
          {"archived", [{:user, "unrelated"}], [40], @time}
        ],
        MapSet.new(),
        1
      )

    [%{id: 7}, %{id: answer_a}, %{id: ending_a}] = a.entries
    [%{id: 7}, %{id: answer_b}, %{id: ending_b}] = b.entries

    fresh_ids = [answer_a, ending_a, answer_b, ending_b]

    answer_a != ending_a and answer_a != answer_b and answer_a != ending_b and
      ending_a != answer_b and ending_a != ending_b and answer_b != ending_b and
      Enum.all?(fresh_ids, &(&1 > 40 and &1 < next_id))
  end
end
