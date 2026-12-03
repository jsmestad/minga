defmodule Minga.Frontend.Adapter.GUI.QuickfixDrawerEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.{Caches, QuickfixDrawerEncoder}
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.QuickfixDrawer
  alias MingaEditor.Frontend.Protocol.GUI

  test "rows go out once per list, and focus or highlight changes send only metadata" do
    drawer = %QuickfixDrawer{
      offer: 7,
      title: "Quickfix 2 · from :Minga review",
      rows: {{"lib/a.ex:4", "Minga change"}, {"lib/b.ex:9", "Minga change"}},
      selected: 1,
      current: nil,
      focused?: true
    }

    opcode = Opcodes.gui_quickfix_drawer()
    {first, caches} = QuickfixDrawerEncoder.encode(drawer, %Caches{})
    assert <<^opcode, _len::32, 7::64, 1, 1::32, 0::32, payload::binary>> = first
    assert payload =~ "Quickfix 2 · from :Minga review"
    assert payload =~ "lib/b.ex:9"

    assert {nil, ^caches} = QuickfixDrawerEncoder.encode(drawer, caches)

    {jumped, caches} =
      QuickfixDrawerEncoder.encode(%{drawer | selected: 2, current: 2, focused?: false}, caches)

    assert <<^opcode, _len::32, 7::64, 0, 2::32, 2::32, payload::binary>> = jumped
    assert String.ends_with?(payload, <<0, 0::32>>)
    refute payload =~ "lib/b.ex:9"

    {hidden, _caches} = QuickfixDrawerEncoder.encode(%QuickfixDrawer{}, caches)
    assert <<^opcode, _len::32, 0::64, 0, 0::32, 0::32, 0::16, 0, 1, 0::32>> = hidden
  end

  test "drawer actions name the shown list and a row id, and reject a visit without a row" do
    opcode = Opcodes.gui_action_quickfix_drawer_action()

    assert GUI.decode_gui_action(opcode, <<7::64, 1, 3::32>>) ==
             {:ok, {:quickfix_drawer_action, 7, {:visit, 2}}}

    assert GUI.decode_gui_action(opcode, <<7::64, 0, 0::32>>) ==
             {:ok, {:quickfix_drawer_action, 7, :close}}

    assert GUI.decode_gui_action(opcode, <<7::64, 1, 0::32>>) == :error
    assert GUI.decode_gui_action(opcode, <<0::64, 0, 0::32>>) == :error
  end
end
