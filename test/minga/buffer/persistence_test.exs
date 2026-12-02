defmodule Minga.Buffer.PersistenceTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Document
  alias Minga.Buffer.Persistence
  alias Minga.Buffer.Persistence.SystemFileSystem
  alias Minga.Buffer.SaveState
  alias Minga.Buffer.State, as: BufState
  alias Minga.Buffer.State.LocalPersistence

  @moduletag :tmp_dir

  test "load_content returns scratch content when no file path is set" do
    assert Persistence.load_content(:local, nil, "scratch") == {:ok, "scratch", nil, {nil, nil}}
  end

  test "load_content treats missing files as new empty buffers", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "missing.txt")

    assert Persistence.load_content(:local, path, "ignored") == {:ok, "", path, {nil, nil}}
  end

  test "load_content rejects a missing file when the caller requires an existing one",
       %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "missing.txt")

    assert Persistence.load_content(:local, path, "", false) == {:error, :enoent}
  end

  test "write creates parent directories and read returns the written content", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join([tmp_dir, "nested", "dir", "file.txt"])
    state = local_state()

    assert Persistence.write_content(state, path, "hello") == :ok
    assert Persistence.read_content(state, path) == {:ok, "hello"}
    assert {_mtime, 5} = Persistence.file_metadata(state, path)
  end

  test "exclusive creation preserves a destination that already exists", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "existing.txt")
    File.write!(path, <<0, 1, 2, 255>>)
    state = local_state()

    assert Persistence.write_content(state, path, "replacement", :exclusive_create) ==
             {:error, :eexist}

    assert File.read!(path) == <<0, 1, 2, 255>>
  end

  test "exclusive creation creates a destination exactly once", %{tmp_dir: tmp_dir} do
    path = Path.join([tmp_dir, "new", "created.txt"])
    state = local_state()

    assert :ok = Persistence.write_content(state, path, <<0, 255>>, :exclusive_create)
    assert File.read!(path) == <<0, 255>>

    assert Persistence.write_content(state, path, "later", :exclusive_create) ==
             {:error, :eexist}

    assert File.read!(path) == <<0, 255>>
  end

  test "changed_since_saved? ignores metadata drift when saved content still matches", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "same.txt")
    File.write!(path, "base")
    {mtime, size} = Persistence.file_metadata(:local, path)

    state = saved_state(path, "base", mtime, size)

    assert Persistence.changed_since_saved?(state, mtime + 10, size) == false
  end

  test "changed_since_saved? detects same-size content drift", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "changed.txt")
    File.write!(path, "base")
    {mtime, size} = Persistence.file_metadata(:local, path)

    state = saved_state(path, "base", mtime, size)
    File.write!(path, "diff")

    assert Persistence.changed_since_saved?(state, mtime, size) == true
  end

  test "load_content rejects binary (non-UTF-8) files", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "image.png")
    File.write!(path, <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0>>)

    assert Persistence.load_content(:local, path, "") == {:error, :binary_file}
  end

  test "load_content accepts valid UTF-8 files", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "valid.txt")
    File.write!(path, "hello 🌍")

    assert {:ok, "hello 🌍", ^path, {_mtime, _size}} = Persistence.load_content(:local, path, "")
  end

  defp saved_state(path, content, mtime, size) do
    %BufState{
      document: Document.new(content),
      file_path: path,
      save_state: SaveState.loaded(path, {mtime, size}, content)
    }
  end

  defp local_state do
    %BufState{
      document: Document.new(""),
      storage: :local,
      local_persistence: LocalPersistence.new([], SystemFileSystem)
    }
  end
end
