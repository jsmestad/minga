defmodule MingaEditor.Agent.View.PromptRendererTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.View.PromptRenderer
  alias MingaEditor.Agent.ViewContext
  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.UI.Theme
  alias MingaEditor.VimState

  defp prompt_context(text) do
    prompt = start_supervised!({BufferProcess, content: text}, id: make_ref())

    %ViewContext{
      ui_state: %UIState{panel: %UIState.Panel{prompt_buffer: prompt}},
      capabilities: %Capabilities{},
      theme: Theme.get!(:doom_one),
      editing: VimState.new()
    }
  end

  describe "prompt_height/2" do
    test "grows with multiline input" do
      ctx_single = prompt_context("hello")
      ctx_multi = prompt_context("line 1\nline 2\nline 3")

      h_single = PromptRenderer.prompt_height(ctx_single, 80)
      h_multi = PromptRenderer.prompt_height(ctx_multi, 80)

      assert h_single == 3
      assert h_multi > h_single
    end
  end

  describe "input layout helpers" do
    test "input_box_width applies horizontal margins" do
      assert PromptRenderer.input_box_width(80) == 80 - 2 * 2
    end

    test "input_inner_width subtracts border chrome" do
      box_w = PromptRenderer.input_box_width(80)
      inner = PromptRenderer.input_inner_width(box_w)
      assert inner == box_w - 4
    end

    test "compute_input_height includes borders" do
      # Single line: top border(1) + 1 visible line + bottom border(1) = 3
      assert PromptRenderer.compute_input_height(["hello"], 60) == 3
    end

    test "input_v_gap returns the vertical gap constant" do
      assert is_integer(PromptRenderer.input_v_gap())
      assert PromptRenderer.input_v_gap() >= 0
    end
  end
end
