defmodule Minga.LSP.BufferEditTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.LSP.BufferEdit

  test "does not replace more recent buffer content with edits against an older snapshot" do
    buffer = start_supervised!({Buffer.Process, content: "old_name\n"})
    snapshot = Buffer.text_snapshot(buffer)
    Buffer.insert_text(buffer, "local_")

    edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 8}
        },
        "newText" => "new_name"
      }
    ]

    assert {:error, :stale} = BufferEdit.apply(buffer, snapshot, edits, :utf16, :lsp)
    assert Buffer.content(buffer) == "local_old_name\n"
  end

  test "does not replace a snapshot after the same content version returns through undo" do
    buffer = start_supervised!({Buffer.Process, content: "old_name\n"})
    snapshot = Buffer.text_snapshot(buffer)
    Buffer.insert_text(buffer, "local_")
    Buffer.undo(buffer)
    assert Buffer.version(buffer) == snapshot.version
    assert {_, sequence} = Buffer.sync_revision(buffer)
    assert sequence > snapshot.sequence

    edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 8}
        },
        "newText" => "new_name"
      }
    ]

    assert {:error, :stale} = BufferEdit.apply(buffer, snapshot, edits, :utf16, :lsp)
    assert Buffer.content(buffer) == "old_name\n"
  end

  @tag :tmp_dir
  test "does not replace a snapshot when the same buffer begins visiting another file", %{
    tmp_dir: dir
  } do
    original = Path.join(dir, "source.ex")
    retargeted = Path.join(dir, "target.ex")
    File.write!(original, "old_name\n")
    buffer = start_supervised!({Buffer.Process, file_path: original, content: "old_name\n"})
    snapshot = Buffer.text_snapshot(buffer)
    assert :ok = Buffer.save_as(buffer, retargeted)
    assert Buffer.sync_revision(buffer) == {snapshot.version, snapshot.sequence}
    assert Buffer.file_path(buffer) == retargeted

    edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 8}
        },
        "newText" => "new_name"
      }
    ]

    assert {:error, :stale} = BufferEdit.apply(buffer, snapshot, edits, :utf16, :lsp)
    assert Buffer.content(buffer) == "old_name\n"
    assert File.read!(retargeted) == "old_name\n"
  end
end
