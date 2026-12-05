defmodule MingaEditor.Integration.PickerOriginTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.Project.SlowFileFind
  alias MingaEditor.Target

  @tag :tmp_dir
  test "clicking outside the buffer picker cancels its live preview before the next edit", %{
    tmp_dir: dir
  } do
    preview_path = Path.join(dir, "preview.txt")
    origin_path = Path.join(dir, "origin.txt")
    File.write!(preview_path, "preview")
    File.write!(origin_path, "origin\nsecond")
    ctx = start_editor("preview", file_path: preview_path)

    send_keys_sync(ctx, ":e #{origin_path}<CR>G0")
    origin = active_window_buffer(ctx)

    state = send_keys_sync(ctx, "<Space>bBpreview")
    assert active_window_buffer(ctx) == ctx.buffer
    {:picker, %{picker_ui: picker}} = state.shell_runtime.state.modal

    send_gui_action(ctx, %Target{
      surface: :picker,
      intent: :dismiss,
      generation: picker.activation_offer.generation,
      item_id: ""
    })

    send_keys_sync(ctx, "i!<Esc>")
    assert Buffer.content(origin) == "origin\n!second"
    assert Buffer.content(ctx.buffer) == "preview"
  end

  @tag :tmp_dir
  test "cancelling after switching a recent-file preview to commands restores its original file",
       %{
         tmp_dir: dir
       } do
    preview_path = Path.join(dir, "preview.txt")
    origin_path = Path.join(dir, "origin.txt")
    File.write!(preview_path, "preview")
    File.write!(origin_path, "origin\nsecond")

    events = :"picker_origin_events_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: events})

    project =
      start_supervised!(
        {Project,
         name: nil,
         subscribe: false,
         command_frecency: %{},
         file_find_module: SlowFileFind,
         events_registry: events}
      )

    {:ok, root} = Root.directory(dir)
    assert {:ok, _} = Project.activate(project, root)

    ctx =
      start_editor("origin\nsecond",
        file_path: origin_path,
        project_root: dir,
        project_server: project,
        events_registry: events
      )

    :ok = Project.record_file(project, preview_path)
    :ok = Project.record_file(project, origin_path)

    send_keys_sync(ctx, "G0<Space>pr<C-j>")
    preview = active_window_buffer(ctx)
    assert Buffer.file_path(preview) == preview_path

    state = send_keys_sync(ctx, ">")
    {:picker, %{picker_ui: picker}} = state.shell_runtime.state.modal
    assert picker.source == MingaEditor.UI.Picker.CommandSource

    send_gui_action(ctx, %Target{
      surface: :picker,
      intent: :dismiss,
      generation: picker.activation_offer.generation,
      item_id: ""
    })

    send_keys_sync(ctx, "i!<Esc>")
    assert Buffer.content(ctx.buffer) == "origin\n!second"
    assert Buffer.content(preview) == "preview"
  end

  test "cancelling a picker returns to its opening pane without moving another pane's cursor" do
    ctx = start_editor("first\nsecond\nthird")
    split = send_keys_sync(ctx, ":vsplit<CR>")
    %{active: origin, map: panes} = split.workspace.windows
    [other] = Map.keys(panes) -- [origin]

    focus(ctx, other)
    send_keys_sync(ctx, "G0")
    focus(ctx, origin)
    send_keys_sync(ctx, "gg<Space>bB")

    focus(ctx, other)
    assert buffer_cursor(ctx) == {2, 0}
    send_keys_sync(ctx, "<Esc>")
    send_keys_sync(ctx, "i!<Esc>")
    assert Buffer.content(ctx.buffer) == "!first\nsecond\nthird"
    assert editor_state(ctx).workspace.windows.active == origin

    focus(ctx, other)
    assert buffer_cursor(ctx) == {2, 0}
  end

  @tag :tmp_dir
  test "retiring the opening buffer while the picker is active does not move the replacement cursor",
       %{
         tmp_dir: dir
       } do
    preview_path = Path.join(dir, "preview.txt")
    origin_path = Path.join(dir, "origin.txt")
    File.write!(preview_path, "preview\nsecond")
    File.write!(origin_path, "origin")
    ctx = start_editor("preview\nsecond", file_path: preview_path)
    send_keys_sync(ctx, "G0")
    send_keys_sync(ctx, ":e #{origin_path}<CR>")
    origin = active_window_buffer(ctx)

    send_keys_sync(ctx, "<Space>bBpreview")
    assert active_window_buffer(ctx) == ctx.buffer

    assert {:ok, ^origin_path} = Buffer.close_if_clean(origin)

    state =
      wait_until(ctx, fn state ->
        origin not in state.workspace.buffers.list
      end)

    assert {:picker, _} = state.shell_runtime.state.modal
    send_keys_sync(ctx, "<Esc>i!<Esc>")
    assert Buffer.content(ctx.buffer) == "preview\n!second"
  end

  @tag :tmp_dir
  test "retiring an earlier buffer while the picker is active does not change its origin", %{
    tmp_dir: dir
  } do
    retired_path = Path.join(dir, "retired.txt")
    preview_path = Path.join(dir, "preview.txt")
    origin_path = Path.join(dir, "origin.txt")
    File.write!(retired_path, "retired")
    File.write!(preview_path, "preview")
    File.write!(origin_path, "origin\nsecond")
    ctx = start_editor("retired", file_path: retired_path)
    send_keys_sync(ctx, ":e #{preview_path}<CR>")
    preview = active_window_buffer(ctx)
    send_keys_sync(ctx, ":e #{origin_path}<CR>G0")
    origin = active_window_buffer(ctx)

    send_keys_sync(ctx, "<Space>bBpreview")
    assert active_window_buffer(ctx) == preview
    assert {:ok, ^retired_path} = Buffer.close_if_clean(ctx.buffer)

    state =
      wait_until(ctx, fn state ->
        ctx.buffer not in state.workspace.buffers.list
      end)

    assert {:picker, _} = state.shell_runtime.state.modal
    send_keys_sync(ctx, "<Esc>i!<Esc>")
    assert Buffer.content(origin) == "origin\n!second"
    assert Buffer.content(preview) == "preview"
  end

  defp focus(ctx, id) do
    pane = editor_state(ctx).workspace.windows.map[id]
    send_gui_action(ctx, {:focus_window, id, pane.accessibility_generation})
  end
end
