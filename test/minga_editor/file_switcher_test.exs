defmodule MingaEditor.FileSwitcherTest do
  @moduledoc """
  The `SPC ,` switcher and pins in the running editor: the switcher lists Pinned, Changed and Recent sections, `⌃T` pins the highlighted file, `SPC 1` to `SPC 4` open the pins in order and say so when a slot is empty, and pins come back after a restart.
  """

  use Minga.Test.EditorCase, async: true

  alias MingaEditor.Handlers.SessionHandler
  alias MingaEditor.Shell.Traditional.{ActMenu, ActMenuWorkflow}
  alias MingaEditor.State.Pins

  setup do
    dir = Minga.Test.TempDir.create!()
    root = Path.join(dir, "project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule P.MixProject do\nend\n")
    File.write!(Path.join(root, "lib/a.ex"), "alpha\n")
    File.write!(Path.join(root, "lib/b.ex"), "bravo\n")
    %{root: root, sessions: Path.join(dir, "sessions")}
  end

  defp open_project(ctx, opts \\ []) do
    start_editor(
      "",
      Keyword.merge(
        [
          empty: true,
          project_root: ctx.root,
          session_dir: ctx.sessions,
          home: [place: :project, recents: [], git: nil],
          rendering: :disabled
        ],
        opts
      )
    )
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
