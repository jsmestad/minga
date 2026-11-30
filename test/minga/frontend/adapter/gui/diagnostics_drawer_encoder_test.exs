defmodule Minga.Frontend.Adapter.GUI.DiagnosticsDrawerEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.{Caches, DiagnosticsDrawerEncoder}
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.DiagnosticsDrawer
  alias MingaEditor.Frontend.Protocol.GUI

  test "selection updates name a row without replacing the resident publication" do
    drawer = %DiagnosticsDrawer{
      offer: 7,
      rows:
        {{11, {1, 2}, :error, "first error", nil}, {19, {4, 1}, :warning, "second warning", nil}},
      selected: 11,
      focused?: true
    }

    opcode = Opcodes.gui_diagnostics_drawer()
    {first, caches} = DiagnosticsDrawerEncoder.encode(drawer, %Caches{})
    assert <<^opcode, _len::32, 7::64, 1, 11::64, payload::binary>> = first
    assert payload =~ "first error"
    assert payload =~ "second warning"

    {selection, caches} = DiagnosticsDrawerEncoder.encode(%{drawer | selected: 19}, caches)
    assert <<^opcode, _len::32, 7::64, 1, 19::64, payload::binary>> = selection
    assert String.ends_with?(payload, <<0, 0::32>>)
    refute payload =~ "second warning"

    {replacement, _caches} = DiagnosticsDrawerEncoder.encode(%{drawer | offer: 8}, caches)
    assert <<^opcode, _len::32, 8::64, 1, 11::64, payload::binary>> = replacement
    assert payload =~ "second warning"
  end

  test "drawer actions carry the offered identity and reject incomplete destinations" do
    opcode = Opcodes.gui_action_diagnostics_drawer_action()

    assert GUI.decode_gui_action(opcode, <<7::64, 1, 19::64>>) ==
             {:ok, {:diagnostics_drawer_action, 7, {:visit, 19}}}

    assert GUI.decode_gui_action(opcode, <<7::64, 0, 0::64>>) ==
             {:ok, {:diagnostics_drawer_action, 7, :close}}

    assert GUI.decode_gui_action(opcode, <<7::64, 1, 0::64>>) == :error
    assert GUI.decode_gui_action(opcode, <<0::64, 0, 0::64>>) == :error
  end
end
