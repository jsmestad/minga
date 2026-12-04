defmodule MingaAgent.Session.TaskTurnTest do
  use ExUnit.Case, async: true

  alias Minga.Test.ScriptedProvider
  alias MingaAgent.{Event, ProjectView, Session, WorkingFolder}

  @moduletag :tmp_dir

  test "the admitted request settles before a queued follow-up begins", %{tmp_dir: path} do
    first = [start(), delta("Original turn"), :wait_for_continue, finish()]
    next = [start(), delta("Later turn"), finish()]
    {session, launch} = start_session(path, [first, next])
    request = Session.request_task_prompt(session, "First goal for note.txt", "handle", launch)
    assert {:reply, :ok} = :gen_server.receive_response(request, 5_000)
    assert_receive {:task_turn_accepted, ^session, "handle", id}, 5_000
    assert_receive {:scripted_provider_prompt, provider, "First goal for note.txt"}, 5_000
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "Other goal for note.txt")
    ScriptedProvider.continue(provider)

    assert_receive {:task_turn_completed, ^session, "handle", ^id,
                    {:done, "Original turn", [], %{passed: 0, failed: 0, observations: []}, false}},
                   5_000

    assert_receive {:scripted_provider_prompt, ^provider, "Other goal for note.txt"}, 5_000
  end

  test "stopping the exact admitted turn keeps its receipt stopped", %{tmp_dir: path} do
    {session, launch} = start_session(path, [[start(), :wait_for_abort]])
    request = Session.request_task_prompt(session, "Edit note.txt", "handle", launch)
    assert {:reply, :ok} = :gen_server.receive_response(request, 5_000)
    assert_receive {:task_turn_accepted, ^session, "handle", id}, 5_000
    assert :ok = Session.stop_turn(session, {Session.session_id(session), id})

    assert_receive {:task_turn_completed, ^session, "handle", ^id,
                    {:stopped, "The task was stopped.", false}},
                   5_000
  end

  @tag capture_log: true
  test "a provider that exits after accepting the request leaves a failed receipt", %{
    tmp_dir: path
  } do
    {session, launch} = start_session(path, [[start(), :wait_for_continue, :crash]])
    request = Session.request_task_prompt(session, "Edit note.txt", "handle", launch)
    assert {:reply, :ok} = :gen_server.receive_response(request, 5_000)
    assert_receive {:task_turn_accepted, ^session, "handle", id}, 5_000
    assert_receive {:scripted_provider_prompt, provider, "Edit note.txt"}, 5_000
    ScriptedProvider.continue(provider)

    assert_receive {:task_turn_completed, ^session, "handle", ^id,
                    {:failed, "Agent provider crashed", false}},
                   5_000
  end

  test "replacing the conversation retires its admitted receipt without waiting for another turn",
       %{tmp_dir: path} do
    {session, launch} = start_session(path, [[start(), :wait_for_continue]])
    request = Session.request_task_prompt(session, "Read note.txt", "handle", launch)
    assert {:reply, :ok} = :gen_server.receive_response(request, 5_000)
    assert_receive {:task_turn_accepted, ^session, "handle", id}, 5_000

    assert :ok = Session.new_session(session)

    assert_receive {:task_turn_completed, ^session, "handle", ^id,
                    {:stopped, "The conversation was replaced.", false}},
                   5_000
  end

  test "a different checkout cannot send to an otherwise ready session", %{tmp_dir: path} do
    original = Path.join(path, "original")
    other = Path.join(path, "other")
    File.mkdir!(original)
    File.mkdir!(other)
    File.write!(Path.join(other, "mix.exs"), "")
    {session, _launch} = start_session(original, [[start(), finish()]])
    wrong_launch = other |> WorkingFolder.at() |> WorkingFolder.pin_launch()

    request = Session.request_task_prompt(session, "Edit note.txt", "handle", wrong_launch)
    assert {:reply, {:error, :project_mismatch}} = :gen_server.receive_response(request, 5_000)
  end

  defp start_session(path, scripts) do
    File.write!(Path.join(path, "mix.exs"), "")
    {:ok, root} = Minga.Project.Root.canonical_path(path)
    launch = root |> WorkingFolder.at() |> WorkingFolder.pin_launch()
    {:ok, view} = ProjectView.direct(root, launch_folder: launch)
    folder = WorkingFolder.at(root)

    provider_opts =
      [project_view: view, working_folder: folder, project_root: root] ++
        ScriptedProvider.scripts(scripts)

    session =
      start_supervised!(
        {Session,
         provider: ScriptedProvider,
         provider_opts: provider_opts,
         persist?: false,
         hooks_enabled?: false,
         session_start_hook_enabled?: false,
         recover_interrupted_work?: false}
      )

    Session.editor_snapshot(session)
    {session, launch}
  end

  defp start, do: {:event, %Event.AgentStart{}}
  defp delta(text), do: {:event, %Event.TextDelta{delta: text}}
  defp finish, do: {:event, %Event.AgentEnd{}}
end
