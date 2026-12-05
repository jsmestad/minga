defmodule MingaEditor.OpenInFocusedWindowTest do
  @moduledoc """
  Every way of opening a file shows it in the focused window and leaves the rest of the split layout alone, as in Vim: `:e`, the `SPC ,` switcher, a pin, the file tree and an LSP jump. The editor has one window tree, so no open adds a tab.
  """

  use Minga.Test.EditorCase, async: true

  alias MingaEditor.State.Pins
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule P.MixProject do\nend\n")

    for name <- ~w(a b c) do
      File.write!(Path.join(root, "lib/#{name}.ex"), "#{name} first\n#{name} second\n")
    end

    %{root: root, sessions: Path.join(dir, "sessions")}
  end

  defp open_project(ctx, opts) do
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

  defp path(ctx, name), do: Path.join(ctx.root, "lib/#{name}.ex")

  # Opens a.ex, splits it, and opens b.ex in the new left-hand window, which `:vsplit` focuses as in Vim.
  defp split_editor(ctx, opts \\ []) do
    editor = open_project(ctx, opts)
    send_keys_sync(editor, ":e #{path(ctx, "a")}<CR>")
    send_keys_sync(editor, ":vsplit<CR>")
    send_keys_sync(editor, ":e #{path(ctx, "b")}<CR>")
    editor
  end

  # The file each window shows, in the tree's left-to-right order, and the file the focused window shows.
  defp layout(editor) do
    windows = editor_state(editor).workspace.windows

    shown =
      for id <- MingaEditor.WindowTree.leaves(windows.tree) do
        {:ok, %{content: {:buffer, pid}}} = Windows.fetch(windows, id)
        Path.basename(Minga.Buffer.file_path(pid))
      end

    {shown, Path.basename(Minga.Buffer.file_path(editor_state(editor).workspace.buffers.active))}
  end

  defp tab_count(editor), do: TabBar.count(editor_state(editor).shell_runtime.state.tab_bar)

  defp pick(editor, name) do
    index =
      Enum.find_index(picker_state(editor).items, fn
        %{id: {:file, path}} -> Path.basename(path) == name
        _other -> false
      end)

    for _ <- 1..index//1, do: send_keys_sync(editor, "<C-j>")
    send_keys_sync(editor, "<CR>")
  end

  test ":e shows the file in the focused window and keeps the split", ctx do
    editor = split_editor(ctx)
    assert layout(editor) == {["b.ex", "a.ex"], "b.ex"}

    send_keys_sync(editor, ":e #{path(ctx, "c")}<CR>")
    assert layout(editor) == {["c.ex", "a.ex"], "c.ex"}
    assert tab_count(editor) == 1
  end

  test ":e of a file already open but not shown brings it into the focused window", ctx do
    editor = split_editor(ctx)
    send_keys_sync(editor, ":e #{path(ctx, "c")}<CR>")

    send_keys_sync(editor, ":e #{path(ctx, "b")}<CR>")
    assert layout(editor) == {["b.ex", "a.ex"], "b.ex"}

    # The right window's file opens on the left too, as `:e` of a shown file does in Vim.
    send_keys_sync(editor, ":e #{path(ctx, "a")}<CR>")
    assert layout(editor) == {["a.ex", "a.ex"], "a.ex"}
  end

  test "the SPC , switcher opens its file in the focused window and keeps the split", ctx do
    editor = split_editor(ctx)
    send_keys_sync(editor, ":e #{path(ctx, "c")}<CR>")
    send_keys_sync(editor, ":e #{path(ctx, "b")}<CR>")

    send_keys_sync(editor, "<Space>,")
    await_picker_fetch(editor)
    pick(editor, "c.ex")

    assert layout(editor) == {["c.ex", "a.ex"], "c.ex"}
    assert tab_count(editor) == 1
  end

  test "a pin opens in the focused window and keeps the split", ctx do
    editor = split_editor(ctx)

    :sys.replace_state(editor.editor, fn state ->
      MingaEditor.State.put_pins(state, Pins.restore(ctx.root, [path(ctx, "c")]))
    end)

    send_keys_sync(editor, "<Space>1")
    assert layout(editor) == {["c.ex", "a.ex"], "c.ex"}
  end

  test "a pin to a file that is open but not shown brings it into the focused window", ctx do
    editor = split_editor(ctx)
    send_keys_sync(editor, ":e #{path(ctx, "c")}<CR>")

    :sys.replace_state(editor.editor, fn state ->
      MingaEditor.State.put_pins(state, Pins.restore(ctx.root, [path(ctx, "b")]))
    end)

    send_keys_sync(editor, "<Space>1")
    assert layout(editor) == {["b.ex", "a.ex"], "b.ex"}
  end

  test "clicking a file in the file tree opens it in the focused window and keeps the split",
       ctx do
    editor = split_editor(ctx)
    c = path(ctx, "c")

    # A click on a tree row activates its entry, which is what Enter on the row does too.
    :sys.replace_state(editor.editor, fn state ->
      tree = Minga.Project.FileTree.new(ctx.root) |> Minga.Project.FileTree.reveal(c)
      entry = Enum.find(Minga.Project.FileTree.visible_entries(tree), &(&1.path == c))
      MingaEditor.Commands.FileTree.activate_entry(state, tree, entry, :primary)
    end)

    assert layout(editor) == {["c.ex", "a.ex"], "c.ex"}
    assert tab_count(editor) == 1
  end

  test "an already-resolved byte location opens in the focused window and keeps the split", ctx do
    editor = split_editor(ctx)
    uri = Minga.LSP.SyncServer.path_to_uri(path(ctx, "c"))
    File.write!(path(ctx, "c"), "first\n😀c second\n")

    :sys.replace_state(editor.editor, fn state ->
      MingaEditor.LspActions.open_location(state, uri, 1, 4)
    end)

    assert layout(editor) == {["c.ex", "a.ex"], "c.ex"}
    assert Minga.Buffer.cursor(active_buffer(editor)) == {1, 4}
    assert active_content(editor) == "first\n😀c second\n"
  end
end
