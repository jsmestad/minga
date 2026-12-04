# From the repository root, with Elan on PATH:
# MIX_ENV=test mix deps.get && MIX_ENV=test mix compile && elixir scripts/lynx/turn_execution.exs
Mix.install(
  [{:lynx, github: "josevalim/lynx", ref: "97be49143f975f9c5b1373e5d5f8713972d9ab16"}],
  system_env: [{"ELAN_TOOLCHAIN", "leanprover/lean4:v4.36.0"}]
)

for ebin <- Path.wildcard(Path.expand("../../_build/test/lib/*/ebin", __DIR__)) do
  Code.append_path(ebin)
end

ExUnit.start()

defmodule MingaAgent.TurnExecutionLaws do
  # Lynx invokes Lake in an external process to check each group of laws.
  use ExUnit.Case, async: false
  use Lynx.Case
  @moduletag timeout: 120_000

  alias MingaAgent.Session.TurnExecution

  laws "a provider can complete an admitted turn, not a failed or still-admitting turn" do
    law(failed_turn(reason),
      expects:
        TurnExecution.begin_completion(%{TurnExecution.new() | phase: {:failure, reason}}) ===
          {:error, :invalid_phase},
      proof: ~LEAN"rfl"
    )

    law(still_admitting(),
      expects: begin_while_admitting() === {:error, :invalid_phase},
      proof: ~LEAN"rfl"
    )

    law(reported_error_is_not_terminal(),
      expects: complete_after_reported_error() === :completion,
      proof: ~LEAN"exact ⟨0, fun _ _ => rfl⟩"
    )
  end

  defp begin_while_admitting do
    {:ok, admitting} = TurnExecution.begin_admission(TurnExecution.new())
    TurnExecution.begin_completion(admitting)
  end

  defp complete_after_reported_error do
    {:ok, running} = TurnExecution.begin_turn(TurnExecution.new())

    {:ok, completing} =
      running |> TurnExecution.report_error("warning") |> TurnExecution.begin_completion()

    TurnExecution.phase(completing)
  end

  laws "a saved queue receipt belongs to its original prompt and queue" do
    law(replay(),
      expects:
        TurnExecution.queued_submission(saved(), 1, submission_id()) === {:queued, receipt()},
      proof: ~LEAN"rfl"
    )

    law(stale_prompt(),
      expects:
        TurnExecution.queued_submission(saved(), 2, submission_id()) ===
          {:error, :queue_submission_stale},
      proof: ~LEAN"rfl"
    )

    law(wrong_queue(),
      expects:
        TurnExecution.confirm_queue_receipt(saved(), {1, submission_id(), :follow_up, 1}) ===
          :unchanged,
      proof: ~LEAN"rfl"
    )
  end

  defp submission_id, do: "abcdefghijklmnopqrstuvwx"
  defp receipt, do: {1, submission_id(), :steering, 1}
  defp saved, do: TurnExecution.restore_pending_inputs({2, [], [], [receipt()]})
end
