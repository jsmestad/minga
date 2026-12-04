defmodule Minga.Mode.NormalPrefixEscapeLaws do
  # Lynx launches Lake for each law and therefore cannot run in an async ExUnit case.
  use ExUnit.Case, async: false
  @moduletag timeout: 120_000
  use Lynx.Case

  alias Minga.Mode
  alias Minga.Mode.State, as: ModeState

  defp cancel_counted_prefix do
    Mode.clear_pending(%ModeState{count: 2, prefix_node: %{}, prefix_keys: ["g"]})
    |> then(fn cancelled ->
      {cancelled.count, cancelled.prefix_node, cancelled.prefix_keys}
    end)
  end

  laws "Escape cancels a count waiting behind a normal prefix" do
    law(
      escape_cancels_counted_prefix(),
      expects: cancel_counted_prefix() === {nil, nil, []},
      proof: ~LEAN"rfl"
    )
  end
end
