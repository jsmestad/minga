defmodule Minga.Conformance.HiddenRowsCorpusTest do
  @moduledoc """
  Replays the hidden-row conformance transcripts (protocol version 66) on the BEAM's headless frontend.

  An accepted frame must commit and leave exactly the rows and hidden ranges the transcript expects. A frame the
  transcript marks `store_rejected` must break a final-store rule. Pointer and wheel steps are frontend-local
  presentation and are replayed by the Swift and Go runners.
  """

  use ExUnit.Case, async: true

  alias Minga.Test.GUIWindowDecoder
  alias Minga.Test.HeadlessPort

  @corpus Path.expand("corpus", __DIR__)

  @transcripts ~w(
    store/resident_fold_source_lines
    store/resident_fold_toggle_hidden_rows
    store/resident_adjacent_folds
    store/resident_fold_at_line_zero
    store/resident_fold_to_last_line
    store/resident_virtual_rows_around_fold
    store/resident_hidden_rows_rejected
    input/folded_resident_pointer_and_scroll_bounds
    input/resident_virtual_rows_after_fold
    input/resident_click_after_fold_above_view
    input/resident_wheel_after_fold_above_view
  )

  for name <- @transcripts do
    test "#{name} replays on the headless frontend" do
      transcript = Path.join(@corpus, unquote(name) <> ".json") |> File.read!() |> JSON.decode!()
      port = start_supervised!({HeadlessPort, width: 80, height: 24})

      transcript["steps"]
      |> Enum.filter(&(&1["kind"] == "frame"))
      |> Enum.reduce(0, fn step, seq -> replay(port, step, seq) end)
    end
  end

  # The rule each rejected frame of `resident_hidden_rows_rejected` breaks, by the words of its rejection.
  @rejections %{
    "rejected: the ranges are out of order" => "is not after a visible row",
    "rejected: no visible row separates two ranges" => "is not after a visible row",
    "rejected: a range hides no rows" => "hides no rows",
    "rejected: a range starts at store row 0" => "starts at store row 0",
    "rejected: a range runs past the store" => "is past the store",
    "rejected: the anchor's row is hidden" => "anchor's row 4 is hidden",
    "rejected: a fold header counts more than one line" => "fold header counts 4 lines"
  }

  defp replay(_port, %{"expect" => %{"store_rejected" => true}} = step, seq) do
    window = step |> payload() |> GUIWindowDecoder.decode()
    error = assert_raise RuntimeError, fn -> HeadlessPort.validate_resident_store!(window) end
    assert Exception.message(error) =~ Map.fetch!(@rejections, step["note"])

    seq
  end

  defp replay(port, step, seq) do
    :accepted = HeadlessPort.send_transaction(port, seq + 1, seq, 0, [payload(step)])
    assert %{outcome: :accepted} = HeadlessPort.production_state(port), step["note"]

    window = HeadlessPort.window(port, 1)
    expect = step["expect"]

    assert Enum.map(window.rows, &{Integer.to_string(&1.row_id), &1.content_hash}) ==
             Enum.map(expect["rows"], &{&1["row_id"], &1["content_hash"]}),
           step["note"]

    assert window.hidden_ranges ==
             Enum.map(expect["hidden_ranges"], &{&1["start_row"], &1["row_count"]}),
           step["note"]

    seq + 1
  end

  defp payload(step), do: Base.decode64!(step["payload_base64"])
end
