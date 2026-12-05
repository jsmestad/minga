defmodule Minga.Editing.Motion.WordOperatorLaws do
  # Each proof invokes Lake.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Minga.Editing.Motion.Word

  @moduletag timeout: 120_000

  laws "a counted backward word operator at the start of the document cannot claim a range" do
    # These branches cannot return in the proof: neither b nor B may read a line or normalize a successful range here.
    cutoff(&Word.scan_backward/3)
    cutoff(&Word.forward_operator_range/5)
    cutoff(&Word.ending_operator_range/5)
    cutoff(&Word.repeat_backward/4)
    cutoff(&Word.backward_range/3)

    law(no_backward_range(document, operator, count),
      requires: is_integer(count) and count > 0,
      expects:
        {Word.operator_range(document, {0, 0}, operator, :word_backward, count),
         Word.operator_range(document, {0, 0}, operator, :word_backward_big, count)} ===
          {:no_motion, :no_motion},
      proof: ~LEAN"first | rfl | (refine ⟨4, fun depth _ => ?_⟩; rfl)"
    )
  end
end
