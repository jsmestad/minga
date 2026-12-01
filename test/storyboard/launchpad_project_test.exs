defmodule Minga.Storyboard.LaunchpadProjectTest do
  # Opening a recent folder starts a real file discovery Port. The test also observes the application Project.
  use ExUnit.Case, async: false

  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session

  @moduletag :storyboard
  @moduletag timeout: 30_000

  test "opening a recent project from Home restores it without changing the application Project" do
    global = Process.whereis(Project)
    assert is_pid(global)
    global_root = Project.root(global)

    {:ok, entry} = Registry.fetch("start.empty")
    session = Session.start(entry.start)
    %{interaction: %{project_server: project}} = EditorCase.editor_state(session.ctx)
    assert is_pid(project) and project != global
    assert Project.root(project) == nil

    session = Session.press(session, "1")
    assert {:ok, %{path: expected}} = Root.directory(session.root)
    assert Project.root(project) == expected
    assert Project.root(global) == global_root
    assert Session.file_open?(session)
  end
end
