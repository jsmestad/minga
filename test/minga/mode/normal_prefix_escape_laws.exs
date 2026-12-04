defmodule Minga.Mode.NormalPrefixEscapeLaws do
  # Lynx launches Lake for each law and therefore cannot run in an async ExUnit case.
  use ExUnit.Case, async: false
  @moduletag timeout: 120_000
  use Lynx.Case

  alias Minga.Mode.Normal
  alias Minga.Mode.State

  {:continue, counted} = Normal.handle_key({?2, 0}, %State{})
  {:continue, pending_g} = Normal.handle_key({?g, 0}, counted)
  @pending_g pending_g

  defp after_cancel, do: Normal.handle_key({27, 0}, @pending_g)

  laws "Escape cancels a count waiting behind a normal prefix" do
    cutoff(Access)
    cutoff(Enum)
    cutoff(&Minga.Keymap.Bindings.format_key/1)

    law(
      escape_cancels_counted_prefix(),
      expects:
        match?(
          {:continue, %State{count: nil, prefix_node: nil, prefix_keys: []}},
          after_cancel()
        ),
      proof: ~LEAN"rfl"
    )
  end
end
