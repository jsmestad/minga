defmodule MingaEditor.Shell.Traditional.BackgroundSubagentTest do
  use ExUnit.Case, async: true

  alias Minga.Test.StubServer
  alias MingaAgent.Subagent.Handle
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Handlers.EventDispatcher
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations, Tab, TabBar}

  test "the background child stays in Tasks without changing source or workspace focus" do
    session = start_supervised!({StubServer, []})

    handle =
      Handle.new(
        session_id: "session-4",
        pid: session,
        task: "Write tests",
        started_at: ~U[2026-05-09 00:00:00Z]
      )

    tabs = TabBar.new(Tab.new_file(1, "editor.ex"))

    state = %EditorState{
      shell_runtime: Runtime.new(Runtime.default_entry(), %ShellState{tab_bar: tabs}),
      workspace: %SessionState{}
    }

    first = EventDispatcher.dispatch(state, :background_subagent_started, handle, :event)
    repeated = EventDispatcher.dispatch(first, :background_subagent_started, handle, :event)

    assert {:ok, %Conversation{session: ^session}} =
             Conversations.fetch(repeated, handle.session_id)

    assert {:ok, task} = Tasks.fetch(repeated.agent_connection.tasks, session)
    assert Tasks.Entry.title(task) == "Write tests"
    assert repeated.shell_runtime.state.tab_bar == tabs
    assert repeated.workspace.windows == state.workspace.windows
  end
end
