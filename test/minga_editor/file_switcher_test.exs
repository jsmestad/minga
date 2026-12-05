defmodule MingaEditor.FileSwitcherTest do
  @moduledoc """
  The `SPC ,` switcher and pins in the running editor: the switcher lists Pinned, Changed and Recent sections, `⌃T` pins the highlighted file, `SPC 1` to `SPC 4` open the pins in order and say so when a slot is empty, and pins come back after a restart.
  """

  use Minga.Test.EditorCase, async: true

  alias MingaEditor.Handlers.SessionHandler
  alias MingaEditor.Shell.Traditional.{ActMenu, ActMenuWorkflow}
  alias MingaEditor.State.Pins
  alias MingaEditor.Layout
  alias MingaEditor.RenderModel.UI.PickerBuilder
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Shell.Traditional.Drawers

  setup do
    dir = Minga.Test.TempDir.create!()
    root = Path.join(dir, "project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule P.MixProject do\nend\n")
    File.write!(Path.join(root, "lib/a.ex"), "alpha\n")
    File.write!(Path.join(root, "lib/b.ex"), "bravo\n")
    {:ok, root} = Minga.Project.Root.canonical_path(root)
    %{root: root, sessions: Path.join(Path.dirname(root), "sessions")}
  end

  defp open_project(ctx, opts \\ []) do
    project =
      start_supervised!(
        {Minga.Project,
         name: nil,
         subscribe: false,
         command_frecency: %{},
         startup_directory: ctx.root,
         file_find_module: Minga.Project.SlowFileFind},
        id: make_ref()
      )

    paths =
      ctx.root
      |> Path.join("**/*")
      |> Path.wildcard()
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&Path.relative_to(&1, ctx.root))

    %{rebuild_pid: worker} = :sys.get_state(project)
    :ok = Minga.Project.SlowFileFind.complete(worker, {:ok, paths})

    editor =
      start_editor(
        "",
        Keyword.merge(
          [
            empty: true,
            project_root: ctx.root,
            project_server: project,
            session_dir: ctx.sessions,
            home: [place: :project, recents: [], git: nil],
            rendering: :disabled
          ],
          opts
        )
      )

    wait_until(editor, fn _state ->
      match?(
        %Minga.Project.WorkspaceSnapshot{rebuilding?: false},
        Minga.Project.snapshot(project)
      )
    end)

    editor
  end

  defp path(ctx, relative), do: Path.join(ctx.root, relative)

  defp open_file(editor, path) do
    :ok = MingaEditor.open_file(editor.editor, path)
  end

  defp open_switcher(editor) do
    send_keys_sync(editor, "<Space>,")
    await_picker_fetch(editor)
  end

  # The switcher's section rows, as {section, file, annotation}; the project's other files are left out.
  defp section_rows(editor) do
    for %{id: {:file, path}, group: group, annotation: annotation} <- picker_state(editor).items,
        group != "Files",
        do: {group, Path.basename(path), annotation}
  end

  defp active_path(editor),
    do: Minga.Buffer.file_path(editor_state(editor).workspace.buffers.active)

  # Moves the selection down to the switcher's row for `name`.
  defp highlight(editor, name) do
    index =
      Enum.find_index(picker_state(editor).items, fn
        %{id: {:file, path}} -> Path.basename(path) == name
        _other -> false
      end)

    for _ <- 1..index//1, do: send_keys_sync(editor, "<C-j>")
  end

  test "SPC , lists pinned, changed and recent files in their sections", ctx do
    editor = open_project(ctx)
    open_file(editor, path(ctx, "lib/a.ex"))
    open_file(editor, path(ctx, "lib/b.ex"))
    Minga.Buffer.insert_text(editor_state(editor).workspace.buffers.active, "edited ")

    :sys.replace_state(editor.editor, fn state ->
      MingaEditor.State.put_pins(state, Pins.restore(ctx.root, [path(ctx, "mix.exs")]))
    end)

    open_switcher(editor)

    assert picker_state(editor).title == "Find file"

    assert [
             {"Pinned", "mix.exs", "SPC 1"},
             {"Changed", "b.ex", "unsaved"},
             {"Recent", "a.ex", _age}
           ] = section_rows(editor)
  end

  test "leader and mode-pill switcher cover a drawer, restoring the same diagnostics offer",
       ctx do
    editor = open_project(ctx, rendering: :enabled)
    open_file(editor, path(ctx, "lib/a.ex"))
    send_keys_sync(editor, "<Space>cx")
    send_keys_sync(editor, "j")
    state = editor_state(editor)
    drawer = state.shell_runtime.state.diagnostics_drawer
    layout = Layout.GUI.compute(state)
    assert {offer, {}} = MingaEditor.Shell.Traditional.DiagnosticsDrawer.publication(drawer)
    assert offer > 0
    assert {_, _, 1} = MingaEditor.Shell.Traditional.DiagnosticsDrawer.recovery(drawer)
    assert layout.diagnostics_drawer != nil

    for open <- [
          fn -> open_switcher(editor) end,
          fn ->
            send_gui_action(editor, {:execute_command, "buffer_list"})
            await_picker_fetch(editor)
          end
        ] do
      open.()
      covered = editor_state(editor)
      assert Drawers.top(covered.shell_runtime.state.drawers) == :switcher
      assert covered.shell_runtime.state.diagnostics_drawer == drawer
      assert Layout.GUI.compute(covered).diagnostics_drawer == nil
      assert elem(Layout.GUI.compute(covered).editor_area, 3) > elem(layout.editor_area, 3)

      assert %Minga.RenderModel.UI.Picker{presentation: :switcher, has_preview?: false} =
               PickerBuilder.build(Context.from_editor_state(covered))

      send_keys_sync(editor, "<Esc>")
      restored = editor_state(editor)
      assert Drawers.focused?(restored.shell_runtime.state.drawers, :diagnostics)
      assert restored.shell_runtime.state.diagnostics_drawer == drawer
      assert Layout.GUI.compute(restored).diagnostics_drawer == layout.diagnostics_drawer
      refute picker_open?(editor)
    end

    send_keys_sync(editor, "<Space><Space>")
    await_picker_fetch(editor)
    popup = editor_state(editor)
    assert Drawers.top(popup.shell_runtime.state.drawers) == :diagnostics

    assert %Minga.RenderModel.UI.Picker{presentation: :popup, has_preview?: true} =
             PickerBuilder.build(Context.from_editor_state(popup))

    send_keys_sync(editor, "<Esc>")
    assert editor_state(editor).shell_runtime.state.diagnostics_drawer == drawer
  end

  test "an output drawer reappears with its reading position and a fresh control offer", ctx do
    editor = open_project(ctx, rendering: :enabled)
    open_file(editor, path(ctx, "lib/a.ex"))

    for text <- ["Older switcher message", "Newer switcher message"] do
      Minga.Events.broadcast(
        :log_message,
        %Minga.Events.LogMessageEvent{text: text, level: :warning},
        editor.events_registry
      )
    end

    entries = message_store_entries(editor)
    anchor = Enum.find(entries, &(&1.text == "Older switcher message")).id
    selected = Enum.find(entries, &(&1.text == "Newer switcher message")).id
    send_keys_sync(editor, "<Space>bm")
    assert %{offer: offer, stream_instance: stream} = output_drawer(editor)
    send_gui_action(editor, {:output_drawer_action, offer, stream, {:viewport, anchor, 0}})
    send_keys_sync(editor, "H")
    send_gui_action(editor, {:output_drawer_action, offer, stream, {:select, selected}})
    assert %{anchor_id: ^anchor, selected_id: ^selected, follow: false} = output_drawer(editor)

    open_switcher(editor)
    assert output_drawer(editor) == nil
    send_keys_sync(editor, "<Esc>")

    assert %{
             offer: restored,
             anchor_id: ^anchor,
             selected_id: ^selected,
             follow: false,
             focused: true
           } = output_drawer(editor)

    refute restored == offer
    send_gui_action(editor, {:output_drawer_action, offer, stream, :close})
    assert %{offer: ^restored} = output_drawer(editor)

    open_switcher(editor)
    send_keys_sync(editor, "b.ex<CR>")
    assert active_path(editor) == path(ctx, "lib/b.ex")

    assert %{
             offer: activated,
             anchor_id: ^anchor,
             selected_id: ^selected,
             follow: false
           } = output_drawer(editor)

    refute activated in [offer, restored]
    send_gui_action(editor, {:output_drawer_action, restored, stream, :close})
    assert %{offer: ^activated} = output_drawer(editor)
  end

  test "opening a switcher row in a split preserves the original file in the other pane", ctx do
    editor = open_project(ctx)
    open_file(editor, path(ctx, "lib/a.ex"))
    open_switcher(editor)
    send_keys_sync(editor, "b.ex")
    assert active_path(editor) == path(ctx, "lib/a.ex")
    send_keys_sync(editor, "<C-v>")
    refute picker_open?(editor)
    assert active_path(editor) == path(ctx, "lib/b.ex")
    assert window_count(editor) == 2

    assert [{_, %{content: {:buffer, pid}}}] =
             editor_state(editor).workspace.windows.map
             |> Map.delete(active_window_id(editor))
             |> Map.to_list()

    assert Minga.Buffer.file_path(pid) == path(ctx, "lib/a.ex")
  end

  for route <- [:key, :pointer] do
    test "same-named project files open in the focused split by #{route}", ctx do
      api = path(ctx, "apps/api/config/settings.txt")
      web = path(ctx, "apps/web/config/settings.txt")
      File.mkdir_p!(Path.dirname(api))
      File.mkdir_p!(Path.dirname(web))
      File.write!(api, "api original\n")
      File.write!(web, "web original\n")
      editor = open_project(ctx, rendering: :enabled)
      open_file(editor, api)
      sibling = active_window_id(editor)
      send_keys_sync(editor, ":vsplit<CR><Space>wl")
      focused = active_window_id(editor)
      assert sibling != focused

      case unquote(route) do
        :key ->
          open_switcher(editor)
          send_keys_sync(editor, "apps/web/config/settings.txt")
          assert active_path(editor) == api
          send_keys_sync(editor, "<CR>")

        :pointer ->
          send_gui_action(editor, {:execute_command, "buffer_list"})
          await_picker_fetch(editor)
          send_keys_sync(editor, "settings.txt")
          offer = modal_picker!(editor).picker_ui.activation_offer

          {id, _, _} =
            Enum.find(offer.items, fn
              {_, _,
               %{
                 id: %MingaEditor.UI.Picker.ProjectFileCandidate{
                   path: "apps/web/config/settings.txt"
                 }
               }} ->
                true

              _ ->
                false
            end)

          send_gui_action(editor, {:picker_item_activate, offer.generation, id})
      end

      assert active_path(editor) == web
      assert active_window_id(editor) == focused
      assert window_count(editor) == 2
      send_keys_sync(editor, "A edited<Esc>:w<CR>")
      assert File.read!(web) == "web original edited\n"
      assert File.read!(api) == "api original\n"
      assert %{content: {:buffer, pid}} = editor_state(editor).workspace.windows.map[sibling]
      assert Minga.Buffer.file_path(pid) == api
    end
  end

  test "a no-match switcher presents the source's next steps without preview", ctx do
    editor = open_project(ctx)
    open_switcher(editor)
    assert modal_picker!(editor).picker_ui.load_status == :ready
    send_keys_sync(editor, "no-such-file.txt")
    assert picker_state(editor).query == "no-such-file.txt"
    state = editor_state(editor)
    model = PickerBuilder.build(Context.from_editor_state(state))
    assert model.presentation == :switcher
    assert model.filtered_count == 0
    refute model.has_preview?
    assert model.empty.title =~ "Nothing matches"

    assert Enum.map(model.items, & &1.label) == [
             "Create no-such-file.txt",
             "Search the project for no-such-file.txt"
           ]
  end

  test "a standalone file stays available and an unmatched query offers to open a project", ctx do
    standalone = Path.join(Path.dirname(ctx.root), "standalone.txt")
    File.write!(standalone, "standalone\n")

    project =
      start_supervised!({Minga.Project, name: nil, subscribe: false, command_frecency: %{}},
        id: make_ref()
      )

    editor =
      start_editor("standalone\n",
        file_path: standalone,
        project_server: project,
        rendering: :enabled
      )

    open_switcher(editor)
    assert modal_picker!(editor).picker_ui.load_status == :ready
    assert {"Recent", "standalone.txt", _age} = List.first(section_rows(editor))
    assert notice_message(editor) =~ "Open a folder or switch project."

    send_keys_sync(editor, "no-such-file.txt")
    model = PickerBuilder.build(Context.from_editor_state(editor_state(editor)))
    assert model.presentation == :switcher
    assert model.filtered_count == 0
    assert model.empty.title =~ "Nothing matches"
    assert model.empty.why =~ "Open a folder or switch project."
    assert Enum.map(model.items, & &1.label) == ["Open a folder", "Switch project"]

    send_keys_sync(editor, "<CR>")

    assert {:prompt, %{prompt_ui: %{handler: MingaEditor.UI.Prompt.ProjectAdd}}} =
             editor_state(editor).shell_runtime.state.modal

    assert active_path(editor) == standalone
  end

  test "⌃T in the switcher pins the highlighted file, which then shows under Pinned", ctx do
    editor = open_project(ctx)
    open_file(editor, path(ctx, "lib/a.ex"))
    open_file(editor, path(ctx, "lib/b.ex"))
    open_switcher(editor)
    highlight(editor, "a.ex")

    send_keys_sync(editor, "<C-t>")
    await_picker_fetch(editor)

    assert notice_message(editor) == "Pinned a.ex: SPC 1"
    assert {"Pinned", "a.ex", "SPC 1"} in section_rows(editor)
    assert Pins.paths(editor_state(editor).pins) == [path(ctx, "lib/a.ex")]

    send_keys_sync(editor, "<C-t>")
    assert notice_message(editor) == "Unpinned a.ex"
    assert Pins.paths(editor_state(editor).pins) == []
  end

  test "clicking Pin in a row's act menu pins the file, as ⌃T does", ctx do
    editor = open_project(ctx, rendering: :enabled)
    open_file(editor, path(ctx, "lib/a.ex"))
    open_file(editor, path(ctx, "lib/b.ex"))
    open_switcher(editor)
    highlight(editor, "a.ex")

    send_keys_sync(editor, "<C-.>")
    offer = editor |> editor_state() |> ActMenuWorkflow.current() |> ActMenu.model()
    pin = Enum.find(offer.rows, &(&1.label == "Pin"))
    send_gui_action(editor, {:act_menu_action, offer.id, pin.id})

    assert notice_message(editor) == "Pinned a.ex: SPC 1"
    assert Pins.paths(editor_state(editor).pins) == [path(ctx, "lib/a.ex")]
  end

  test "SPC 1 opens the first pinned file, and an empty slot says so instead of doing nothing",
       ctx do
    editor = open_project(ctx)
    open_file(editor, path(ctx, "lib/a.ex"))

    :sys.replace_state(editor.editor, fn state ->
      MingaEditor.State.put_pins(state, Pins.restore(ctx.root, [path(ctx, "lib/b.ex")]))
    end)

    send_keys_sync(editor, "<Space>1")
    assert active_path(editor) == path(ctx, "lib/b.ex")

    send_keys_sync(editor, "<Space>2")
    assert active_path(editor) == path(ctx, "lib/b.ex")
    assert notice_message(editor) =~ "No file is pinned at SPC 2"
  end

  test "an autosave reads the saved pins once and keeps them, so later saves do not read the file again",
       ctx do
    editor = open_project(ctx)
    assert editor_state(editor).pins.root == nil

    send(editor.editor, :save_session)
    assert editor_state(editor).pins.root == ctx.root
  end

  test "pins belong to the project and come back after a restart", ctx do
    editor = open_project(ctx)
    open_file(editor, path(ctx, "lib/b.ex"))
    open_switcher(editor)
    highlight(editor, "b.ex")
    send_keys_sync(editor, "<C-t>")
    send_keys_sync(editor, "<Esc>")
    open_file(editor, path(ctx, "lib/a.ex"))

    :ok = SessionHandler.save_now(editor_state(editor))

    restarted = open_project(ctx)
    wait_until(restarted, &match?([_, _], &1.workspace.buffers.list), message: "no restore")
    assert active_path(restarted) == path(ctx, "lib/a.ex")

    send_keys_sync(restarted, "<Space>1")
    assert active_path(restarted) == path(ctx, "lib/b.ex")
  end
end
