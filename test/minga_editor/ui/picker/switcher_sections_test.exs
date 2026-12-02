defmodule MingaEditor.UI.Picker.SwitcherSectionsTest do
  use ExUnit.Case, async: true

  alias Minga.Project.Root
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.ProjectFileCandidate
  alias MingaEditor.UI.Picker.SwitcherSections

  @root "/p"
  @now 1_000_000

  defp input(overrides) do
    Map.merge(
      %{
        root: @root,
        pins: [],
        buffers: [],
        minga: [],
        recent: [],
        missing: MapSet.new(),
        files: [],
        now: @now
      },
      Map.new(overrides)
    )
  end

  defp buffer(path, opts \\ []) do
    %{
      pid: Keyword.get(opts, :pid, self()),
      path: path,
      name: Keyword.get(opts, :name, path && Path.basename(path)),
      dirty?: Keyword.get(opts, :dirty?, false)
    }
  end

  defp task(title, state, files),
    do: %{task: %{id: title, title: title, state: state}, files: files}

  # Candidates are built against a root value directly: the sections only read its path.
  defp file(relative) do
    root = %Root{kind: :directory, path: @root}
    {:ok, candidate} = ProjectFileCandidate.new(root, relative, 1)
    %Item{id: candidate, label: Path.basename(relative), search_text: relative}
  end

  defp rows(overrides), do: overrides |> input() |> SwitcherSections.build()
  defp summary(items), do: Enum.map(items, &{header(&1), &1.label})

  # The section, and the task sub-header inside it when there is one.
  defp header(%Item{group: group, subgroup: nil}), do: group
  defp header(%Item{group: group, subgroup: subgroup}), do: "#{group} / #{subgroup}"

  test "sections come in the order pinned, changed (yours, then Minga's by task), recent, files" do
    items =
      rows(
        pins: ["/p/lib/pinned.ex"],
        buffers: [buffer("/p/lib/dirty.ex", dirty?: true), buffer("/p/lib/open.ex")],
        minga: [task("Fix the limit", "working", [{"/p/lib/limit.ex", 2}])],
        recent: [{"/p/lib/seen.ex", @now - 120}],
        files: [file("lib/other.ex")]
      )

    assert summary(items) == [
             {"Pinned", "pinned.ex"},
             {"Changed", "dirty.ex"},
             {"Changed / Minga · Fix the limit · working", "limit.ex"},
             {"Recent", "seen.ex"},
             {"Recent", "open.ex"},
             {"Files", "other.ex"}
           ]
  end

  test "a file is listed once, in the first section that fits it" do
    items =
      rows(
        pins: ["/p/a.ex"],
        buffers: [
          buffer("/p/a.ex", dirty?: true),
          buffer("/p/b.ex", dirty?: true),
          buffer("/p/y.ex", dirty?: true)
        ],
        minga: [task("T", "done", [{"/p/a.ex", 1}, {"/p/b.ex", 1}, {"/p/m.ex", 1}])],
        recent: [{"/p/a.ex", @now}, {"/p/b.ex", @now}, {"/p/m.ex", @now}, {"/p/c.ex", @now}],
        files: [file("a.ex"), file("b.ex"), file("c.ex"), file("d.ex"), file("m.ex")]
      )

    assert summary(items) == [
             {"Pinned", "a.ex"},
             {"Changed", "y.ex"},
             {"Changed / Minga · T · done", "b.ex"},
             {"Changed / Minga · T · done", "m.ex"},
             {"Recent", "c.ex"},
             {"Files", "d.ex"}
           ]
  end

  test "a file with Minga's changes stays under its task when it also has unsaved edits" do
    [item] =
      rows(
        buffers: [buffer("/p/a.ex", dirty?: true)],
        minga: [task("T", "working", [{"/p/a.ex", 2}])]
      )

    assert {header(item), item.annotation} ==
             {"Changed / Minga · T · working", "2 changes · unsaved"}
  end

  test "pinned rows name their key, in slot order" do
    items = rows(pins: ["/p/z.ex", "/p/a.ex", "/p/m.ex"])

    assert Enum.map(items, &{&1.annotation, &1.label}) == [
             {"SPC 1", "z.ex"},
             {"SPC 2", "a.ex"},
             {"SPC 3", "m.ex"}
           ]
  end

  test "a pinned file with unsaved edits says so and stays in Pinned" do
    [item] = rows(pins: ["/p/a.ex"], buffers: [buffer("/p/a.ex", dirty?: true)])

    assert {item.group, item.annotation} == {"Pinned", "unsaved · SPC 1"}
  end

  test "a pinned file that no longer exists is still listed, marked as gone" do
    [gone, kept] = rows(pins: ["/p/gone.ex", "/p/kept.ex"], missing: MapSet.new(["/p/gone.ex"]))

    assert gone.status.text == "gone"
    assert kept.status == nil
  end

  test "changed rows are the buffers with unsaved edits, with or without a file" do
    untitled = buffer(nil, name: "[no file]", dirty?: true)
    items = rows(buffers: [buffer("/p/clean.ex"), buffer("/p/dirty.ex", dirty?: true), untitled])

    assert [
             %Item{id: {:file, "/p/dirty.ex"}, group: "Changed", annotation: "unsaved"},
             %Item{id: {:buffer, _pid}, label: "[no file]", group: "Changed"},
             %Item{id: {:file, "/p/clean.ex"}, group: "Recent"}
           ] = items
  end

  test "Minga's changes are listed under Changed with a sub-header per task, in task order, with how many changes each file holds" do
    items =
      rows(
        minga: [
          task("Show the plan limit", "working", [{"/p/a.ex", 2}, {"/p/b.ex", 1}]),
          task("Update the docs", "done", [{"/p/docs/c.md", 3}]),
          task("Not started", "", [{"/p/d.ex", 1}])
        ]
      )

    assert Enum.map(items, &{header(&1), &1.label, &1.annotation}) == [
             {"Changed / Minga · Show the plan limit · working", "a.ex", "2 changes"},
             {"Changed / Minga · Show the plan limit · working", "b.ex", "1 change"},
             {"Changed / Minga · Update the docs · done", "c.md", "3 changes"},
             {"Changed / Minga · Not started", "d.ex", "1 change"}
           ]
  end

  test "a file two tasks changed is listed under the first task only" do
    items =
      rows(minga: [task("One", "done", [{"/p/a.ex", 1}]), task("Two", "done", [{"/p/a.ex", 1}])])

    assert summary(items) == [{"Changed / Minga · One · done", "a.ex"}]
  end

  test "recent rows show how long ago the file was visited" do
    items =
      rows(
        recent: [
          {"/p/a.ex", @now - 5},
          {"/p/b.ex", @now - 125},
          {"/p/c.ex", @now - 7_300},
          {"/p/d.ex", @now - 200_000},
          {"/p/e.ex", nil}
        ]
      )

    assert Enum.map(items, & &1.annotation) == ["now", "2 min", "2 h", "2 d", nil]
  end

  test "every open buffer is listed, however many closed files were visited more recently" do
    closed = for n <- 1..20, do: {"/p/closed_#{n}.ex", @now - n}
    items = rows(recent: closed ++ [{"/p/open.ex", @now - 99}], buffers: [buffer("/p/open.ex")])

    labels = Enum.map(items, & &1.label)
    assert "open.ex" in labels
    assert length(labels) == 9
    assert "closed_8.ex" in labels
    refute "closed_9.ex" in labels
  end

  test "project files alone have no section header" do
    items = rows(files: [file("lib/a.ex"), file("lib/b.ex")])

    assert summary(items) == [{nil, "a.ex"}, {nil, "b.ex"}]
  end

  test "rows describe a file by its directory inside the project, and search by its relative path" do
    [nested, top, outside] = rows(pins: ["/p/lib/deep/a.ex", "/p/top.ex", "/elsewhere/x.ex"])

    assert {nested.description, nested.search_text} == {"lib/deep", "lib/deep/a.ex"}
    assert {top.description, top.search_text} == {"", "top.ex"}
    assert outside.search_text == "/elsewhere/x.ex"
  end

  test "outside a project, paths are shown whole" do
    [item] = rows(root: nil, buffers: [buffer("/tmp/a.ex")])

    assert {item.description, item.search_text} == {"/tmp", "/tmp/a.ex"}
  end

  test "an empty switcher has no rows" do
    assert rows([]) == []
  end
end
