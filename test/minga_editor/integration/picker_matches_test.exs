defmodule MingaEditor.Integration.PickerMatchesTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.LSP.SyncServer
  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.Project.SlowFileFind
  alias Minga.Session.Swap
  alias MingaEditor.{FocusOwner, Quickfix, ResultList, ResultListWorkflow}
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.{ActMenu, ActMenuWorkflow, NoticeWorkflow}
  alias MingaEditor.State.{Pins, TabBar}
  alias MingaEditor.State.Picker.ActivationOffer
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.{Item, MatchEffect, ProjectFileCandidate}

  @moduletag :tmp_dir

  test "Visual g. sends exactly the chosen rows to Quickfix from a read-only export", %{
    tmp_dir: dir
  } do
    files = ["retry_1.txt", "retry_2.txt", "retry_3.txt"]
    ctx = start_project(dir, files, input_only: true)
    find(ctx, "<Space><Space>", "retry", 3)
    send_keys_sync(ctx, "<C-.>E")
    exported = await_buffer(ctx, "*file-list*")
    assert Buffer.read_only?(exported)
    assert Buffer.content(exported) == Enum.join(files, "\n")

    selected = send_keys_sync(ctx, "ggVjg.")
    assert menu(selected).title == "Selection · 2 of 3 in *file-list*"
    send_key_sync(ctx, ?Q)

    state = await_quickfix_drawer(ctx)

    assert quickfix_paths(state.interaction.quickfix) ==
             Enum.map(Enum.take(files, 2), &Path.join(dir, &1))

    assert state.interaction.quickfix.origin == "*file-list* selection"
    assert displayed_buffer(state) == exported
  end

  test "Control-T pins the highlighted file in Find file", %{tmp_dir: dir} do
    ctx = start_project(dir, ["trial.txt", "unrelated.txt"], input_only: true)
    find(ctx, "<Space><Space>", "trial", 1)
    state = send_key_sync(ctx, ?t, 0x02)

    assert NoticeWorkflow.message(state) == "Pinned trial.txt: SPC 1"
    assert Pins.paths(state.pins) == [Path.join(dir, "trial.txt")]
  end

  test "clicking Quickfix in the picker menu sends file matches without opening them", %{
    tmp_dir: dir
  } do
    ctx = start_project(dir, ["trial.txt", "unrelated.txt"])
    find(ctx, "<Space><Space>", "trial", 1)
    state = send_key_sync(ctx, ?., 0x02)
    offer = menu(state)
    assert %{id: choice} = Enum.find(offer.rows, &(&1.label == "Send matches to Quickfix"))
    send_gui_action(ctx, {:act_menu_action, offer.id, choice})

    state = await_quickfix_drawer(ctx)
    quickfix = state.interaction.quickfix
    assert quickfix_paths(quickfix) == [Path.join(dir, "trial.txt")]
    assert Quickfix.labels(quickfix) == {{"trial.txt:1", ""}}
    assert displayed_buffer(state) == ctx.buffer
  end

  test "Control-Q sends only current file matches", %{tmp_dir: dir} do
    names = ["retry_one.txt", "retry_two.txt"]
    ctx = start_project(dir, ["unrelated.txt" | names], input_only: true)
    find(ctx, "<Space><Space>", "retry", 2)
    send_key_sync(ctx, ?q, 0x02)

    state = await_quickfix_drawer(ctx)
    assert quickfix_paths(state.interaction.quickfix) == Enum.map(names, &Path.join(dir, &1))
    assert displayed_buffer(state) == ctx.buffer
  end

  test "a selection in another pane does not extend a result action in the focused pane", %{
    tmp_dir: dir
  } do
    files = ["retry_one.txt", "retry_two.txt", "retry_three.txt"]
    ctx = start_fixture(dir, files)
    {:ok, root} = Root.directory(dir)

    entries =
      for name <- files do
        {:ok, candidate} = ProjectFileCandidate.new(root, name)
        {{Path.join(dir, name), {0, 0}, {:picker_file, candidate}}, name}
      end

    export(ctx, ResultList.new(:files, "Find file", entries), Enum.join(files, "\n"))

    %{workspace: %{windows: %{active: primary, map: windows}}} = ex(ctx, "vsplit")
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
    state = send_keys_sync(ctx, "g.")

    assert menu(state).title == "Selection · 1 of 3 in *file-list*"
  end

  test "the picker row's pointer offer opens only its matches, and Close Buffer retires both views",
       %{
         tmp_dir: dir
       } do
    ctx = start_project(dir, ["retry_one.txt", "retry_two.txt", "unrelated.txt"])

    state = find(ctx, "<Space><Space>", "retry", 2)
    {:picker, %{activation_offer: offer}} = active_picker(state)

    assert {row_id, _, _} =
             Enum.find(ActivationOffer.offered_items(offer), fn {_, _, item} ->
               item.label == "retry_two.txt"
             end)

    send_gui_action(ctx, {:act_menu_target, {:picker, offer.generation, row_id}})
    assert %{title: "retry_two.txt", rows: rows} = menu(editor_state(ctx))
    assert Enum.any?(rows, &(&1.label == "Open all 2 matches"))
    send_key_sync(ctx, ?A)

    last = Path.join(dir, "retry_two.txt")
    state = await_file(ctx, last)
    paths = Enum.map(state.workspace.buffers.list, &Buffer.file_path/1)
    first = Path.join(dir, "retry_one.txt")
    assert Enum.sort(paths) == [Path.join(dir, "origin.txt"), first, last]
    buffer = displayed_buffer(state)
    monitor = Process.monitor(buffer)

    split = ex(ctx, "vsplit")

    assert Map.values(split.workspace.windows.map) |> Enum.map(& &1.content) ==
             [{:buffer, buffer}, {:buffer, buffer}]

    # SPC b B lists buffers (unlike the file switcher), so its menu can close them.
    find(ctx, "<Space>bB", "retry_two", 1)
    send_keys_sync(ctx, "<C-.>X")
    assert_receive {:DOWN, ^monitor, :process, ^buffer, :normal}, 1_000

    state =
      wait_until(ctx, fn state ->
        Enum.all?(state.workspace.windows.map, fn {_id, pane} ->
          pane.content != {:buffer, buffer}
        end)
      end)

    %{active: active, map: windows} = state.workspace.windows
    assert [{other, pane}] = Enum.reject(windows, fn {id, _} -> id == active end)
    send_gui_action(ctx, {:focus_window, other, pane.accessibility_generation})
    assert Buffer.file_path(active_window_buffer(ctx)) == first
  end

  test "Open all from the project home keeps its files when you switch to another file", %{
    tmp_dir: dir
  } do
    ctx =
      start_project(dir, ["reference.txt", "retry_one.txt", "retry_two.txt"], input_only: true)

    reference = Path.join(dir, "reference.txt")
    :ok = MingaEditor.open_file(ctx.editor, reference)
    assert Buffer.file_path(active_window_buffer(ctx)) == reference
    send_keys_sync(ctx, "<Space>ph")
    assert active_window_buffer(ctx) == nil
    find(ctx, "<Space><Space>", "retry", 2)
    send_keys_sync(ctx, "<C-.>A")

    target = Path.join(dir, "retry_two.txt")

    state = await_file(ctx, target)
    opened = displayed_buffer(state)

    send_keys_sync(ctx, "i!<Esc>")
    assert Buffer.content(opened) == "!retry_two.txt"
    assert Buffer.dirty?(opened)
    state = ex(ctx, "e #{reference}")
    assert Buffer.file_path(displayed_buffer(state)) == reference
    assert opened in BufferRegistry.buffer_inventory(state)
    ex(ctx, "wqa")

    assert File.read!(target) == "!retry_two.txt"
  end

  test "SPC f f opens its file in the focused window and keeps the split", %{tmp_dir: dir} do
    ctx = start_project(dir, ["retry_one.txt", "other.txt"], input_only: true)
    origin = ctx.buffer
    ex(ctx, "vsplit")
    focused = ex(ctx, "e #{Path.join(dir, "other.txt")}").workspace.windows.active

    find(ctx, "<Space>ff", "retry_one", 1)
    send_keys_sync(ctx, "<CR>")

    target = Path.join(dir, "retry_one.txt")
    state = await_file(ctx, target)
    windows = state.workspace.windows
    assert windows.active == focused

    assert [%{content: {:buffer, ^origin}}] =
             windows.map |> Map.delete(focused) |> Map.values()

    assert [_editor] =
             TabBar.filter_by_kind(state.shell_runtime.state.tab_bar, :file)
  end

  test "an explicit path query exports and sends only file matches to Quickfix", %{tmp_dir: dir} do
    ctx = start_fixture(dir, ["retry_one.txt", "retry_two.txt", "unrelated.txt"])
    File.mkdir!(Path.join(dir, "retry_folder"))

    {:picker, %{query_generation: generation}} = active_picker(send_keys_sync(ctx, "<Space>ff"))
    query = Path.join(dir, "retry")
    send_gui_action(ctx, {:picker_query_changed, generation, 1, query})
    wait_for_matches(ctx, query, 3)

    assert Enum.any?(
             menu(send_key_sync(ctx, ?., 0x02)).rows,
             &(&1.label == "Export 2 to a buffer")
           )

    send_keys_sync(ctx, "E")

    list = await_buffer(ctx, "*file-list*")
    paths = Enum.map(["retry_one.txt", "retry_two.txt"], &Path.join(dir, &1))
    assert Buffer.content(list) |> String.split("\n") |> Enum.sort() == paths

    [first | _] = String.split(Buffer.content(list), "\n")
    state = send_key_sync(ctx, 13)
    assert Buffer.file_path(displayed_buffer(state)) == first

    {:picker, %{query_generation: generation}} = active_picker(send_keys_sync(ctx, "<Space>ff"))
    send_gui_action(ctx, {:picker_query_changed, generation, 1, query})
    wait_for_matches(ctx, query, 3)
    send_key_sync(ctx, ?q, 0x02)
    state = await_quickfix_drawer(ctx)
    assert Enum.sort(quickfix_paths(state.interaction.quickfix)) == paths
  end

  test "the match menu advertises the full count beyond the navigation limit", %{tmp_dir: dir} do
    names = for i <- 101..301, do: "retry_#{i}.txt"
    ctx = start_project(dir, ["unrelated.txt" | names])
    find(ctx, "<Space><Space>", "retry", 201)

    assert Enum.any?(
             menu(send_key_sync(ctx, ?., 0x02)).rows,
             &(&1.label == "Export 201 to a buffer")
           )
  end

  test "a stale export publishes the refusal and leaves the source buffer active", %{tmp_dir: dir} do
    ctx = start_project(dir, ["target.txt"])
    target = Path.join(dir, "target.txt")
    File.write!(target, "zero\nneedle\nlast\n")
    :ok = MingaEditor.open_file(ctx.editor, target)
    buffer = displayed_buffer(await_file(ctx, target))

    :ok =
      Minga.Test.ProjectSearchStub.set_results(
        dir,
        [%{file: "target.txt", line: 2, col: 0, text: "needle"}],
        :visible
      )

    send_keys_sync(ctx, "<Space>sp")
    send_keys_async(ctx, "needle")
    send_key_sync(ctx, 13)
    wait_for_matches(ctx, "", 1)

    :ok = Buffer.move_to(buffer, {0, 0})
    :ok = Buffer.insert_text(buffer, "inserted\n")
    send_keys_sync(ctx, "<C-.>E")

    state =
      wait_until(ctx, fn state ->
        message = MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) || ""
        String.ends_with?(message, "target.txt:2; no matches were applied")
      end)

    assert displayed_buffer(state) == buffer
  end

  test "Control-Q from project search jumps to the exact byte column on Enter", %{tmp_dir: dir} do
    # The input route requires an authorized project root, not a completed file inventory.
    {project, events} = activate_project(dir)

    ctx =
      start_fixture(dir, [], input_only: true, project_server: project, events_registry: events)

    target = Path.join(dir, "target.txt")
    found = "é😀 needle here"
    File.write!(target, "first\n#{found}\n")

    :ok =
      Minga.Test.ProjectSearchStub.set_results(
        dir,
        [%{file: "target.txt", line: 2, col: 7, text: found}],
        :visible
      )

    send_keys_sync(ctx, "<Space>sp")
    send_keys_async(ctx, "needle")
    send_key_sync(ctx, 13)
    wait_for_matches(ctx, "", 1)
    send_key_sync(ctx, ?q, 0x02)

    state = await_quickfix_drawer(ctx)
    assert Quickfix.labels(state.interaction.quickfix) == {{"target.txt:2", found}}

    destination = ctx |> send_key_sync(13) |> displayed_buffer()
    assert Buffer.file_path(destination) == target
    assert Buffer.cursor(destination) == {1, 7}
  end

  test "workspace-symbol exports use the LSP client's UTF-16 columns in Quickfix", %{tmp_dir: dir} do
    ctx = start_fixture(dir, [], input_only: true)
    target = Path.join(dir, "symbols.txt")
    File.write!(target, "é😀 target\n")
    source = ctx.buffer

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

    find(ctx, "<Space>sw", "target", 1)
    send_keys_sync(ctx, "<C-.>E")
    _list = await_buffer(ctx, "*quickfix*")
    destination = ctx |> send_keys_sync("]q") |> displayed_buffer()
    assert Buffer.file_path(destination) == target
    assert Buffer.cursor(destination) == {0, 7}
  end

  test "a stale Quickfix visit from Home keeps recovered edits across a file switch and Save All",
       %{tmp_dir: dir} do
    swap_dir = Path.join(dir, "swap")
    ctx = start_fixture(dir, [], swap_dir: swap_dir, input_only: true)
    origin = ctx.buffer
    target = Path.join(dir, "target.txt")
    File.write!(target, "zero\nneedle\nlast\n")

    item = %Item{id: %{file: target, line: 2, col: 0, text: "needle"}, label: "target.txt:2"}
    picker = Picker.new([item], title: "Search project")
    effect = MatchEffect.new({1, 1, 0, item, {:locations, picker, 1}}, :export)
    assert {:ok, {:result_list, list, content}} = MatchEffect.run(%{effect | file_limit: 1_024})
    export(ctx, list, content)
    assert Buffer.pid_for_path(target) == :not_found

    recovered = "added\nzero\nneedle\nlast\n"
    {:ok, swap} = Swap.prepare(target, recovered, swap_dir: swap_dir)
    :ok = Swap.publish(swap)
    send_keys_sync(ctx, "<Space>ph")
    assert active_window_buffer(ctx) == nil
    state = ex(ctx, "cdo normal dd")

    assert displayed_buffer(state) == nil
    assert NoticeWorkflow.message(state) == "The quickfix location is unavailable"
    assert {:ok, buffer} = Buffer.pid_for_path(target)
    on_exit(fn -> DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer) end)

    assert Buffer.content(buffer) == recovered
    assert Buffer.dirty?(buffer)
    assert File.read!(target) == "zero\nneedle\nlast\n"

    state = ex(ctx, "e #{Buffer.file_path(origin)}")
    assert displayed_buffer(state) == origin

    state = find(ctx, "<Space>bb", "target", 1)
    {:picker, %{picker: picker}} = active_picker(state)
    assert [%Item{id: {:file, ^target}}] = Picker.all_matches(picker)
    assert displayed_buffer(send_key_sync(ctx, 27)) == origin

    ex(ctx, "wqa")
    assert File.read!(target) == recovered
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

  defp start_fixture(dir, files, opts \\ []) do
    origin = Path.join(dir, "origin.txt")
    File.write!(origin, "origin")
    Enum.each(files, &File.write!(Path.join(dir, &1), &1))
    start_editor("origin", [file_path: origin, project_root: dir] ++ opts)
  end

  defp start_project(dir, files, opts \\ []) do
    {project, events} = activate_project(dir)
    Minga.Events.subscribe(:project_rebuilt, events)
    %{rebuild_pid: worker} = :sys.get_state(project)
    :ok = SlowFileFind.complete(worker, {:ok, ["origin.txt" | files]})
    path = Project.workspace_root(project).path

    assert_receive {:minga_event, :project_rebuilt,
                    %Minga.Events.ProjectRebuiltEvent{root: ^path}},
                   1_000

    start_fixture(dir, files, [project_server: project, events_registry: events] ++ opts)
  end

  defp activate_project(dir) do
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
    assert {:ok, _snapshot} = Project.activate(project, root)
    {project, events}
  end

  defp export(ctx, list, content) do
    state =
      :sys.replace_state(ctx.editor, fn state ->
        {state, :ok} = ResultListWorkflow.export(state, list, content)
        state
      end)

    buffer = displayed_buffer(state)
    on_exit(fn -> DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer) end)
  end

  defp ex(ctx, command) do
    send_key_sync(ctx, ?:)
    send_keys_async(ctx, command)
    send_key_sync(ctx, 13)
  end

  defp find(ctx, keys, query, count) do
    send_keys_sync(ctx, keys)
    send_keys_async(ctx, query)
    wait_for_matches(ctx, query, count)
  end

  defp wait_for_matches(ctx, query, count) do
    wait_until(
      ctx,
      fn state ->
        case active_picker(state) do
          {:picker, %{load_status: :ready, picker: %Picker{query: ^query} = picker}} ->
            Picker.match_count(picker) == count

          _other ->
            false
        end
      end,
      message: "expected #{count} loaded picker matches for #{inspect(query)}"
    )
  end

  defp active_picker(%{shell_runtime: %{state: %{modal: {:picker, %{picker_ui: picker}}}}}),
    do: {:picker, picker}

  defp active_picker(_state), do: :closed

  defp await_quickfix_drawer(ctx) do
    wait_until(ctx, &(FocusOwner.derive(&1).surface == :quickfix),
      message: "expected the quickfix drawer to have the keyboard"
    )
  end

  defp quickfix_paths(quickfix), do: Enum.map(Quickfix.entries(quickfix), &elem(&1, 0))

  defp await_file(ctx, path), do: await_display(ctx, path, &Buffer.file_path/1)

  defp await_buffer(ctx, name),
    do: displayed_buffer(await_display(ctx, name, &Buffer.buffer_name/1))

  defp await_display(ctx, expected, identify) do
    wait_until(
      ctx,
      fn state ->
        case displayed_buffer(state) do
          buffer when is_pid(buffer) -> identify.(buffer) == expected
          nil -> false
        end
      end,
      message: "expected #{expected} to be visible"
    )
  end

  defp displayed_buffer(state) do
    case SessionState.active_window_struct(state.workspace) do
      %{content: {:buffer, buffer}} -> buffer
      _other -> nil
    end
  end

  defp menu(state), do: state |> ActMenuWorkflow.current() |> ActMenu.model()
end
