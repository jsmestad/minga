defmodule Minga.Mode.OperatorPendingLineEndLaws do
  # Lynx launches Lake for each law and therefore cannot run in an async ExUnit case.
  use ExUnit.Case, async: false
  @moduletag timeout: 120_000
  use Lynx.Case

  alias Minga.Mode.OperatorPending
  alias Minga.Mode.OperatorPendingState

  defp commands(:counted) do
    {:continue, counted} = OperatorPending.handle_key({?2, 0}, OperatorPendingState.new(:change))

    case OperatorPending.handle_key({?$, 0}, counted) do
      {:execute_then_transition, commands, :insert, %Minga.Mode.State{count: nil}} -> commands
    end
  end

  laws "counted line-end change keeps one final range command" do
    cutoff(Minga.Mode.TextObjectKeys)
    termination_suffix(&List.duplicate/3, ~LEAN"partial_fixpoint")

    law(
      c2_dollar(),
      expects: commands(:counted) === [{:change_motion_counted, :line_end, 2}],
      proof: ~LEAN"rfl"
    )
  end
end
