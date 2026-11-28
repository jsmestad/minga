defmodule MingaEditor.Agent.SemanticUI.EntryTest do
  use ExUnit.Case, async: true

  alias Minga.RenderModel.UI.ExtensionPanel.Content.{
    Separator,
    StyledRun,
    StyledText,
    Text,
    Unknown
  }

  alias Minga.RenderModel.UI.ExtensionPanel.Panel
  alias MingaEditor.Agent.SemanticUI.Entry

  @source {:extension, :fixture}

  test "panels and dashboard sections accept the same ordered content" do
    for surface <- [:panel, :dashboard_section],
        blocks <- [[], [%Unknown{}, %Separator{}, %Text{text: "note"}]] do
      payload = payload(surface, blocks)
      assert {:ok, %Entry{payload: ^payload}} = new(surface, payload)
    end
  end

  test "invalid nested content keeps the surface error ahead of action errors" do
    nested = %StyledRun{text: "note", fg: 0, attrs: %{bold?: :invalid}}

    for surface <- [:panel, :dashboard_section] do
      assert {:ok, entry} = new(surface, payload(surface, []))

      for blocks <- [%{}, [nested], [%StyledText{runs: [nested]}]] do
        invalid = payload(surface, blocks)
        assert {:error, {:invalid_payload, ^surface}} = new(surface, invalid)
        assert {:error, {:invalid_payload, ^surface}} = Entry.publish(entry, invalid, :invalid)
      end
    end
  end

  test "an invalid block short-circuits before the unvisited tail" do
    for surface <- [:panel, :dashboard_section] do
      assert {:error, {:invalid_payload, ^surface}} =
               new(surface, payload(surface, [:bad_block | :improper_tail]))

      assert_raise FunctionClauseError, fn ->
        new(surface, payload(surface, [%Unknown{} | :improper_tail]))
      end
    end
  end

  test "panel metadata is checked before its content is traversed" do
    panel = payload(:panel, [%Unknown{} | :improper_tail])
    invalid_size = %{panel | size: {:percent, 0}}
    assert new(:panel, invalid_size) == {:error, {:invalid_payload, :panel}}

    missing_size = Map.delete(panel, :size)
    assert_raise KeyError, fn -> new(:panel, missing_size) end

    assert new(:panel, %{missing_size | extension: nil}) == {:error, {:invalid_payload, :panel}}
  end

  defp new(surface, payload),
    do: Entry.new(@source, %{id: "fixture", surface: surface, payload: payload})

  defp payload(:dashboard_section, blocks), do: blocks

  defp payload(:panel, blocks) do
    %Panel{
      extension: "",
      panel_id: "",
      title: "",
      position: :float,
      size: {:lines, 1},
      visible?: false,
      content: blocks
    }
  end
end
