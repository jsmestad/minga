defmodule MingaEditor.Journeys.AgentOpenTest do
  @moduledoc """
  Exercises real key dispatch through the committed semantic Agent chat frame.

  The test provider and shared warm model catalog do not exercise the first-open freeze in #3610. The shipping-app journey in #3644 owns that check.

  These journeys assert the first frame a timely Agent tab arrival commits. The production arrival budget (250 ms) is wall-clock time that a loaded CI runner can spend before the destination Session answers; the Editor then correctly commits an Unavailable frame first. `MingaEditor.Agent.ConcurrentSessionsTest` covers that timeout path. The Editors here use a generous budget so "timely" does not depend on runner load.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Config.Options
  alias Minga.Distribution.Events.NodeDisconnectedEvent
  alias Minga.Test.HeadlessPort
  alias Minga.Test.StubServer
  alias MingaAgent.Session
  alias MingaAgent.Subagent.Handle
  alias MingaAgent.ToolApproval.{Preview, Public, Target}
  alias MingaEditor.Agent.QueueSurface
  alias MingaEditor.FocusOwner
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.Shell.Traditional
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.InlineAsk

  @moduletag :tmp_dir
  @capabilities %Capabilities{frontend_type: :native_gui, semantic_ui: true}

  @arrival_budget_ms 4_000

  defp open_editor(dir) do
    path = Path.join(dir, "journey.txt")
    contents = "A file open before Agent starts"
    File.write!(path, contents)
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))

    start_editor(contents,
      file_path: path,
      project_root: dir,
      shell: :traditional,
      capabilities: @capabilities,
      options_server: options,
      agent_provider_module: Minga.Test.StubProvider,
      agent_arrival_budget_ms: @arrival_budget_ms
    )
  end

  test "the final key of SPC a v commits a focused Insert composer", %{tmp_dir: dir} do
    ctx = open_editor(dir)
    refute match?(%{visible?: true}, agent_chat(ctx))

    assert %{
             visible?: true,
             lifecycle: :starting,
             prompt: "",
             prompt_vim_mode: 1,
             input_focused?: true
           } = frame_after_open(ctx, "<SPC>a", "v")

    assert %{visible?: true, lifecycle: :conversation, prompt: "", prompt_vim_mode: 1} =
             await_conversation(ctx, prompt: "")
  end

  test "submitting the New task goal opens the named conversation beside source", %{tmp_dir: dir} do
    ctx = open_editor(dir)

    assert %{visible?: true, lifecycle: :starting} =
             frame_after_open(ctx, "<SPC>anRead README", <<13>>)

    assert %{visible?: true, lifecycle: :conversation, title: "Read README"} =
             await_conversation(ctx, title: "Read README")
  end

  test "keys typed before the open edit the file and keys after it fill the starting draft", %{
    tmp_dir: dir
  } do
    ctx = open_editor(dir)
    send_keys_async(ctx, "x<SPC>avearly draft")

    assert %{visible?: true, prompt: "early draft"} =
             await_conversation(ctx, prompt: "early draft")

    assert Buffer.content(ctx.buffer) == " file open before Agent starts"
  end

  test "keyboard and semantic command reopen the existing draft", %{tmp_dir: dir} do
    ctx = open_editor(dir)
    send_keys_async(ctx, "<SPC>avunfinished<Esc>")

    assert %{visible?: true, prompt: "unfinished"} =
             await_conversation(ctx, prompt: "unfinished")

    send_keys_sync(ctx, "<Esc>q")
    refute Conversations.focused_id(editor_state(ctx))

    send_keys_sync(ctx, "<SPC>av")

    assert %{visible?: true, prompt: "unfinished"} =
             await_conversation(ctx, prompt: "unfinished")

    send_keys_sync(ctx, "<Esc><Esc>q")
    refute Conversations.focused_id(editor_state(ctx))

    send_gui_action(ctx, {:execute_command, "toggle_agent_split"})

    assert %{visible?: true, prompt: "unfinished"} =
             await_conversation(ctx, prompt: "unfinished")
  end

  test "Sessions opens the selected live conversation and its exact draft", %{tmp_dir: dir} do
    ctx = open_editor(dir)
    send_keys_sync(ctx, "<SPC>anAlpha goal<CR>")
    await_conversation(ctx, title: "Alpha goal")
    send_keys_sync(ctx, "iarrival draft<Esc>")
    assert %{prompt: "arrival draft"} = await_conversation(ctx, prompt: "arrival draft")
    alpha = editor_state(ctx)
    record = Conversations.focused_id(alpha)
    session = Conversations.session(alpha)

    send_keys_sync(ctx, "<Esc>q<SPC>anBeta goal<CR>")
    await_conversation(ctx, title: "Beta goal")
    send_keys_sync(ctx, "isecond draft<Esc>")

    assert %{visible?: true, lifecycle: :conversation, prompt: "second draft"} =
             await_conversation(ctx, prompt: "second draft")

    send_gui_action(ctx, {:execute_command, "agent_session_switcher"})
    offer = modal_picker!(ctx).picker_ui.activation_offer

    {id, _, _} =
      Enum.find(offer.items, fn {_id, _index, item} ->
        match?({^record, {:live, ^session}}, item.id)
      end)

    send_gui_action(ctx, %MingaEditor.Target{
      surface: :picker,
      intent: :activate_item,
      generation: offer.generation,
      item_id: <<id::32>>
    })

    refute picker_open?(ctx)

    assert %{visible?: true, lifecycle: :conversation, prompt: "arrival draft"} =
             await_conversation(ctx, prompt: "arrival draft")
  end

  test "selecting a background sub-agent opens its conversation", %{tmp_dir: dir} do
    ctx = open_editor(dir)
    handle = announce_background_session(ctx)
    refute match?(%{visible?: true}, agent_chat(ctx))

    send_keys_sync(ctx, "<SPC>aa<CR>")
    assert Conversations.focused_id(editor_state(ctx)) == handle.session_id

    assert %{visible?: true, lifecycle: :conversation, prompt: ""} =
             await_conversation(ctx, prompt: "")
  end

  test "an authenticated remote arrival does not revive from queued events after disconnect", %{
    tmp_dir: dir
  } do
    ctx = open_editor(dir)

    assert {:ok, %{session_id: record, pid: session, token: token}} =
             MingaAgent.RemoteAPI.start_session(
               provider: Minga.Test.StubProvider,
               session_store_dir: dir
             )

    on_exit(fn -> MingaAgent.SessionManager.stop_session(record) end)

    connect =
      {:connect_remote_session,
       %{server_name: "Journey host", session_id: record, pid: session, token: token}}

    assert :ok = GenServer.call(ctx.editor, {:api_execute_command, connect})
    assert %{visible?: true, lifecycle: :conversation} = await_conversation(ctx, [])
    %{pid: endpoint} = SessionClient.driver(editor_state(ctx), session)
    send_keys_sync(ctx, "iRemote draft<Esc>")

    assert %{visible?: true, lifecycle: :conversation, prompt: "Remote draft"} =
             await_conversation(ctx, prompt: "Remote draft")

    send_keys_sync(ctx, "<SPC>aqq")
    state = editor_state(ctx)
    assert FocusOwner.derive(state).surface == :queue
    assert QueueSurface.visible?(state.workspace.agent_ui.queue)

    target = Target.new(record, "request-1", "approval-1")
    approval = Public.new(target, "shell", %{}, Preview.new(:command, "Check", ["pwd"]))
    send(ctx.editor, {:remote_agent_event, endpoint, session, {:approval_pending, approval}})
    agent = Traditional.State.agent(editor_state(ctx).shell_runtime.state)
    refute is_nil(agent.pending_approval)

    disconnect = %NodeDisconnectedEvent{
      server_name: "Journey host",
      node: node(),
      reason: :connection_lost,
      disconnected_at: DateTime.utc_now()
    }

    %{connection: connection} = Session.editor_snapshot(session)
    send(ctx.editor, {:minga_event, :node_disconnected, disconnect})
    send(ctx.editor, {:remote_agent_event, endpoint, session, {:connection_changed, connection}})
    send(ctx.editor, {:remote_agent_event, endpoint, session, {:approval_pending, approval}})
    send_keys_async(ctx, "i<Esc>A stays<Esc>")

    assert %{visible?: true, lifecycle: :unavailable, prompt: "Remote draft stays"} =
             agent_chat(ctx)

    state = editor_state(ctx)
    refute FocusOwner.derive(state).surface == :queue
    refute QueueSurface.visible?(state.workspace.agent_ui.queue)

    assert is_nil(Traditional.State.agent(state.shell_runtime.state).pending_approval)
  end

  test "promoting an answered Inline Ask opens its Agent composer", %{tmp_dir: dir} do
    ctx = open_editor(dir)
    send_gui_action(ctx, {:execute_command, "inline_ask"})

    :sys.replace_state(ctx.editor, fn state ->
      ask =
        Traditional.State.inline_asks(state.shell_runtime.state)
        |> Map.fetch!(ctx.buffer)
        |> InlineAsk.append_input("What is this file?")
        |> InlineAsk.thinking(self())
        |> InlineAsk.append_response("A journey fixture.")
        |> InlineAsk.answered()

      Traditional.Workflow.install_inline_ask(state, ask)
    end)

    send_keys_async(ctx, "\t")

    assert %{visible?: true, lifecycle: :conversation, prompt: ""} =
             await_conversation(ctx, prompt: "")

    send_keys_async(ctx, "iFollow-up draft<Esc>")
    assert %{visible?: true, prompt: "Follow-up draft"} = agent_chat(ctx)
  end

  # Returns the first committed frame correlated to the final key, not an unrelated redraw.
  defp frame_after_open(ctx, prefix, <<final_key>>) do
    send_keys_async(ctx, prefix)
    seq = System.unique_integer([:positive, :monotonic])
    frame = HeadlessPort.prepare_await(ctx.port, seq)
    send(ctx.editor, {:minga_input, {:key_press, final_key, 0, seq}})

    try do
      assert {:ok, %{agent_chat: chat}} = HeadlessPort.collect_frame(frame)
      chat
    after
      HeadlessPort.cancel_await(ctx.port, frame)
    end
  end

  # Match the requested draft only after the named conversation commits its session arrival.
  defp await_conversation(ctx, expected),
    do: await_conversation(ctx, expected, System.monotonic_time(:millisecond) + 5_000)

  defp await_conversation(ctx, expected, deadline) do
    ref = HeadlessPort.prepare_await(ctx.port)
    model = agent_chat(ctx)

    if conversation?(model, expected) do
      HeadlessPort.cancel_await(ctx.port, ref)
      model
    else
      timeout = max(deadline - System.monotonic_time(:millisecond), 0)

      case HeadlessPort.collect_frame(ref, timeout) do
        {:ok, _snapshot} ->
          await_conversation(ctx, expected, deadline)

        {:error, :timeout} ->
          HeadlessPort.cancel_await(ctx.port, ref)

          flunk(
            "No committed Agent conversation matching #{inspect(expected)}; last model: #{inspect(model)}"
          )
      end
    end
  end

  defp conversation?(%{visible?: true, lifecycle: :conversation} = model, expected),
    do: Enum.all?(expected, fn {key, value} -> Map.get(model, key) == value end)

  defp conversation?(_model, _expected), do: false

  defp announce_background_session(ctx) do
    child =
      start_supervised!(
        {StubServer, messages: [{:user, "Inspect the file"}, {:assistant, "Child completed"}]}
      )

    handle = Handle.new(session_id: "journey-child", pid: child, task: "Inspect the file")
    send(ctx.editor, {:minga_event, :background_subagent_started, handle})
    _ = editor_state(ctx)
    handle
  end
end
