defmodule MingaEditor.Agent.View.PromptRendererTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.View.PromptRenderer
  alias MingaEditor.Agent.ViewContext
  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.State, as: EditorState
  alias MingaAgent.RuntimeState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Highlighting
  alias MingaEditor.VimState
  alias MingaEditor.UI.Theme

  defp base_state(opts \\ []) do
    rows = Keyword.get(opts, :rows, 40)
    cols = Keyword.get(opts, :cols, 120)
    {:ok, buf} = BufferProcess.start_link(content: "line one\nline two\nline three")

    input_lines = Keyword.get(opts, :input_lines, [Keyword.get(opts, :input_text, "")])

    input_cursor =
      Keyword.get(opts, :input_cursor, {0, String.length(Keyword.get(opts, :input_text, ""))})

    {:ok, prompt_buf} = BufferProcess.start_link(content: Enum.join(input_lines, "\n"))
    BufferProcess.move_to(prompt_buf, input_cursor)

    agent = %AgentState{
      runtime: %RuntimeState{status: :idle},
      error: nil,
      spinner_timer: nil
    }

    agentic =
      %UIState{
        panel: %UIState.Panel{
          visible: true,
          input_focused: Keyword.get(opts, :input_focused, false),
          credentials_configured: Keyword.get(opts, :credentials_configured, true),
          prompt_buffer: prompt_buf
        }
      }
      |> UIState.activate(nil, nil)
      |> UIState.set_focus(Keyword.get(opts, :focus, :chat))

    %EditorState{
      frontend: %MingaEditor.State.Frontend{
        port_manager: self(),
        terminal_viewport: MingaEditor.Viewport.new(rows, cols)
      },
      parser: %MingaEditor.State.Parser{highlighting: %Highlighting{}},
      workspace: %MingaEditor.Session.State{
        editing: VimState.new(),
        buffers: %Buffers{active: buf, list: [buf], active_index: 0},
        agent_ui: agentic
      },
      interaction: %MingaEditor.State.Interaction{},
      shell_runtime:
        Runtime.new(
          Runtime.default_entry(),
          MingaEditor.Shell.Traditional.State.replace_agent(
            %MingaEditor.Shell.Traditional.State{},
            agent
          )
        ),
      appearance: %MingaEditor.State.Appearance{theme: Theme.get!(:doom_one)}
    }
  end

  describe "prompt_height/2" do
    test "returns a positive integer" do
      state = base_state()
      ctx = ViewContext.from_editor_state(state)
      height = PromptRenderer.prompt_height(ctx, 80)
      assert is_integer(height)
      assert height >= 3
    end

    test "grows with multiline input" do
      state_single = base_state(input_lines: ["hello"])
      ctx_single = ViewContext.from_editor_state(state_single)
      state_multi = base_state(input_lines: ["line 1", "line 2", "line 3"])
      ctx_multi = ViewContext.from_editor_state(state_multi)

      h_single = PromptRenderer.prompt_height(ctx_single, 80)
      h_multi = PromptRenderer.prompt_height(ctx_multi, 80)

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
