defmodule Minga.Test.ScopedInputHelpers do
  @moduledoc false

  import ExUnit.Assertions

  alias MingaEditor.Agent.UIState
  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{Conversation, Conversations, Windows}
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.Frontend
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.VimState
  alias MingaEditor.Input.Scoped
  alias MingaEditor.{Viewport, Window, WindowTree}
  alias Minga.Mode
  alias Minga.Project.FileTree
  alias Minga.Project.FileTree.BufferSync
  alias Minga.Test.StubServer

  @type handler_result :: {:handled | :passthrough, EditorState.t()}

  @spec base_state(keyword()) :: EditorState.t()
  def base_state(opts) do
    opts = Keyword.put_new_lazy(opts, :sidebar_registry, fn -> private_sidebar_registry() end)
    {:ok, buf} = BufferProcess.start_link(content: "hello world")
    {:ok, prompt_buf} = BufferProcess.start_link(content: "")

    agent = %AgentState{}

    agentic = %UIState{
      panel: %UIState.Panel{
        visible: Keyword.get(opts, :panel_visible, false),
        input_focused: Keyword.get(opts, :input_focused, false),
        prompt_buffer: prompt_buf
      }
    }

    mode = if(Keyword.get(opts, :input_focused, false), do: :insert, else: :normal)

    %EditorState{
      frontend: Frontend.new(port_manager: self()),
      extension_surfaces:
        ExtensionSurfaces.new(sidebar_registry: Keyword.fetch!(opts, :sidebar_registry)),
      workspace: %MingaEditor.Session.State{
        editing: %VimState{mode: mode, mode_state: Mode.initial_state()},
        buffers: %Buffers{active: buf, list: [buf]},
        keymap_scope: Keyword.get(opts, :keymap_scope, :editor),
        agent_ui: agentic
      },
      shell_runtime:
        Runtime.new(
          Runtime.default_entry(),
          %TraditionalState{}
          |> TraditionalState.replace_agent(agent)
          |> TraditionalState.install_tab_bar(TabBar.new(Tab.new_file(1, "[no file]")))
        )
    }
    |> maybe_mount_conversation(opts)
  end

  defp maybe_mount_conversation(state, opts) do
    if Keyword.get(opts, :agentic_active, false), do: mount_conversation(state, nil), else: state
  end

  @spec activated_agent_state() :: {EditorState.t(), pid(), pid()}
  def activated_agent_state do
    state = base_state(keymap_scope: :editor, agentic_active: false)
    file_buffer = state.workspace.buffers.active
    {:ok, session} = StubServer.start_link()

    state = mount_conversation(state, session)

    {state, session, file_buffer}
  end

  @doc "Mounts a named conversation beside the fixture's ordinary source pane."
  @spec mount_conversation(EditorState.t(), pid() | nil, String.t()) :: EditorState.t()
  def mount_conversation(state, session, id \\ "fixture-agent") do
    source =
      case state.workspace.buffers.active do
        buffer when is_pid(buffer) -> Window.new(1, buffer, 24, 80, {0, 0})
        nil -> Window.new_empty_state(1, 24, 80)
      end

    chat = Window.new_agent_chat(2, id, Viewport.new(24, 80), 1)
    {:ok, tree} = WindowTree.split(WindowTree.new(1), 1, :vertical, 2)
    windows = Windows.new(tree, 1, 3, %{1 => source, 2 => chat})

    workspace =
      state.workspace
      |> MingaEditor.Session.State.set_windows(windows)
      |> MingaEditor.Session.State.focus_window(2, nil)

    ui = state.workspace.agent_ui
    entry = Conversation.new(id, ui)
    entry = if is_pid(session), do: Conversation.attach(entry, session), else: entry

    state
    |> Map.put(:workspace, workspace)
    |> Conversations.open(entry)
    |> Conversations.remember(id)
  end

  @spec focus_prompt(EditorState.t(), String.t()) :: EditorState.t()
  def focus_prompt(state, text) do
    MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
      state,
      (fn ui ->
         ui
         |> MingaEditor.Agent.PromptBuffer.set_input_focused(true)
         |> MingaEditor.Agent.PromptBuffer.set_prompt_text(text)
       end).(state.workspace.agent_ui)
    )
  end

  @spec assert_passthrough_then_handled(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          handler_result()
  def assert_passthrough_then_handled(state, cp, mods) do
    assert {:passthrough, _} = Scoped.handle_key(state, cp, mods)
    assert {:handled, _} = walk_surface_handlers(state, cp, mods)
  end

  @doc false
  @spec walk_surface_handlers(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          handler_result()
  def walk_surface_handlers(state, cp, mods) do
    Enum.reduce_while(MingaEditor.Input.surface_handlers(), {:passthrough, state}, fn handler,
                                                                                      {_, acc} ->
      case handler.handle_key(acc, cp, mods) do
        {:handled, new_state} -> {:halt, {:handled, new_state}}
        {:passthrough, new_state} -> {:cont, {:passthrough, new_state}}
      end
    end)
  end

  @doc "Walks each key through the surface handler chain and returns the final state."
  @spec walk_keys(EditorState.t(), [{non_neg_integer(), non_neg_integer()}]) :: EditorState.t()
  def walk_keys(state, keys) do
    Enum.reduce(keys, state, fn {cp, mods}, acc ->
      {:handled, acc} = walk_surface_handlers(acc, cp, mods)
      acc
    end)
  end

  @doc "Returns the text shown in the `*Help*` buffer, or nil when none was shown."
  @spec help_text(EditorState.t()) :: String.t() | nil
  def help_text(%EditorState{workspace: %{buffers: %{help: help}}}) when is_pid(help),
    do: Minga.Buffer.content(help)

  def help_text(_state), do: nil

  @spec ft(EditorState.t()) :: FileTreeState.t()
  def ft(state), do: state.workspace.file_tree

  @spec make_tree_state(String.t()) :: EditorState.t()
  def make_tree_state(tmp_dir), do: make_tree_state(tmp_dir, 5)

  @spec make_tree_state(String.t(), non_neg_integer()) :: EditorState.t()
  def make_tree_state(tmp_dir, file_count) do
    if file_count > 0 do
      for i <- 1..file_count do
        File.write!(
          Path.join(tmp_dir, "file_#{String.pad_leading(to_string(i), 2, "0")}.txt"),
          ""
        )
      end
    end

    tree = tmp_dir |> FileTree.new() |> FileTree.ensure_entries()
    buf = BufferSync.start_buffer(tree)

    state = base_state(keymap_scope: :file_tree)

    %{
      state
      | workspace:
          MingaEditor.Session.State.set_file_tree(
            state.workspace,
            FileTreeState.open(%FileTreeState{}, tree, buf)
          )
    }
  end

  defp private_sidebar_registry do
    table = Module.concat(__MODULE__, "Sidebar#{System.unique_integer([:positive])}")

    ExUnit.Callbacks.start_supervised!(
      {MingaEditor.Extension.Sidebar, name: table, notify: false}
    )

    table
  end
end
