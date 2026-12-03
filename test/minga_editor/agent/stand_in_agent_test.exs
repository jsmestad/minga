defmodule MingaEditor.Agent.StandInAgentTest do
  @moduledoc """
  The scripted stand-in agent that `scripts/minga-drive` gives driven instances replies and edits a project file through the real tool path: the edit waits for approval, lands in the file, and is Minga's change to review (#4743).
  """

  # The stand-in's route reads its script from the process registered as `MingaAgent.ProviderPacks.StandIn`,
  # one name per VM, so this file cannot run beside another that starts it.
  use Minga.Test.EditorCase, async: false

  alias Minga.Config.Options
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ProviderPacks.StandIn
  alias MingaAgent.Session
  alias MingaEditor.Shell.Runtime

  @moduletag :tmp_dir
  @event_timeout 10_000

  setup_all do
    # A Native session waits for the model catalog before it starts; load it up front.
    assert [_ | _] = LLMDB.models()
    :ok
  end

  setup %{tmp_dir: dir} do
    suffix = System.unique_integer([:positive])
    registry = :"stand_in_agent_routes_#{suffix}"
    start_supervised!({InferenceRouteRegistry, name: registry})

    script = Path.join(dir, "agent.json")

    File.write!(
      script,
      JSON.encode!([
        %{
          "reply" => "Giving the notes a title.",
          "edits" => [
            %{
              "edit" => "notes.md",
              "old" => "TODO: fill in the title",
              "new" => "# Stand-in title"
            }
          ],
          "done" => "Titled the notes."
        }
      ])
    )

    env = %{
      "MINGA_DRIVER_SOCKET" => Path.join(dir, "driver.sock"),
      "MINGA_DRIVE_AGENT_SCRIPT" => script
    }

    start_supervised!({StandIn, env: env, enabled?: true, registry: registry})

    options = start_supervised!({Options, name: :"stand_in_agent_options_#{suffix}"})
    Options.set(options, :agent_model, StandIn.model_reference())
    Options.set(options, :auto_save_delay_ms, 0)

    path = Path.join(dir, "notes.md")
    File.write!(path, "TODO: fill in the title\n")

    ctx =
      start_editor("TODO: fill in the title\n",
        file_path: path,
        project_root: dir,
        options_server: options,
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: [
          mcp_enabled?: false,
          model_resolver_opts: [inference_routes: registry, models: [], providers: []],
          credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}]
        ]
      )

    %{ctx: ctx, path: path}
  end

  test "a prompt gets the scripted reply and the scripted edit, approved and attributed to Minga",
       %{
         ctx: ctx,
         path: path
       } do
    :ok =
      Minga.Buffer.replace_content(ctx.buffer, "TODO: fill in the title\nMy own edits\n", :user)

    assert File.read!(path) == "TODO: fill in the title\n"

    send_keys_sync(ctx, "<SPC>av")

    state =
      wait_until(ctx, &is_pid(Runtime.active_session(&1.shell_runtime)),
        max_attempts: 500,
        message: "the Agent session did not start"
      )

    session = Runtime.active_session(state.shell_runtime)
    Session.subscribe(session)

    send_keys_sync(ctx, "Title the notes<Esc><CR>")

    assert_receive {:agent_event, ^session, {:approval_pending, %{name: "edit_file"}}},
                   @event_timeout

    send_keys_sync(ctx, "<Esc>y")

    assert_receive {:agent_event, ^session, {:tool_waiting_for_save, _, "notes.md"}},
                   @event_timeout

    assert File.read!(path) == "TODO: fill in the title\n"
    assert Minga.Buffer.content(ctx.buffer) == "TODO: fill in the title\nMy own edits\n"
    assert :ok = Minga.Buffer.save(ctx.buffer)

    assert_receive {:agent_event, ^session, {:status_changed, :idle}}, @event_timeout

    texts = for {:assistant, text} <- Session.messages(session), do: text
    assert "Giving the notes a title." in texts
    assert "Titled the notes." in texts

    assert [{:tool_call, %{name: "edit_file", status: :complete}}] =
             for({:tool_call, %{name: "edit_file"}} = call <- Session.messages(session), do: call)

    assert File.read!(path) == "# Stand-in title\nMy own edits\n"
    assert Minga.Buffer.content(ctx.buffer) == "# Stand-in title\nMy own edits\n"
    assert [[{:minga, _task} | _]] = Minga.Buffer.line_authors(ctx.buffer, 0, 1)
  end

  test "denying the edit leaves both the file and the unsaved buffer alone", %{
    ctx: ctx,
    path: path
  } do
    :ok = Minga.Buffer.replace_content(ctx.buffer, "TODO: fill in the title\nMy draft\n", :user)
    send_keys_sync(ctx, "<SPC>av")
    state = wait_until(ctx, &is_pid(Runtime.active_session(&1.shell_runtime)), max_attempts: 500)
    session = Runtime.active_session(state.shell_runtime)
    Session.subscribe(session)
    send_keys_sync(ctx, "Title the notes<Esc><CR>")

    assert_receive {:agent_event, ^session, {:approval_pending, %{name: "edit_file"}}},
                   @event_timeout

    send_keys_sync(ctx, "<Esc>n")
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}, @event_timeout

    assert File.read!(path) == "TODO: fill in the title\n"
    assert Minga.Buffer.content(ctx.buffer) == "TODO: fill in the title\nMy draft\n"
    assert Minga.Buffer.dirty?(ctx.buffer)
  end
end
