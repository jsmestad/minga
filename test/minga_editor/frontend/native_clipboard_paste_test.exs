defmodule MingaEditor.Frontend.NativeClipboardPasteTest do
  use Minga.Test.EditorCase, async: true

  import Hammox

  alias Minga.Buffer
  alias Minga.Clipboard
  alias Minga.Protocol.Opcodes
  alias Minga.Test.HeadlessPort
  alias MingaEditor.Agent.{PromptBuffer, UIState}
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Shell.Traditional.Workflow

  setup :verify_on_exit!

  setup do
    %{clipboard: Minga.Test.ClipboardFixture.start!()}
  end

  test "native paste uses a pending copy without waiting for its physical write", %{
    clipboard: clipboard
  } do
    test_pid = self()

    stub(Minga.Clipboard.Mock, :write, fn text ->
      send(test_pid, {:write_started, self(), text})

      receive do
        :release -> :ok
      end
    end)

    ctx = start_editor("", clipboard_server: clipboard)
    assert :ok = Clipboard.write_async("LATEST", clipboard)
    assert_receive {:write_started, worker, "LATEST"}
    ref = barrier(ctx, 201, fn -> paste(ctx) end)
    assert {:ok, %{input_seq: 201}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "LATEST"
    send(worker, :release)
  end

  test "held read, typed key, second paste and barrier are handled in input order", %{
    clipboard: clipboard
  } do
    hold_reads()
    ctx = start_editor("", clipboard_server: clipboard)
    send_key_sync(ctx, ?i)

    paste(ctx)
    assert_receive {:read_started, first}

    ref =
      barrier(ctx, 202, fn ->
        send(ctx.editor, {:minga_input, {:key_press, ?x, 0, 101}})
        paste(ctx)
      end)

    editor_state(ctx)
    assert buffer_content(ctx) == ""

    send(first, {:release, "FIRST"})
    assert_receive {:read_started, second}
    assert buffer_content(ctx) == "FIRSTx"
    refute_received {:frame_ready, ^ref, _snapshot}

    send(second, {:release, "SECOND"})
    assert {:ok, %{input_seq: 202, grid: grid}} = HeadlessPort.collect_frame(ref)
    assert Enum.any?(grid, fn row -> Enum.map_join(row, & &1.char) =~ "FIRSTxSECOND" end)
    assert buffer_content(ctx) == "FIRSTxSECOND"
  end

  test "a click queued before resize uses the original split geometry", %{clipboard: clipboard} do
    hold_reads()
    ctx = start_editor("first\nsecond", clipboard_server: clipboard, width: 80, height: 24)
    assert :ok = GenServer.call(ctx.editor, {:api_execute_command, :split_vertical})
    state = editor_state(ctx)

    {right, %{content: {row, col, _width, _height}}} =
      Enum.max_by(MingaEditor.Layout.get(state).window_layouts, fn {_id,
                                                                    %{content: {_, col, _, _}}} ->
        col
      end)

    paste(ctx)
    assert_receive {:read_started, worker}

    ref =
      barrier(ctx, 209, fn ->
        send(ctx.editor, {:minga_input, {:mouse_event, row, col + 2, :left, 0, :press, 1}})
        send(ctx.editor, {:minga_input, {:mouse_event, row, col + 2, :left, 0, :release, 1}})
        HeadlessPort.resize(ctx.port, 160, 24)
        send(ctx.editor, {:minga_input, {:resize, 160, 24}})
      end)

    send(worker, {:release, ""})
    assert {:ok, %{input_seq: 209}} = HeadlessPort.collect_frame(ref)
    assert active_window_id(ctx) == right
  end

  test "a deferred semantic click survives a later presentation retirement when paste fails", %{
    clipboard: clipboard
  } do
    hold_reads()
    ctx = start_editor("abcdef", clipboard_server: clipboard, editing_model: :cua)
    window_id = active_window_id(ctx)

    %{text_presentation_id: presentation, rows: [%{row_id: row_id} | _]} =
      HeadlessPort.window(ctx.port, window_id)

    # The headless frontend commits local geometry rather than sending frame
    # acknowledgements. Retain its actual rendered presentation using the
    # same lease admission that the native frame acknowledgement performs.
    renderer = editor_state(ctx).render.renderer

    :sys.replace_state(renderer, fn state ->
      rendered = state.resident_windows[window_id].render_cache.text_presentation
      assert rendered.presentation_id == presentation

      leases =
        MingaEditor.Renderer.TextPresentations.acknowledge(state.text_presentations, [rendered])

      %{state | text_presentations: leases}
    end)

    send(ctx.editor, {:minga_input, {:text_presentation_state, window_id, presentation, :active}})
    editor_state(ctx)

    event =
      MingaEditor.Mouse.TextEvent.new(%{
        window_id: window_id,
        presentation_id: presentation,
        row_index: 0,
        row_id: row_id,
        utf16_offset: 4,
        button: :left,
        mods: 0,
        event_type: :press,
        click_count: 1,
        scroll_x: 0,
        scroll_y: 0
      })

    reader = MingaEditor.Renderer.Server.text_interaction_reader(renderer)

    assert {:ok, %{byte: 4}} =
             MingaEditor.Renderer.TextInteractionIndex.Reader.resolve(reader, event)

    paste(ctx)
    assert_receive {:read_started, worker}

    ref =
      barrier(ctx, 210, fn ->
        send(ctx.editor, {:minga_input, {:editor_text_event, event}})
        send(ctx.editor, {:minga_input, {:editor_text_event, %{event | event_type: :release}}})

        send(
          ctx.editor,
          {:minga_input, {:text_presentation_state, window_id, presentation, :discarded}}
        )

        send(ctx.editor, {:minga_input, {:key_press, ?x, 0, 101}})
      end)

    send(worker, {:release, nil})
    assert {:ok, %{input_seq: 210}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "abcdxef"
  end

  test "copy path from the displayed Git Status row becomes the newest value", %{
    clipboard: clipboard
  } do
    test_pid = self()

    stub(Minga.Clipboard.Mock, :write, fn text ->
      send(test_pid, {:write_started, self(), text})

      receive do
        :release -> :ok
      end
    end)

    ctx = start_editor("", clipboard_server: clipboard)
    path = "nested/file:copy.txt"
    entry = %Minga.Git.StatusEntry{path: path, status: :modified, staged: false}
    panel = MingaEditor.GitStatus.Panel.new(%{git_root: File.cwd!(), entries: [entry]})

    :sys.replace_state(ctx.editor, fn state ->
      MingaEditor.Shell.Traditional.SidebarWorkflow.replace_git_status(state, panel)
    end)

    installed = MingaEditor.Shell.Traditional.SidebarWorkflow.git_status_panel(editor_state(ctx))
    panel_id = installed.id

    assert :ok = Clipboard.write_async("OLDER", clipboard)
    assert_receive {:write_started, older, "OLDER"}

    # This stale panel ID must not overwrite the current copy.
    command(ctx, "copy_git_path:#{panel_id + 1}:1:#{path}")
    editor_state(ctx)
    assert Clipboard.read(clipboard) == "OLDER"

    ref =
      barrier(ctx, 211, fn ->
        command(ctx, "copy_git_path:#{panel_id}:1:#{path}")
        paste(ctx)
      end)

    assert {:ok, %{input_seq: 211}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == path
    send(older, :release)
    assert_receive {:write_started, latest, ^path}
    send(latest, :release)
  end

  test "a dead read worker releases later input", %{clipboard: clipboard} do
    hold_reads()
    ctx = start_editor("", clipboard_server: clipboard)
    send_key_sync(ctx, ?i)
    paste(ctx)
    assert_receive {:read_started, worker}
    ref = barrier(ctx, 203, fn -> send(ctx.editor, {:minga_input, {:key_press, ?x, 0, 101}}) end)
    Process.exit(worker, :kill)
    assert {:ok, %{input_seq: 203}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "x"
  end

  test "a timed out read releases later input and its late text cannot paste", %{
    clipboard: clipboard
  } do
    hold_reads()
    ctx = start_editor("", clipboard_server: clipboard)
    send_key_sync(ctx, ?i)
    paste(ctx)
    assert_receive {:read_started, worker}
    ref = barrier(ctx, 204, fn -> send(ctx.editor, {:minga_input, {:key_press, ?x, 0, 101}}) end)
    # Deliver the current deadline rather than waiting for wall-clock time.
    request = editor_state(ctx).interaction.clipboard_paste.request
    send(ctx.editor, {:clipboard_paste_timeout, request})
    assert {:ok, %{input_seq: 204}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "x"

    monitor = Process.monitor(worker)
    send(worker, {:release, "LATE"})
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    ref = barrier(ctx, 205, fn -> send(ctx.editor, {:minga_input, {:key_press, ?y, 0, 102}}) end)
    assert {:ok, %{input_seq: 205}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "xy"
  end

  test "a reopened project prompt rejects the earlier pending paste", %{clipboard: clipboard} do
    hold_reads()
    ctx = start_editor("ordinary document", clipboard_server: clipboard)
    assert :ok = GenServer.call(ctx.editor, {:api_execute_command, :project_add})
    paste(ctx)
    assert_receive {:read_started, worker}

    assert :ok = GenServer.call(ctx.editor, {:api_execute_command, :project_add})
    {:prompt, %{prompt_ui: current}} = editor_state(ctx).shell_runtime.state.modal

    ref = barrier(ctx, 212, fn -> send(ctx.editor, {:minga_input, {:key_press, ?x, 0, 212}}) end)
    send(worker, {:release, "from-first-prompt"})
    assert {:ok, %{input_seq: 212}} = HeadlessPort.collect_frame(ref)

    {:prompt, %{prompt_ui: after_paste}} = editor_state(ctx).shell_runtime.state.modal
    assert after_paste.generation == current.generation
    assert after_paste.text == "x"
  end

  test "a pending paste remains valid for the unchanged project prompt", %{clipboard: clipboard} do
    hold_reads()
    ctx = start_editor("ordinary document", clipboard_server: clipboard)
    assert :ok = GenServer.call(ctx.editor, {:api_execute_command, :project_add})
    paste(ctx)
    assert_receive {:read_started, worker}
    {:prompt, %{prompt_ui: current}} = editor_state(ctx).shell_runtime.state.modal

    ref = barrier(ctx, 213, fn -> :ok end)
    send(worker, {:release, "from-same-prompt"})
    assert {:ok, %{input_seq: 213}} = HeadlessPort.collect_frame(ref)

    {:prompt, %{prompt_ui: after_paste}} = editor_state(ctx).shell_runtime.state.modal
    assert after_paste.generation == current.generation
    assert after_paste.text == current.text <> "from-same-prompt"
  end

  test "a focus change while reading drops the stale paste but not later keys", %{
    clipboard: clipboard
  } do
    hold_reads()
    ctx = start_editor("original", clipboard_server: clipboard, editing_model: :cua)
    paste(ctx)
    assert_receive {:read_started, worker}

    assert :ok = GenServer.call(ctx.editor, {:api_execute_command, :new_buffer})
    target = active_buffer(ctx)
    refute target == ctx.buffer
    ref = barrier(ctx, 206, fn -> send(ctx.editor, {:minga_input, {:key_press, ?x, 0, 101}}) end)
    send(worker, {:release, "STALE"})
    assert {:ok, %{input_seq: 206}} = HeadlessPort.collect_frame(ref)
    assert Buffer.content(ctx.buffer) == "original"
    assert Buffer.content(target) == "x"
  end

  test "native paste cannot edit the document while Tasks has focus", %{clipboard: clipboard} do
    stub(Minga.Clipboard.Mock, :read, fn -> "α\nβ" end)
    ctx = start_editor("document", clipboard_server: clipboard)
    send_keys_sync(ctx, " aa")
    assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :tasks

    ref = barrier(ctx, 214, fn -> paste(ctx) end)
    assert {:ok, %{input_seq: 214}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "document"
    refute Buffer.dirty?(ctx.buffer)
  end

  for {keys, surface} <- [{" bm", :output}, {" cx", :diagnostics}] do
    test "native Select All and paste under #{surface} leave the underlying file alone", %{
      clipboard: clipboard
    } do
      stub(Minga.Clipboard.Mock, :read, fn -> "replacement" end)
      ctx = start_editor("first\nsecond", clipboard_server: clipboard)
      send_keys_sync(ctx, "l" <> unquote(keys))
      assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == unquote(surface)
      cursor = buffer_cursor(ctx)

      ref =
        barrier(ctx, 217, fn ->
          command(ctx, "select_all")
          paste(ctx)
        end)

      assert {:ok, %{input_seq: 217}} = HeadlessPort.collect_frame(ref)
      assert buffer_content(ctx) == "first\nsecond"
      assert buffer_cursor(ctx) == cursor
      assert editor_mode(ctx) == :normal
      refute Buffer.dirty?(ctx.buffer)
    end
  end

  test "native Select All and paste in Tasks leave the underlying file alone", %{
    clipboard: clipboard
  } do
    stub(Minga.Clipboard.Mock, :read, fn -> "α\nβ" end)
    ctx = start_editor("first\nsecond", clipboard_server: clipboard)
    send_keys_sync(ctx, "l aa")
    assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :tasks
    cursor = buffer_cursor(ctx)

    ref =
      barrier(ctx, 215, fn ->
        command(ctx, "select_all")
        paste(ctx)
      end)

    assert {:ok, %{input_seq: 215}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "first\nsecond"
    refute Buffer.dirty?(ctx.buffer)
    assert buffer_cursor(ctx) == cursor
    assert editor_mode(ctx) == :normal
    assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :tasks

    send_key_sync(ctx, 7)
    assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :editor

    ref =
      barrier(ctx, 216, fn ->
        command(ctx, "select_all")
        paste(ctx)
      end)

    assert {:ok, %{input_seq: 216}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "α\nβ"
  end

  test "native paste routes to the command line and not the document", %{clipboard: clipboard} do
    stub(Minga.Clipboard.Mock, :read, fn -> "echo hello" end)
    ctx = start_editor("document", clipboard_server: clipboard)
    send_key_sync(ctx, ?:)
    ref = barrier(ctx, 207, fn -> paste(ctx) end)
    assert {:ok, %{input_seq: 207}} = HeadlessPort.collect_frame(ref)
    assert minibuffer(ctx) =~ ":echo hello"
    assert buffer_content(ctx) == "document"
  end

  test "native paste routes to the focused agent composer and not the document", %{
    clipboard: clipboard
  } do
    stub(Minga.Clipboard.Mock, :read, fn -> "draft text" end)
    ctx = start_editor("document", clipboard_server: clipboard)

    :sys.replace_state(ctx.editor, fn state ->
      agent_ui =
        state.workspace.agent_ui |> PromptBuffer.set_input_focused(true) |> UIState.toggle()

      Workflow.install_agent_ui(state, agent_ui)
    end)

    ref = barrier(ctx, 208, fn -> paste(ctx) end)
    assert {:ok, %{input_seq: 208}} = HeadlessPort.collect_frame(ref)
    assert PromptBuffer.input_text(editor_state(ctx).workspace.agent_ui) == "draft text"
    assert buffer_content(ctx) == "document"
  end

  defp hold_reads do
    test_pid = self()

    stub(Minga.Clipboard.Mock, :read, fn ->
      send(test_pid, {:read_started, self()})

      receive do
        {:release, text} -> text
      end
    end)
  end

  defp paste(ctx), do: command(ctx, "paste_system_clipboard")

  defp command(ctx, name) do
    payload =
      <<Opcodes.gui_action(), Opcodes.gui_action_execute_command(), byte_size(name)::16,
        name::binary>>

    assert {:ok, event} = Protocol.decode_event(payload)
    send(ctx.editor, {:minga_input, event})
  end

  defp barrier(ctx, sequence, events) do
    ref = HeadlessPort.prepare_await(ctx.port, sequence)
    events.()
    send(ctx.editor, {:minga_input, {:input_barrier, sequence}})
    ref
  end
end
