defmodule MingaEditor.Frontend.OutputDrawerActionTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Frontend.Protocol.GUI

  test "an output action names the offer and the stream that displayed its target" do
    for {payload, action} <- [
          {<<0>>, :close},
          {<<1, 42::32>>, {:visit, 42}},
          {<<2, 3>>, {:toggle_level, 3}},
          {<<3, 7>>, {:toggle_subsystem, 7}},
          {<<4, 3::16, "λ!">>, {:query, "λ!"}},
          {<<5>>, :reset_filters},
          {<<6, 9::32, 2::32>>, {:scrolled_away, 9, 2}},
          {<<7>>, :latest},
          {<<8, 45>>, {:resize, 45}},
          {<<9, 7::32>>, {:select, 7}},
          {<<10>>, :open_query},
          {<<11>>, :open_levels},
          {<<12>>, :open_subsystems},
          {<<13, 6::32, 3::32>>, {:viewport, 6, 3}}
        ] do
      assert GUI.decode_gui_action(0x7C, <<17::64, 8::32, payload::binary>>) ==
               {:ok, {:output_drawer_action, 17, 8, action}}
    end
  end

  test "missing identity, inexact payloads and invalid targets cannot become an action" do
    for payload <- [
          <<0, 1>>,
          <<1, 0::32>>,
          <<2, 4>>,
          <<3, 8>>,
          <<4, 1::16, 255>>,
          <<6, 9::32>>,
          <<6, 9::32, 0::32>>,
          <<8, 61>>,
          <<13, 0::32, 1::32>>
        ] do
      assert GUI.decode_gui_action(0x7C, <<17::64, 8::32, payload::binary>>) == :error
    end

    assert GUI.decode_gui_action(0x7C, <<0::64, 8::32, 0>>) == :error
    assert GUI.decode_gui_action(0x7C, <<17::64, 0::32, 0>>) == :error
    assert GUI.decode_gui_action(0x0A, <<>>) == :error
    assert GUI.decode_gui_action(0x0B, <<30>>) == :error
  end
end
