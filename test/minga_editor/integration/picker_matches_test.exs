defmodule MingaEditor.Integration.PickerMatchesTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.LSP.SyncServer
  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.Project.SlowFileFind
  alias Minga.Session.Swap
  alias MingaEditor.Mouse
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.Quickfix
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.Shell.Traditional.{ActMenu, ActMenuWorkflow}
  alias MingaEditor.State.Picker.ActivationOffer
  alias MingaEditor.UI.Picker

  @moduletag :tmp_dir

  test "the export includes every match and Visual g. operates only on the chosen rows", %{
    tmp_dir: dir
  } do
    matches = for i <- 101..320, do: "retry_#{i}.txt"
    ctx = start_project(dir, ["unrelated.txt" | matches])

    send_keys_sync(ctx, "<Space><Space>retry")
    wait_for_matches(ctx, 220)
    send_keys_sync(ctx, "<C-.>")
    assert menu(ctx).rows |> Enum.any?(&(&1.label == "Export 220 to a buffer"))
    send_keys_sync(ctx, "E")
    exported = await_buffer(ctx, "*file-list*")

    assert Buffer.read_only?(exported)
    assert actual = String.split(Buffer.content(exported), "\n")
    assert Enum.sort(actual) == matches

    send_keys_sync(ctx, "ggVjg.")
    assert menu(ctx).title == "Selection · 2 of 220 in *file-list*"
    send_keys_sync(ctx, "Q")
    quickfix = await_quickfix_drawer(ctx)
    assert quickfix_paths(quickfix) == Enum.map(Enum.take(actual, 2), &Path.join(dir, &1))
    assert quickfix.origin == "*file-list* selection"
    assert active_window_buffer(ctx) == exported

    send_keys_sync(ctx, "q")
    refute quickfix_drawer_focused?(ctx)
    assert active_window_buffer(ctx) == exported
  end

  test "Control-T pins the highlighted file in Find file", %{tmp_dir: dir} do
    ctx = start_project(dir, ["trial.txt", "unrelated.txt"])
    send_keys_sync(ctx, "<Space><Space>trial")
    wait_for_matches(ctx, 1)

    send_keys_sync(ctx, "<C-t>")

    assert notice_message(ctx) == "Pinned trial.txt: SPC 1"
    assert [pinned] = MingaEditor.State.Pins.paths(editor_state(ctx).pins)
    assert Path.basename(pinned) == "trial.txt"
  end

  test "clicking Quickfix in the picker menu sends file matches without opening them", %{
    tmp_dir: dir
  } do
    ctx = start_project(dir, ["trial.txt", "unrelated.txt"])
    send_keys_sync(ctx, "<Space><Space>trial")
    wait_for_matches(ctx, 1)
    send_keys_sync(ctx, "<C-.>")
    offer = menu(ctx)
    choice = Enum.find(offer.rows, &(&1.label == "Send matches to Quickfix"))
    send_gui_action(ctx, {:act_menu_action, offer.id, choice.id})

    quickfix = await_quickfix_drawer(ctx)
    assert quickfix_paths(quickfix) == [Path.join(dir, "trial.txt")]
    assert Quickfix.labels(quickfix) == {{"trial.txt:1", ""}}
  end

  test "Control-Q sends only current file matches and keeps them after closing the list", %{
    tmp_dir: dir
  } do
    names = ["retry_one.txt", "retry_two.txt"]
    ctx = start_project(dir, ["unrelated.txt" | names])
    paths = Enum.map(names, &Path.join(dir, &1))

    send_keys_sync(ctx, "<Space><Space>retry")
    wait_for_matches(ctx, 2)
    send_keys_sync(ctx, "<C-q>")
    quickfix = await_quickfix_drawer(ctx)
    assert Enum.sort(quickfix_paths(quickfix)) == paths

    send_keys_sync(ctx, "q]q")
    first = Buffer.file_path(active_window_buffer(ctx))
    assert first in paths
    send_keys_sync(ctx, "]q")
    assert Buffer.file_path(active_window_buffer(ctx)) == List.first(paths -- [first])
    send_keys_sync(ctx, "[q")
    assert Buffer.file_path(active_window_buffer(ctx)) == first
  end

  test "closing Quickfix does not let motion or cdo resurrect a deleted file or follow its replacement",
       %{tmp_dir: dir} do
    project = Path.join(dir, "project")
    File.mkdir!(project)
    ctx = start_project(project, ["retry_keep.txt", "retry_only.txt"])
    target = Path.join(project, "retry_only.txt")
    outside = Path.join(dir, "outside.txt")
    File.write!(outside, "Outside the project\n")
    keep = Path.join(project, "retry_keep.txt")

    send_keys_sync(ctx, "<Space><Space>retry")
    wait_for_matches(ctx, 2)
    send_keys_sync(ctx, "<C-q>")
    _list = await_quickfix_drawer(ctx)
    send_keys_sync(ctx, "q]q")
    retained = active_window_buffer(ctx)
    assert Buffer.file_path(retained) == keep
    assert Buffer.pid_for_path(target) == :not_found

    File.rm!(target)
    send_keys_sync(ctx, "]q")
    assert active_window_buffer(ctx) == retained
    assert Buffer.pid_for_path(target) == :not_found
    assert notice_message(ctx) == "The quickfix location is unavailable"

    File.ln_s!(outside, target)
    send_keys_sync(ctx, "[q[q")
    assert active_window_buffer(ctx) == retained
    assert notice_message(ctx) == "The quickfix location is unavailable"

    send_keys_sync(ctx, ":cdo normal dd<CR>")
    assert active_window_buffer(ctx) == retained
    assert Buffer.pid_for_file(outside) == :not_found
    assert File.read!(outside) == "Outside the project\n"
    assert notice_message(ctx) == "The quickfix location is unavailable"
  end

  test "clicking visits a result but dragging selects rows without visiting", %{tmp_dir: dir} do
    ctx = start_project(dir, ["retry_one.txt", "retry_two.txt", "retry_three.txt"])
    send_keys_sync(ctx, "<Space><Space>retry")
    wait_for_matches(ctx, 3)
    send_keys_sync(ctx, "<C-.>E")
    list = await_buffer(ctx, "*file-list*")

    result_pointer(ctx, [{:press, 0}, {:drag, 1}, {:release, 1}])
    assert active_window_buffer(ctx) == list

    send_keys_sync(ctx, "g.")
    assert menu(ctx).title == "Selection · 2 of 3 in *file-list*"
    send_keys_sync(ctx, "<Esc><Esc>")

    name = list |> Buffer.content() |> String.split("\n") |> Enum.at(2)
    result_pointer(ctx, [{:press, 2}, {:release, 2}])
    assert Buffer.file_path(active_window_buffer(ctx)) == Path.join(dir, name)
  end

  test "a selection in another pane does not extend a result action in the focused pane", %{
    tmp_dir: dir
  } do
    ctx = start_project(dir, ["retry_one.txt", "retry_two.txt", "retry_three.txt"])
    send_keys_sync(ctx, "<Space><Space>retry")
    wait_for_matches(ctx, 3)
    send_keys_sync(ctx, "<C-.>E")
    _list = await_buffer(ctx, "*file-list*")

    send_keys_sync(ctx, ":vsplit<CR>")
    %{active: primary, map: windows} = editor_state(ctx).workspace.windows
    [other] = Map.keys(windows) -- [primary]

    focus = fn id ->
      window = editor_state(ctx).workspace.windows.map[id]
      send_gui_action(ctx, {:focus_window, id, window.accessibility_generation})
    end

    focus.(other)
    send_keys_sync(ctx, "G")
    focus.(primary)
    send_keys_sync(ctx, "ggVj")
    focus.(other)
    send_keys_sync(ctx, "g.")

    assert menu(ctx).title == "Selection · 1 of 3 in *file-list*"
  end

  test "q closes one of two result panes without killing the buffer in the other", %{tmp_dir: dir} do
    ctx = start_project(dir, ["retry_one.txt"])
    send_keys_sync(ctx, "<Space><Space>retry")
    wait_for_matches(ctx, 1)
    send_keys_sync(ctx, "<C-.>E")
    list = await_buffer(ctx, "*file-list*")

    send_keys_sync(ctx, ":vsplit<CR>")
    assert window_count(ctx) == 2
    send_keys_sync(ctx, "q")

    assert window_count(ctx) == 1
    assert active_window_buffer(ctx) == list
    send_keys_sync(ctx, "<CR>")
    assert Buffer.file_path(active_window_buffer(ctx)) == Path.join(dir, "retry_one.txt")
  end

  test "a picker row's pointer offer opens all matching files and no others", %{tmp_dir: dir} do
    ctx = start_project(dir, ["retry_one.txt", "retry_two.txt", "unrelated.txt"])

    send_keys_sync(ctx, "<Space><Space>retry")
    wait_for_matches(ctx, 2)

    {:picker, %{picker_ui: %{activation_offer: offer}}} =
      editor_state(ctx).shell_runtime.state.modal

    [{first, _, _}, {second, _, _}] = ActivationOffer.offered_items(offer)
    refute first == second
    send_gui_action(ctx, {:act_menu_target, {:picker, offer.generation, second}})
    assert menu(ctx).title == "retry_two.txt"
    assert Enum.any?(menu(ctx).rows, &(&1.label == "Open all 2 matches"))
    send_keys_sync(ctx, "A")

    last = Path.join(dir, "retry_two.txt")
    wait_until(ctx, fn _ -> Buffer.file_path(active_window_buffer(ctx)) == last end)
    paths = Enum.map(editor_state(ctx).workspace.buffers.list, &Buffer.file_path/1)
    assert Path.join(dir, "retry_one.txt") in paths
    assert last in paths
    refute Path.join(dir, "unrelated.txt") in paths
  end

  test "Open all from the project home keeps its files when you switch to another file", %{
    tmp_dir: dir
  } do
    ctx = start_project(dir, ["reference.txt", "retry_one.txt", "retry_two.txt"])
    reference = Path.join(dir, "reference.txt")
    :ok = MingaEditor.open_file(ctx.editor, reference)
    assert Buffer.file_path(active_window_buffer(ctx)) == reference
    send_keys_sync(ctx, "<Space>ph")
    assert active_window_buffer(ctx) == nil
    send_keys_sync(ctx, "<Space><Space>")
    wait_for_matches(ctx, 4)
    send_keys_sync(ctx, "retry")
    wait_for_matches(ctx, 2)
    send_keys_sync(ctx, "<C-.>A")

    target = Path.join(dir, "retry_two.txt")

    wait_until(ctx, fn _ ->
      case active_window_buffer(ctx) do
        pid when is_pid(pid) -> Buffer.file_path(pid) == target
        nil -> false
      end
    end)

    send_keys_sync(ctx, "i!<Esc>")
    opened = active_window_buffer(ctx)
    assert Buffer.content(opened) == "!retry_two.txt"
    assert Buffer.dirty?(opened)
    send_keys_sync(ctx, ":e #{reference}<CR>")
    assert Buffer.file_path(active_window_buffer(ctx)) == reference
    assert opened in MingaEditor.Handlers.BufferRegistry.buffer_inventory(editor_state(ctx))
    send_keys_sync(ctx, ":wqa<CR>")

    assert File.read!(target) == "!retry_two.txt"
  end

  test "SPC f f opens its file in the focused window and keeps the split", %{tmp_dir: dir} do
    ctx = start_project(dir, ["retry_one.txt", "other.txt"])
    origin = active_window_buffer(ctx)
    send_keys_sync(ctx, ":vsplit<CR>")
    send_keys_sync(ctx, ":e #{Path.join(dir, "other.txt")}<CR>")
    focused = editor_state(ctx).workspace.windows.active

    send_keys_sync(ctx, "<Space>ffretry_one")
    wait_for_matches(ctx, 1)
    send_keys_sync(ctx, "<CR>")

    windows = editor_state(ctx).workspace.windows
    assert window_count(ctx) == 2
    assert windows.active == focused
    assert Buffer.file_path(active_window_buffer(ctx)) == Path.join(dir, "retry_one.txt")

    assert [%{content: {:buffer, ^origin}}] =
             windows.map |> Map.delete(focused) |> Map.values()

    assert [_editor] =
             editor_state(ctx).shell_runtime.state.tab_bar
             |> MingaEditor.State.TabBar.filter_by_kind(:file)
  end

  test "closing a clean picker match retires both split views", %{
    tmp_dir: dir
  } do
    ctx = start_project(dir, ["retry_one.txt", "retry_two.txt"])
    send_keys_sync(ctx, "<Space><Space>retry")
    wait_for_matches(ctx, 2)
    send_keys_sync(ctx, "<C-.>A")

    target = Path.join(dir, "retry_two.txt")
    wait_until(ctx, fn _ -> Buffer.file_path(active_window_buffer(ctx)) == target end)
    buffer = active_window_buffer(ctx)
    monitor = Process.monitor(buffer)

    send_keys_sync(ctx, ":vsplit<CR>")
    assert window_count(ctx) == 2
    # The buffer list closes buffers; the SPC , switcher lists files, which never need closing.
    send_keys_sync(ctx, "<Space>bBretry_two<C-.>X")

    assert_receive {:DOWN, ^monitor, :process, ^buffer, :normal}, 1_000
    wait_until(ctx, fn _ -> active_window_buffer(ctx) != buffer end)
    assert window_count(ctx) == 2

    %{active: active, map: windows} = editor_state(ctx).workspace.windows
    [{other, pane}] = Enum.reject(windows, fn {id, _} -> id == active end)
    send_gui_action(ctx, {:focus_window, other, pane.accessibility_generation})
    assert active_window_buffer(ctx) != buffer
    assert Buffer.file_path(active_window_buffer(ctx)) == Path.join(dir, "retry_one.txt")
  end

  test "an explicit path query exports only file matches, not a matching folder", %{tmp_dir: dir} do
    ctx = start_project(dir, ["retry_one.txt", "retry_two.txt", "unrelated.txt"])
    File.mkdir!(Path.join(dir, "retry_folder"))

    send_keys_sync(ctx, "<Space>ff")

    {:picker, %{picker_ui: %{query_generation: generation}}} =
      editor_state(ctx).shell_runtime.state.modal

    send_gui_action(ctx, {:picker_query_changed, generation, 1, Path.join(dir, "retry")})
    wait_for_matches(ctx, 3)
    send_keys_sync(ctx, "<C-.>")
    assert Enum.any?(menu(ctx).rows, &(&1.label == "Export 2 to a buffer"))
    send_keys_sync(ctx, "E")

    list = await_buffer(ctx, "*file-list*")
    rows = list |> Buffer.content() |> String.split("\n") |> Enum.map(&Path.basename/1)
    assert Enum.sort(rows) == ["retry_one.txt", "retry_two.txt"]

    send_keys_sync(ctx, "<Enter>")
    assert Path.basename(Buffer.file_path(active_window_buffer(ctx))) in rows
  end

  test "Control-Q uses the directory match text rather than the full displayed path", %{
    tmp_dir: dir
  } do
    ctx = start_project(dir, ["retry_one.txt", "unrelated.txt"])
    File.mkdir!(Path.join(dir, "retry_folder"))
    send_keys_sync(ctx, "<Space>ff")

    {:picker, %{picker_ui: %{query_generation: generation}}} =
      editor_state(ctx).shell_runtime.state.modal

    send_gui_action(ctx, {:picker_query_changed, generation, 1, Path.join(dir, "retry")})
    wait_for_matches(ctx, 2)
    send_keys_sync(ctx, "<C-q>")

    quickfix = await_quickfix_drawer(ctx)
    assert quickfix_paths(quickfix) == [Path.join(dir, "retry_one.txt")]
  end

  test "opening a result in a split keeps the list and opens the exact file in the new pane", %{
    tmp_dir: dir
  } do
    ctx = start_project(dir, ["retry_one.txt"])
    path = Path.join(dir, "retry_one.txt")
    :ok = MingaEditor.open_file(ctx.editor, path)
    file_buffer = active_window_buffer(ctx)
    send_keys_sync(ctx, ":e #{Path.join(dir, "origin.txt")}<CR>")

    send_keys_sync(ctx, "<Space><Space>retry")
    wait_for_matches(ctx, 1)
    send_keys_sync(ctx, "<C-.>E")
    list = await_buffer(ctx, "*file-list*")

    send_keys_sync(ctx, "g.v")
    wait_until(ctx, fn _ -> active_window_buffer(ctx) == file_buffer end)

    state = editor_state(ctx)
    assert active_window_buffer(ctx) == file_buffer

    displayed =
      for {_id, %MingaEditor.Window{content: {:buffer, buffer}}} <- state.workspace.windows.map,
          do: buffer

    assert Enum.sort(displayed) == Enum.sort([list, file_buffer])
  end

  test "Control-Q from project search keeps the exact columns, and Enter jumps with the drawer still open",
       %{tmp_dir: dir} do
    ctx = start_project(dir, ["source.txt", "target.txt"])
    target = Path.join(dir, "target.txt")
    File.write!(target, "first\nneedle here\n")

    :ok =
      Minga.Test.ProjectSearchStub.set_results(
        dir,
        [%{file: "target.txt", line: 2, col: 4, text: "needle here"}],
        :visible
      )

    send_keys_sync(ctx, "<Space>spneedle<CR>")
    wait_for_matches(ctx, 1)
    send_keys_sync(ctx, "<C-q>")
    list = await_quickfix_drawer(ctx)
    assert Quickfix.labels(list) == {{"target.txt:2", "needle here"}}

    send_keys_sync(ctx, "<CR>")
    destination = active_window_buffer(ctx)
    assert Buffer.file_path(destination) == target
    assert Buffer.cursor(destination) == {1, 4}
    assert editor_state(ctx).interaction.quickfix.current == 0
    refute quickfix_drawer_focused?(ctx)
    assert %{offer: offer} = frame_quickfix_drawer(ctx)
    assert offer == list.id
  end

  test "workspace-symbol exports use the LSP client's UTF-16 columns in Quickfix", %{tmp_dir: dir} do
    ctx = start_project(dir, ["symbols.txt"])
    target = Path.join(dir, "symbols.txt")
    File.write!(target, "é😀 target\n")
    source = active_window_buffer(ctx)

    client =
      start_supervised!(
        {Task,
         fn ->
           serve_workspace_symbols(%{
             "name" => "target",
             "kind" => 12,
             "location" => %{
               "uri" => "file://" <> target,
               "range" => %{"start" => %{"line" => 0, "character" => 4}}
             }
           })
         end}
      )

    SyncServer.put_clients(source, [client])
    on_exit(fn -> :ets.delete(SyncServer.registry_table(), source) end)

    send_keys_sync(ctx, "<Space>swtarget")
    wait_for_matches(ctx, 1)
    send_keys_sync(ctx, "<C-.>E")
    _list = await_buffer(ctx, "*quickfix*")
    send_keys_sync(ctx, "]q")

    destination = active_window_buffer(ctx)
    assert Buffer.file_path(destination) == target
    assert Buffer.cursor(destination) == {0, 7}
  end

  test "a changed open file cannot run a command at an in-range stale result", %{tmp_dir: dir} do
    ctx = start_project(dir, ["target.txt"])
    target = Path.join(dir, "target.txt")
    File.write!(target, "zero\nneedle\nlast\n")
    :ok = MingaEditor.open_file(ctx.editor, target)
    buffer = active_window_buffer(ctx)

    :ok =
      Minga.Test.ProjectSearchStub.set_results(
        dir,
        [%{file: "target.txt", line: 2, col: 0, text: "needle"}],
        :visible
      )

    send_keys_sync(ctx, "<Space>spneedle<CR>")
    wait_for_matches(ctx, 1)
    send_keys_sync(ctx, "<C-.>E")
    list = await_buffer(ctx, "*quickfix*")

    :ok = Buffer.move_to(buffer, {0, 0})
    :ok = Buffer.insert_text(buffer, "inserted\n")
    send_keys_sync(ctx, ":cdo normal dd<CR>")

    assert active_window_buffer(ctx) == list
    assert Buffer.pid_for_path(target) == {:ok, buffer}
    assert Buffer.content(buffer) == "inserted\nzero\nneedle\nlast\n"
  end

  test "a search result changed before export cannot capture a different line", %{tmp_dir: dir} do
    ctx = start_project(dir, ["target.txt"])
    target = Path.join(dir, "target.txt")
    File.write!(target, "zero\nneedle\nlast\n")
    :ok = MingaEditor.open_file(ctx.editor, target)
    buffer = active_window_buffer(ctx)

    :ok =
      Minga.Test.ProjectSearchStub.set_results(
        dir,
        [%{file: "target.txt", line: 2, col: 0, text: "needle"}],
        :visible
      )

    send_keys_sync(ctx, "<Space>spneedle<CR>")
    wait_for_matches(ctx, 1)

    :ok = Buffer.move_to(buffer, {0, 0})
    :ok = Buffer.insert_text(buffer, "inserted\n")
    send_keys_sync(ctx, "<C-.>E")

    wait_until(ctx, fn _ ->
      String.ends_with?(notice_message(ctx) || "", "target.txt:2; no matches were applied")
    end)

    assert active_window_buffer(ctx) == buffer
    assert Buffer.content(buffer) == "inserted\nzero\nneedle\nlast\n"
  end

  test "a stale Quickfix visit from Home keeps recovered edits across a file switch and Save All",
       %{tmp_dir: dir} do
    swap_dir = Path.join(dir, "swap")
    ctx = start_project(dir, ["target.txt"], swap_dir: swap_dir)
    origin = active_window_buffer(ctx)
    target = Path.join(dir, "target.txt")
    File.write!(target, "zero\nneedle\nlast\n")

    :ok =
      Minga.Test.ProjectSearchStub.set_results(
        dir,
        [%{file: "target.txt", line: 2, col: 0, text: "needle"}],
        :visible
      )

    send_keys_sync(ctx, "<Space>spneedle<CR>")
    wait_for_matches(ctx, 1)
    send_keys_sync(ctx, "<C-.>E")
    _list = await_buffer(ctx, "*quickfix*")
    assert Buffer.pid_for_path(target) == :not_found

    recovered = "added\nzero\nneedle\nlast\n"
    {:ok, swap} = Swap.prepare(target, recovered, swap_dir: swap_dir)
    :ok = Swap.publish(swap)
    send_keys_sync(ctx, "<Space>ph")
    assert active_window_buffer(ctx) == nil
    send_keys_sync(ctx, ":cdo normal dd<CR>")

    assert active_window_buffer(ctx) == nil
    assert notice_message(ctx) == "The quickfix location is unavailable"
    assert {:ok, buffer} = Buffer.pid_for_path(target)
    assert Buffer.content(buffer) == recovered
    assert Buffer.dirty?(buffer)
    assert File.read!(target) == "zero\nneedle\nlast\n"

    send_keys_sync(ctx, ":e #{Buffer.file_path(origin)}<CR>")
    assert active_window_buffer(ctx) == origin

    send_keys_sync(ctx, "<Space>bbtarget")
    await_picker_fetch(ctx)
    matches = ctx |> picker_state() |> Picker.all_matches()
    assert Enum.count(matches, &(&1.id == {:file, target})) == 1
    send_keys_sync(ctx, "<Esc>")
    assert active_window_buffer(ctx) == origin

    send_keys_sync(ctx, ":wqa<CR>")
    assert File.read!(target) == recovered
  end

  test "a location removed after export neither opens a split nor leaves a hidden buffer", %{
    tmp_dir: dir
  } do
    ctx = start_project(dir, ["target.txt"])
    target = Path.join(dir, "target.txt")
    File.write!(target, "zero\none\nneedle\n")

    :ok =
      Minga.Test.ProjectSearchStub.set_results(
        dir,
        [%{file: "target.txt", line: 3, col: 0, text: "needle"}],
        :visible
      )

    send_keys_sync(ctx, "<Space>spneedle<CR>")
    wait_for_matches(ctx, 1)
    send_keys_sync(ctx, "<C-.>E")
    list = await_buffer(ctx, "*quickfix*")
    File.write!(target, "replacement")
    assert Buffer.pid_for_path(target) == :not_found

    send_keys_sync(ctx, "<CR>")
    assert active_window_buffer(ctx) == list
    assert Buffer.pid_for_path(target) == :not_found
    send_keys_sync(ctx, "g.v")
    assert window_count(ctx) == 1
    assert active_window_buffer(ctx) == list
    assert Buffer.pid_for_path(target) == :not_found
    send_keys_sync(ctx, ":cdo normal dd<CR>")
    assert Buffer.pid_for_path(target) == :not_found
    assert active_window_buffer(ctx) == list
    assert File.read!(target) == "replacement"
  end

  defp serve_workspace_symbols(symbol) do
    receive do
      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)

      {:"$gen_cast", {:async_request, "workspace/symbol", _, caller, ref}} ->
        send(caller, {:lsp_response, ref, {:ok, [symbol]}})
    end

    serve_workspace_symbols(symbol)
  end

  defp result_pointer(ctx, events) do
    :sys.replace_state(ctx.editor, fn state ->
      window = state.workspace.windows.active
      buffer = state.workspace.buffers.active
      version = Buffer.version(buffer)

      Enum.reduce(events, state, fn {type, row}, current ->
        target =
          TextTarget.new(%{
            window_id: window,
            buffer: buffer,
            source_version: version,
            line: row,
            byte: 0
          })

        event =
          TextEvent.new(%{
            window_id: window,
            presentation_id: 11,
            row_index: row,
            row_id: 22 + row,
            utf16_offset: 0,
            button: :left,
            mods: 0,
            event_type: type,
            click_count: 1,
            scroll_x: 0,
            scroll_y: 0
          })

        Mouse.handle_text_event(current, event, target)
      end)
    end)
  end

  defp start_project(dir, files, opts \\ []) do
    events = :"picker_match_events_#{System.unique_integer([:positive])}"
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
    origin = Path.join(dir, "origin.txt")
    File.write!(origin, "origin")
    Enum.each(files, &File.write!(Path.join(dir, &1), &1))

    Minga.Events.subscribe(:project_rebuilt, events)
    assert {:ok, _snapshot} = Project.activate(project, root)
    %{rebuild_pid: worker} = :sys.get_state(project)
    :ok = SlowFileFind.complete(worker, {:ok, ["origin.txt" | files]})
    path = root.path

    assert_receive {:minga_event, :project_rebuilt,
                    %Minga.Events.ProjectRebuiltEvent{root: ^path}},
                   1_000

    start_editor(
      "origin",
      [
        file_path: origin,
        project_root: dir,
        project_server: project,
        events_registry: events
      ] ++ opts
    )
  end

  defp wait_for_matches(ctx, expected) do
    wait_until(
      ctx,
      fn _ ->
        case picker_state(ctx) do
          %Picker{} = picker -> Picker.match_count(picker) == expected
          nil -> false
        end
      end,
      message: "expected #{expected} picker matches"
    )
  end

  defp await_quickfix_drawer(ctx) do
    wait_until(ctx, fn _ -> quickfix_drawer_focused?(ctx) end,
      message: "expected the quickfix drawer to have the keyboard"
    )

    editor_state(ctx).interaction.quickfix
  end

  defp quickfix_drawer_focused?(ctx),
    do: MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :quickfix

  defp frame_quickfix_drawer(ctx) do
    MingaEditor.RenderPipeline.FrameIntent.from_editor_state(editor_state(ctx)).quickfix_drawer
  end

  defp quickfix_paths(quickfix), do: Enum.map(Quickfix.entries(quickfix), &elem(&1, 0))

  defp await_buffer(ctx, name) do
    wait_until(
      ctx,
      fn _ ->
        case active_window_buffer(ctx) do
          buffer when is_pid(buffer) -> Buffer.buffer_name(buffer) == name
          nil -> false
        end
      end,
      message: "expected #{name} to be visible"
    )

    active_window_buffer(ctx)
  end

  defp menu(ctx), do: ctx |> editor_state() |> ActMenuWorkflow.current() |> ActMenu.model()
end
