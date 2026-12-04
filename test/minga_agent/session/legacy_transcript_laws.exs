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
    prompt = {:user, "shared"}
    expanded = {:thinking, "consider options", false}
    collapsed = {:thinking, "consider options", true}
    shared_answer = {:assistant, "common answer"}
    ending = {:user, "same words after a fork"}
    old_archive_id = 4_294_967_295

    {active, [a, b, archive], pins, next_id} =
      Legacy.identify(
        [prompt, expanded, shared_answer],
        [7, 8, 9],
        [
          {"a", [prompt, collapsed, shared_answer, {:assistant, "answer A"}, ending], [], @time},
          {"b", [prompt, expanded, shared_answer, {:assistant, "answer B"}, ending], [], @time},
          {"archive", [{:user, "unrelated"}], [old_archive_id], @time}
        ],
        MapSet.new([old_archive_id]),
        1
      )

    [%{id: prompt_id}, %{id: thinking_id}, %{id: shared_id}] = active

    [%{id: ^prompt_id}, %{id: ^thinking_id}, %{id: ^shared_id}, %{id: answer_a}, %{id: ending_a}] =
      a.entries

    [%{id: ^prompt_id}, %{id: ^thinking_id}, %{id: ^shared_id}, %{id: answer_b}, %{id: ending_b}] =
      b.entries

    [%{id: archive_id}] = archive.entries

    fresh_ids = [answer_a, ending_a, answer_b, ending_b]

    answer_a != ending_a and answer_a != answer_b and answer_a != ending_b and
      ending_a != answer_b and ending_a != ending_b and answer_b != ending_b and
      Enum.all?(fresh_ids, &(&1 > archive_id and &1 < next_id)) and
      MapSet.member?(pins, archive_id) and next_id < old_archive_id
  end
end
