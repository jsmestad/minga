defmodule MingaEditor.LspActions.ReferencesLaws do
  @moduledoc "Kernel-checked laws for LSP reference location decoding."

  # async: false because Lynx runs Lake in an external process for this law group.
  use ExUnit.Case, async: false
  use Lynx.Case

  @moduletag timeout: 120_000

  alias Minga.LSP.Location

  laws "reference responses preserve the server's exact external columns" do
    law(emoji_utf16_target(),
      expects:
        Location.decode(%{
          "uri" => "file:///main.go",
          "range" => %{
            "start" => %{"line" => 4, "character" => 11},
            "end" => %{"line" => 4, "character" => 17}
          }
        }) === {"file:///main.go", 4, 11},
      proof: ~LEAN"rfl"
    )

    law(ascii_control_target(),
      expects:
        Location.decode(%{
          "uri" => "file:///main.go",
          "range" => %{
            "start" => %{"line" => 5, "character" => 1},
            "end" => %{"line" => 5, "character" => 7}
          }
        }) === {"file:///main.go", 5, 1},
      proof: ~LEAN"rfl"
    )
  end
end
