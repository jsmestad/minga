defmodule MingaEditor.StartupDirectoryTest do
  @moduledoc """
  `minga <dir>` at a subdirectory of a project opens the project (its root is the nearest marker above) with the file finder already narrowed to that subdirectory (#4057, #4056 AC3). Retired startup choices are named in `*Messages*`.
  """

  # The legacy-path regression gives startup a private XDG data directory.
  use Minga.Test.EditorCase, async: false

  alias Minga.Session.StagedDraft
  alias Minga.Session.StagedDrafts
  alias MingaEditor.Startup

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    File.mkdir_p!(Path.join(root, "lib/agent"))
    File.write!(Path.join(root, "mix.exs"), "defmodule P.MixProject do\nend\n")
    File.write!(Path.join(root, "lib/agent/session.ex"), "session\n")
    %{root: root}
  end

  test "a subdirectory start opens the file finder narrowed to that subdirectory", ctx do
    editor =
      start_editor("",
        empty: true,
        project_root: ctx.root,
        startup_directory: Path.join(ctx.root, "lib/agent"),
        rendering: :disabled
      )

    assert picker_state(editor).query == "lib/agent/"
  end

  test "the project root itself opens no finder", ctx do
    editor =
      start_editor("",
        empty: true,
        project_root: ctx.root,
        startup_directory: ctx.root,
        rendering: :disabled
      )

    assert picker_state(editor) == nil
  end

  test "each ignored startup flag gets one line in *Messages*" do
    assert [editor_note, context_note] =
             Startup.retired_startup_notes(["--editor", "--no-context"])

    assert editor_note =~ "--editor is no longer needed"
    assert context_note =~ "--no-context is no longer needed"
    assert Startup.retired_startup_notes([]) == []
  end

  test "startup names legacy staged work once without applying or deleting it", %{
    tmp_dir: dir,
    root: root
  } do
    previous_data_home = System.get_env("XDG_DATA_HOME")

    on_exit(fn ->
      if previous_data_home,
        do: System.put_env("XDG_DATA_HOME", previous_data_home),
        else: System.delete_env("XDG_DATA_HOME")
    end)

    System.put_env("XDG_DATA_HOME", dir)
    store = StagedDrafts.dir()
    relative = "review.txt"
    file = Path.join(root, relative)
    File.write!(file, "original\n")

    assert :ok =
             StagedDrafts.write(
               root,
               "old-view",
               1,
               StagedDraft.new(relative, "original\n", "staged\n")
             )

    draft = StagedDrafts.draft_file(root, "old-view", relative)
    saved_bytes = File.read!(draft)

    ctx = start_editor("original\n", file_path: file, project_root: root, rendering: :disabled)
    send(ctx.editor, {:minga_input, {:ready, ctx.width, ctx.height}})

    messages = editor_state(ctx).render.message_store.rows |> :gb_trees.values()

    assert [%{text: text}] =
             Enum.filter(
               messages,
               &String.starts_with?(&1.text, "Staged edits from an older Minga")
             )

    assert text =~ store
    assert buffer_content(ctx) == "original\n"
    assert File.read!(file) == "original\n"
    assert File.read!(draft) == saved_bytes
  end
end
