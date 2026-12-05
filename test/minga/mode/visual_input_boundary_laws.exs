defmodule Minga.Mode.VisualInputBoundaryLaws do
  # Lynx invokes Lake in an external process.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Minga.Mode
  alias Minga.Mode.VisualState

  @moduletag timeout: 120_000

  laws "discard unfinished Visual input without discarding the selection" do
    law(clear_prefix(count, prefix, modifier),
      expects:
        Mode.clear_pending(%VisualState{
          visual_type: :line,
          visual_anchor: {7, 3},
          count: count,
          pending_g: prefix,
          text_object_modifier: modifier
        }) === %VisualState{visual_type: :line, visual_anchor: {7, 3}},
      proof: ~LEAN"rfl"
    )
  end
end
