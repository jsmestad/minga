defmodule MingaEditor.UI.Picker.MatchEffectTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Project.Root
  alias MingaEditor.ResultList
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.{FilesystemCandidate, Item, MatchEffect, ProjectFileCandidate}

  @moduletag :tmp_dir

  test "export includes matches beyond the navigation limit, but not nonmatches", %{tmp_dir: dir} do
    {:ok, root} = Root.directory(dir)
    names = for i <- 101..301, do: "retry_#{i}.txt"

    items =
      for name <- ["unrelated.txt" | names] do
        File.write!(Path.join(dir, name), "")
        {:ok, candidate} = ProjectFileCandidate.new(root, name)
        %Item{id: candidate, label: name}
      end

    picker = items |> Picker.new(title: "Find file") |> Picker.filter("retry")
    assert Picker.count(picker) < length(names)
    assert {:ok, {:result_list, _list, content}} = run(picker, :project_files, :export)
    assert content |> String.split("\n") |> Enum.sort() == names
  end

  test "directory export and Quickfix use the match text and omit matching folders", %{
    tmp_dir: dir
  } do
    file = Path.join(dir, "retry_file.txt")
    folder = Path.join(dir, "retry_folder")
    other = Path.join(dir, "other.txt")
    File.write!(file, "")
    File.mkdir!(folder)
    File.write!(other, "")
    identity = make_ref()

    items =
      for {path, kind, label} <- [
            {file, :file, "Matching file"},
            {folder, :directory, "Matching folder"},
            {other, :file, "Other file"}
          ] do
        %Item{
          id: FilesystemCandidate.new(identity, dir, path, kind),
          label: label,
          search_text: Path.basename(path)
        }
      end

    picker =
      items
      |> Picker.new(title: "Find file")
      |> Picker.filter_with_match_query(Path.join(dir, "retry"), "retry")

    assert {:ok, {:result_list, exported, ^file}} = run(picker, :directory_files, :export)

    assert [{^file, {0, 0}, {:picker_file, %FilesystemCandidate{kind: :file}}}] =
             ResultList.targets(exported)

    assert {:ok, {:result_list, quickfix, nil}} = run(picker, :directory_files, :quickfix)
    assert ResultList.targets(quickfix) == ResultList.targets(exported)
  end

  test "search export refuses to capture the wrong line after an open buffer shifts", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "target.txt")
    File.write!(path, "zero\nneedle\nlast\n")
    buffer = start_supervised!({Buffer, file_path: path})
    item = %Item{id: %{file: path, line: 2, col: 0, text: "needle"}, label: "target.txt:2"}
    picker = Picker.new([item], title: "Search project")

    :ok = Buffer.move_to(buffer, {0, 0})
    :ok = Buffer.insert_text(buffer, "inserted\n")

    assert {:error, "Could not resolve target.txt:2; no matches were applied"} =
             run(picker, :locations, :export)

    assert Buffer.content(buffer) == "inserted\nzero\nneedle\nlast\n"
  end

  defp run(picker, kind, action) do
    source = {1, 1, 0, Picker.selected_item(picker), {kind, picker, Picker.match_count(picker)}}
    MatchEffect.run(MatchEffect.new(source, action))
  end
end
