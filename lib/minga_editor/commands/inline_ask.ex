defmodule MingaEditor.Commands.InlineAsk do
  @moduledoc """
  Inline ask commands.
  """

  @behaviour Minga.Command.Provider

  alias Minga.Buffer
  alias Minga.Command
  alias Minga.Mode.VisualState
  alias Minga.Project.FileRef
  alias MingaEditor.AgentLifecycle
  alias MingaEditor.BufferFileIdentity
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.InlineAsk
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Workspace

  @type state :: EditorState.t()

  @impl true
  @spec __commands__() :: [Command.t()]
  def __commands__ do
    [
      %Command{
        name: :inline_ask,
        description: "Ask about the current line or selection",
        requires_buffer: true,
        execute: &open/1
      }
    ]
  end

  @doc "Opens an inline ask for the active buffer."
  @spec open(state()) :: state()
  def open(%{workspace: %{buffers: %{active: nil}}} = state),
    do: MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Open a file before asking")

  def open(%{workspace: %{buffers: %{active: buffer_pid}}} = state) when is_pid(buffer_pid) do
    {line, _col} = Buffer.cursor(buffer_pid)

    open_with_context(
      state,
      buffer_pid,
      anchor_line(state, line),
      selection_range(state, line),
      context_text(state, buffer_pid, line)
    )
  end

  @doc "Opens a question on a known buffer with context captured by the caller."
  @spec open_with_context(
          state(),
          pid(),
          non_neg_integer(),
          {non_neg_integer(), non_neg_integer()} | nil,
          String.t()
        ) :: state()
  def open_with_context(state, buffer_pid, line, range, context) do
    {:ok, file_ref, label} = file_ref_for_active_buffer(state, buffer_pid)

    ask =
      InlineAsk.new(
        buffer_pid,
        file_ref,
        label,
        line,
        range,
        context
      )

    state
    |> MingaEditor.Shell.Traditional.Workflow.install_inline_ask(ask)
    |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish("Inline ask: type a question")
  end

  @doc "Promotes an answered inline ask into a normal agent workspace."
  @spec promote(state(), InlineAsk.t(), keyword()) :: state()
  def promote(state, ask, opts \\ [])

  def promote(state, %InlineAsk{phase: {:answered, _response}} = ask, opts) do
    promote_answered(state, ask, opts)
  end

  def promote(state, %InlineAsk{}, _opts) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
      state,
      "Wait for the inline answer before promoting"
    )
  end

  @spec promote_answered(state(), InlineAsk.t(), keyword()) :: state()
  defp promote_answered(state, %InlineAsk{} = ask, opts) do
    session_starter = Keyword.get(opts, :session_starter, &start_promoted_agent_session/2)
    history = [{:user, ask.prompt}, {:assistant, InlineAsk.response(ask)}]

    state = dismiss_without_stop(state, ask.buffer_pid)
    state = create_agent_tab(state)
    state = session_starter.(state, {:seed, history})
    state = add_file_to_active_workspace(state, ask.file_ref)

    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
      state,
      "Promoted inline ask to workspace"
    )
  end

  # The session starts without blocking the Editor; the answered history is
  # seeded once the session is bound to the new workspace.
  @spec start_promoted_agent_session(state(), MingaEditor.Agent.SessionStart.follow_up()) ::
          state()
  defp start_promoted_agent_session(state, follow_up) do
    AgentSession.start_agent_session(state,
      session_start_hook_enabled?: false,
      follow_up: follow_up
    )
  end

  @spec create_agent_tab(state()) :: state()
  defp create_agent_tab(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    {tb, tab} =
      MingaEditor.TabWorkflow.insert_agent(
        tb,
        "Inline Ask",
        state.frontend.terminal_viewport,
        state.workspace.file_tree.project_root
      )

    shell_state =
      MingaEditor.Shell.Traditional.State.install_tab_bar(
        MingaEditor.Shell.Runtime.state(state.shell_runtime),
        tb
      )

    %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }
    |> MingaEditor.TabWorkflow.switch(tab.id)
  end

  defp create_agent_tab(state), do: state

  @doc """
  Shows a promoted Inline Ask's history once the session that started for it has seeded it.

  `MingaEditor.Agent.SessionFollowUp` sends the seed without waiting and runs this when the session answers.
  """
  @spec show_seeded_session(state(), pid()) :: state()
  def show_seeded_session(state, session) when is_pid(session) do
    if MingaEditor.Shell.Runtime.active_session(state.shell_runtime) == session,
      do: AgentLifecycle.sync_transcript(state, :messages_changed),
      else: state
  end

  @doc "The sentence that tells the user a promoted Inline Ask's history was not added."
  @spec seed_failure_message(term()) :: String.t()
  def seed_failure_message(reason),
    do: "Inline Ask history could not be added to the agent session: #{inspect(reason)}"

  @spec add_file_to_active_workspace(state(), FileRef.t()) :: state()
  defp add_file_to_active_workspace(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state,
         %FileRef{} = file_ref
       ) do
    case TabBar.active_workspace(tb) do
      %Workspace{} = workspace ->
        workspace = Workspace.add_file(workspace, file_ref)

        install_tab_bar(
          state,
          MingaEditor.State.TabBar.accept_workspace(tb, workspace)
        )

      nil ->
        state
    end
  end

  defp add_file_to_active_workspace(state, _file_ref), do: state

  @spec install_tab_bar(state(), TabBar.t()) :: state()
  defp install_tab_bar(state, tab_bar) do
    MingaEditor.WorkspaceWorkflow.install_tab_bar(state, tab_bar)
  end

  @spec dismiss_without_stop(state(), pid()) :: state()
  defp dismiss_without_stop(state, buffer_pid) when is_pid(buffer_pid) do
    {state, _session_pid} =
      MingaEditor.Shell.Traditional.Workflow.cancel_inline_ask(state, buffer_pid)

    state
  end

  @spec file_ref_for_active_buffer(state(), pid()) ::
          {:ok, FileRef.t(), String.t()} | {:error, String.t()}
  defp file_ref_for_active_buffer(state, buffer_pid),
    do: BufferFileIdentity.resolve(state, buffer_pid)

  @spec anchor_line(state(), non_neg_integer()) :: non_neg_integer()
  defp anchor_line(state, fallback_line) do
    case selection_range(state, fallback_line) do
      {first, last} -> max(first, last)
      nil -> fallback_line
    end
  end

  @spec context_text(state(), pid(), non_neg_integer()) :: String.t()
  defp context_text(state, buffer_pid, fallback_line) do
    case selection_range(state, fallback_line) do
      {first, last} -> Buffer.content_on_lines(buffer_pid, first, last)
      nil -> Buffer.content_on_lines(buffer_pid, fallback_line, fallback_line)
    end
  catch
    :exit, _ -> ""
  end

  @spec selection_range(state(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()} | nil
  defp selection_range(
         %{
           workspace: %{
             buffers: %{active: buffer_pid},
             editing: %{mode: mode, mode_state: %VisualState{} = ms}
           }
         },
         _fallback_line
       )
       when mode in [:visual, :visual_line] and is_pid(buffer_pid) do
    {cursor_line, _col} = Buffer.cursor(buffer_pid)
    {anchor_line, _col} = ms.visual_anchor
    {min(cursor_line, anchor_line), max(cursor_line, anchor_line)}
  end

  defp selection_range(_state, _fallback_line), do: nil
end
