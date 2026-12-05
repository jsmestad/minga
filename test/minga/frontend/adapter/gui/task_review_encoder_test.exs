defmodule Minga.Frontend.Adapter.GUI.TaskReviewEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.{Caches, TaskReviewEncoder}
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.TaskReview
  alias MingaEditor.Frontend.Protocol.GUI

  test "Review retains its document while selection, decisions and disclosure change" do
    file_id = {:file, :unreviewed, "/project/lib/a.ex"}

    node = %{
      id: file_id,
      parent: nil,
      kind: :file,
      line: 2,
      fields: [
        %{
          text: "lib/a.ex",
          role: :file,
          range: {0, 8},
          action: {:disclose, file_id},
          requires_current?: false
        }
      ],
      data: %{new_file: true}
    }

    review = %TaskReview{
      window_id: 12,
      generation: 54,
      offer: 63,
      selected_line: 3,
      expandable_groups: %{file_id => %{}},
      nodes: [node]
    }

    opcode = Opcodes.gui_task_review()
    {initial, caches} = TaskReviewEncoder.encode(review, Caches.new())

    assert <<^opcode, _len::32, 12::16, 54::64, 63::64, 3::32, 0::32, 1, 1::32, nodes::binary>> =
             initial

    assert nodes =~ "lib/a.ex"
    assert {nil, ^caches} = TaskReviewEncoder.encode(review, caches)

    closed = %{review | selected_line: nil, offer: 64, closed_groups: [2]}
    {delta, caches} = TaskReviewEncoder.encode(closed, caches)

    assert <<^opcode, _len::32, 12::16, 54::64, 64::64, 0xFFFFFFFF::32, 1::32, 2::32, 0, 0::32>> =
             delta

    {hydrated, _} = TaskReviewEncoder.encode(closed, Caches.new())
    assert hydrated =~ "lib/a.ex"
    {hidden, _} = TaskReviewEncoder.encode(%TaskReview{}, caches)
    assert <<^opcode, _len::32, 0::16, 0::64, 0::64, 0xFFFFFFFF::32, 0::32, 1, 0::32>> = hidden
  end

  test "Review intents distinguish exact field presses, decisions and positive fit reports" do
    opcode = Opcodes.gui_action_task_review_action()

    assert GUI.decode_gui_action(opcode, <<12::16, 54::64, 63::64, 0, 0xFFFFFFF0::32, 1::16>>) ==
             {:ok, {:task_review_action, 12, 54, 63, {:press, 0xFFFFFFF0, 1}}}

    assert GUI.decode_gui_action(opcode, <<12::16, 54::64, 63::64, 2>>) ==
             {:ok, {:task_review_action, 12, 54, 63, {:decision, :task_review_reject}}}

    assert GUI.decode_gui_action(opcode, <<12::16, 54::64, 0::64, 4, 42::16, 19::16>>) ==
             {:ok, {:task_review_action, 12, 54, 0, {:fit, 42, 19}}}

    for invalid <- [
          <<12::16, 0::64, 63::64, 2>>,
          <<12::16, 54::64, 0::64, 2>>,
          <<12::16, 54::64, 0::64, 4, 42::16, 0::16>>,
          <<12::16, 54::64, 63::64, 4, 42::16, 19::16>>,
          <<12::16, 54::64, 63::64, 0, 1::32>>
        ] do
      assert GUI.decode_gui_action(opcode, invalid) == :error
    end
  end
end
