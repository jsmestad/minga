defmodule Minga.Buffer.RendererAPITest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.RenderRevision
  alias Minga.Buffer.RenderSnapshot
  alias Minga.Buffer.RendererConsume
  alias Minga.Core.Decorations

  test "renderer consume atomically returns lineage metadata and advances only renderer" do
    buffer = start_supervised!({Buffer, content: "one\ntwo"})
    first = Buffer.renderer_consume(buffer)

    assert %RendererConsume{version: 0, line_count: 2, change_sequence: 0, changes: {:ok, []}} =
             first

    :ok = Buffer.move_to(buffer, {0, 3})
    :ok = Buffer.insert_text(buffer, "\nnew")

    assert %RendererConsume{version: 1, line_count: 3, change_sequence: 1, changes: {:ok, [_]}} =
             Buffer.renderer_consume(buffer)

    assert {:ok, []} = Buffer.consume_edit_deltas(buffer, :renderer)
  end

  @tag :tmp_dir
  test "publishes one monotonic revision across batched edits, undo, replacement and open", %{
    tmp_dir: directory
  } do
    buffer = start_supervised!({Buffer, content: "one\ntwo"})
    %RenderSnapshot{revision_handle: handle} = Buffer.render_snapshot(buffer, 0, 0)

    assert :ok = Buffer.shift_lines(buffer, 0, 1, {:indent, "  "})
    assert {:ok, 2} = RenderRevision.read(handle, buffer)

    assert :ok = Buffer.undo(buffer)
    assert {:ok, undone} = RenderRevision.read(handle, buffer)
    assert undone > 2

    assert %RenderSnapshot{version: 0, change_sequence: ^undone, revision_handle: ^handle} =
             Buffer.render_snapshot(buffer, 0, 0)

    assert :ok = Buffer.redo(buffer)
    assert {:ok, redone} = RenderRevision.read(handle, buffer)
    assert redone > undone

    assert :ok = Buffer.commit_snapshot(buffer, Minga.Buffer.Document.new("replacement"))
    committed = redone + 1
    assert {:ok, ^committed} = RenderRevision.read(handle, buffer)

    path = Path.join(directory, "opened.txt")
    File.write!(path, "different\nfile")
    assert :ok = Buffer.open(buffer, path)
    opened = committed + 1
    assert {:ok, ^opened} = RenderRevision.read(handle, buffer)

    Buffer.renderer_consume(buffer)
    assert :ok = Buffer.move_to(buffer, {1, 0})
    assert {:ok, ^opened} = RenderRevision.read(handle, buffer)

    assert %RenderSnapshot{change_sequence: ^opened, revision_handle: ^handle} =
             Buffer.render_snapshot(buffer, 0, 0)
  end

  test "renderer consume returns one bounded changed snapshot with no Document" do
    buffer = start_supervised!({Buffer, content: "zero\none\ntwo\nthree"})
    _initial = Buffer.renderer_consume(buffer)

    :ok = Buffer.move_to(buffer, {2, 0})
    :ok = Buffer.insert_text(buffer, "changed ")

    assert %RendererConsume{
             version: 1,
             changes: {:ok, [_]},
             snapshot:
               %RenderSnapshot{first_line: 2, lines: ["changed two"], version: 1} = snapshot
           } = Buffer.renderer_consume(buffer)

    refute Map.has_key?(Map.from_struct(snapshot), :document)
  end

  test "retry consume snapshots a prior pending range and a second edit as separate ranges" do
    buffer = start_supervised!({Buffer, content: "zero\none\ntwo\nthree\nfour"})
    _initial = Buffer.renderer_consume(buffer)

    :ok = Buffer.move_to(buffer, {1, 0})
    :ok = Buffer.insert_text(buffer, "A")

    assert %RendererConsume{snapshot: %RenderSnapshot{first_line: 1, lines: ["Aone"]}} =
             Buffer.renderer_consume(buffer)

    :ok = Buffer.move_to(buffer, {3, 0})
    :ok = Buffer.insert_text(buffer, "B")

    assert %RendererConsume{
             version: 2,
             changes: {:ok, [_]},
             snapshot: %RenderSnapshot{
               first_line: 1,
               lines: ["Aone"],
               extra_ranges: [{3, 14, ["Bthree"]}],
               version: 2
             }
           } = Buffer.renderer_consume(buffer, [{1, 1}])
  end

  test "retry range follows pending content shifted by a structural edit" do
    buffer = start_supervised!({Buffer, content: "zero\none\ntwo\nthree\nfour"})
    _initial = Buffer.renderer_consume(buffer)

    :ok = Buffer.move_to(buffer, {3, 0})
    :ok = Buffer.insert_text(buffer, "X")

    assert %RendererConsume{snapshot: %RenderSnapshot{first_line: 3, lines: ["Xthree"]}} =
             Buffer.renderer_consume(buffer)

    :ok = Buffer.move_to(buffer, {0, 0})
    :ok = Buffer.insert_text(buffer, "new\n")

    assert %RendererConsume{
             snapshot: %RenderSnapshot{
               first_line: 0,
               lines: ["new", "zero"],
               extra_ranges: [{4, 17, ["Xthree"]}]
             }
           } = Buffer.renderer_consume(buffer, [{3, 3}])
  end

  test "two edits far apart in one consume are read as two ranges, without the lines between" do
    content = Enum.map_join(0..999, "\n", &"line #{&1}")
    buffer = start_supervised!({Buffer, content: content})
    _initial = Buffer.renderer_consume(buffer)

    :ok = Buffer.move_to(buffer, {10, 0})
    :ok = Buffer.insert_text(buffer, "above\n")
    :ok = Buffer.move_to(buffer, {900, 0})
    :ok = Buffer.insert_text(buffer, "below\n")

    assert %RendererConsume{
             changes: {:ok, [_, _]},
             snapshot: %RenderSnapshot{
               first_line: 10,
               lines: ["above", "line 10"],
               extra_ranges: [{900, _offset, ["below", "line 899"]}]
             }
           } = Buffer.renderer_consume(buffer)
  end

  test "edits on touching lines are read as one range" do
    buffer = start_supervised!({Buffer, content: "zero\none\ntwo\nthree"})
    _initial = Buffer.renderer_consume(buffer)

    :ok = Buffer.move_to(buffer, {1, 0})
    :ok = Buffer.insert_text(buffer, "A")
    :ok = Buffer.move_to(buffer, {2, 0})
    :ok = Buffer.insert_text(buffer, "B")

    assert %RendererConsume{
             snapshot: %RenderSnapshot{first_line: 1, lines: ["Aone", "Btwo"], extra_ranges: []}
           } = Buffer.renderer_consume(buffer)
  end

  test "version-checked range fetch returns no Document and rejects an intervening edit" do
    buffer = start_supervised!({Buffer, content: "zero\none\ntwo\nthree"})
    consume = Buffer.renderer_consume(buffer)

    assert {:ok, %RenderSnapshot{lines: ["one", "two"], first_line: 1} = view} =
             Buffer.render_lines(buffer, consume.version, 1, 2)

    refute Map.has_key?(Map.from_struct(view), :document)
    assert :erlang.external_size(view) < 10_000

    :ok = Buffer.insert_text(buffer, "changed")
    assert :stale = Buffer.render_lines(buffer, consume.version, 1, 2)
  end

  test "Keep changes the authored gutter lease without a text resnapshot or edit delta" do
    buffer = start_supervised!({Buffer, content: "one\ntwo"}, id: :reviewed)
    other = start_supervised!({Buffer, content: "one\ntwo"}, id: :other)
    source = EditSource.minga("task", "step")
    assert :ok = Buffer.apply_edit(buffer, 0, 0, 0, 2, "ONE", source)
    assert :ok = Buffer.apply_edit(other, 0, 0, 0, 2, "ONE", source)

    before = Buffer.renderer_consume(buffer)

    assert {:ok, [{:text, _group, {0, 0}, 0}]} =
             Buffer.render_review_regions(buffer, before.review_lease, [{0, 0}])

    assert {:ok, []} = Buffer.render_review_regions(buffer, before.review_lease, [{1, 1}])
    assert :stale = Buffer.render_review_regions(other, before.review_lease, [{0, 0}])

    assert {:ok, target, {:minga, "task"}, 1} = Buffer.prepare_review(buffer, :latest)
    assert :ok = Buffer.decide_review(buffer, target, :keep)

    assert %RendererConsume{changes: {:ok, []}, snapshot: nil} =
             kept = Buffer.renderer_consume(buffer)

    assert kept.version == before.version
    assert kept.change_sequence == before.change_sequence
    assert :stale = Buffer.render_review_regions(buffer, before.review_lease, [{0, 0}])

    assert {:ok, [{:kept, {0, 0}, 0}]} =
             Buffer.render_review_regions(buffer, kept.review_lease, [{0, 0}])
  end

  test "task review offers precise locations and cannot decide an obsolete unit" do
    buffer = start_supervised!({Buffer, content: "abc\nmiddle\nend\n"})

    edit = fn position, length, text, source ->
      assert {:ok, _} =
               Minga.Buffer.Process.replace_byte_range_if_version(
                 buffer,
                 Buffer.version(buffer),
                 position,
                 length,
                 text,
                 source
               )
    end

    source = EditSource.minga("task", "one step")
    edit.({0, 0}, 3, "ABC", source)
    edit.({2, 0}, 3, "END", source)

    assert {[{unit, offered, [{{0, 0}, {0, 3}}, {{2, 0}, {2, 3}}], {false, {2, 2, 2}, _}}], all,
            {0, 0, _}} =
             Buffer.task_review_entries(buffer, "task")

    assert {:ok, "abc\nmiddle\nend\n", "ABC\nmiddle\nEND\n"} =
             Buffer.preview_review(buffer, offered)

    version = Buffer.version(buffer)

    assert {:ok, ^version,
            [
              %{type: :modified, start_line: 0, count: 1, old_start: 0, old_lines: ["abc"]},
              %{type: :modified, start_line: 2, count: 1, old_start: 2, old_lines: ["end"]}
            ]} = Buffer.review_source_hunks(buffer, offered)

    assert :ok = Buffer.review_offer_current(buffer, version, offered)

    assert Buffer.content(buffer) == "ABC\nmiddle\nEND\n"

    assert {[], nil, {0, 0, _}} = Buffer.task_review_entries(buffer, "different")
    edit.({1, 0}, 6, "MIDDLE", EditSource.minga("other", "one"))
    assert {:error, :stale_review} = Buffer.preview_review(buffer, offered)
    assert {:error, :stale_review} = Buffer.review_source_hunks(buffer, offered)
    assert {:error, :stale_review} = Buffer.decide_review(buffer, offered, :keep)

    assert {:error, :stale_review} = Buffer.decide_review(buffer, all, :keep)
    assert {[{^unit, fresh, _, _}], _, {0, 0, _}} = Buffer.task_review_entries(buffer, "task")
    assert :ok = Buffer.decide_review(buffer, fresh, :keep)
    assert {[], nil, {1, 0, {{2, 2}, {0, 0, 0}}}} = Buffer.task_review_entries(buffer, "task")

    assert {[{_, _, [{{1, 0}, {1, 6}}], {false, {1, 1, 1}, _}}], _, {0, 0, _}} =
             Buffer.task_review_entries(buffer, "other")

    assert Buffer.content(buffer) == "ABC\nMIDDLE\nEND\n"
  end

  test "a task's aggregate offer keeps its distinct units together" do
    buffer = start_supervised!({Buffer, content: "abc\nmiddle\nend"})
    assert :ok = Buffer.apply_edit(buffer, 0, 0, 0, 2, "ABC", EditSource.minga("task", "first"))
    assert :ok = Buffer.apply_edit(buffer, 2, 0, 2, 2, "END", EditSource.minga("task", "second"))
    assert {[_, _], all, {0, 0, _}} = Buffer.task_review_entries(buffer, "task")
    assert :ok = Buffer.decide_review(buffer, all, :keep)
    assert {[], nil, {2, 0, {{2, 2}, {0, 0, 0}}}} = Buffer.task_review_entries(buffer, "task")
    assert Buffer.content(buffer) == "ABC\nmiddle\nEND"
  end

  test "a review unit counts one touched line even with two edits and unrelated human text" do
    buffer = start_supervised!({Buffer, content: "first middle last"})
    source = EditSource.minga("task", "both ends")
    assert :ok = Buffer.apply_edit(buffer, 0, 0, 0, 4, "FIRST", source)
    assert :ok = Buffer.apply_edit(buffer, 0, 13, 0, 16, "LAST", source)
    assert :ok = Buffer.move_to(buffer, {0, 6})
    assert :ok = Buffer.insert_text(buffer, "your ")

    assert {[{_, target, _, {false, {1, 1, 1}, _}}], _, _} =
             Buffer.task_review_entries(buffer, "task")

    assert {:ok, "first your middle last", "FIRST your middle LAST"} =
             Buffer.preview_review(buffer, target)

    version = Buffer.version(buffer)

    assert {:ok, ^version,
            [%{type: :modified, start_line: 0, count: 1, old_lines: ["first your middle last"]}]} =
             Buffer.review_source_hunks(buffer, target)

    assert :ok = Buffer.decide_review(buffer, target, :keep)
    assert {[], nil, {1, 0, {{1, 1}, {0, 0, 0}}}} = Buffer.task_review_entries(buffer, "task")
    assert Buffer.content(buffer) == "FIRST your middle LAST"
  end

  test "an identical inserted line stays anchored to its actual source and relocates with a fresh offer" do
    buffer = start_supervised!({Buffer, content: "same\nsame\nsame\n"})
    source = EditSource.minga("task", "insert duplicate")

    assert {:ok, _} =
             Minga.Buffer.Process.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               {1, 0},
               0,
               "same\n",
               source
             )

    assert {[{location, target, _, _}], _, _} = Buffer.task_review_entries(buffer, "task")
    version = Buffer.version(buffer)
    before = Buffer.render_snapshot(buffer, 0, 0)
    cursor = Buffer.cursor(buffer)

    assert {:ok, ^version,
            [%{type: :added, start_line: 1, count: 1, old_start: 1, old_count: 0, old_lines: []}]} =
             Buffer.review_source_hunks(buffer, target)

    assert Minga.Buffer.Process.review_offer_observed?(target, buffer, before)
    assert Buffer.version(buffer) == version
    assert Buffer.cursor(buffer) == cursor
    assert Buffer.content(buffer) == "same\nsame\nsame\nsame\n"

    assert :ok = Buffer.move_to(buffer, {0, 0})
    assert :ok = Buffer.insert_text(buffer, "human\n")
    assert {:error, :stale_review} = Buffer.review_source_hunks(buffer, target)

    assert {[{^location, fresh, _, _}], _, _} = Buffer.task_review_entries(buffer, "task")
    version = Buffer.version(buffer)
    snapshot = Buffer.render_snapshot(buffer, 0, 0)
    refute Minga.Buffer.Process.review_offer_observed?(target, buffer, snapshot)
    assert Minga.Buffer.Process.review_offer_observed?(fresh, buffer, snapshot)

    assert {:ok, ^version, [%{type: :added, start_line: 2, count: 1, old_lines: []}]} =
             Buffer.review_source_hunks(buffer, fresh)

    other = start_supervised!({Buffer, content: "human\nsame\nsame\nsame\nsame\n"}, id: :other)
    assert {:error, :stale_review} = Buffer.review_source_hunks(other, fresh)
    assert :ok = Buffer.decide_review(buffer, fresh, :keep)
    assert {:error, :stale_review} = Buffer.review_source_hunks(buffer, fresh)
  end

  test "deleted identical lines stay anchored at BOF and past EOF" do
    source = EditSource.minga("task", "remove duplicate")

    for {position, start_line} <- [{{0, 0}, 0}, {{0, 4}, 1}] do
      buffer = start_supervised!({Buffer, content: "same\nsame"}, id: start_line)

      assert {:ok, _} =
               Minga.Buffer.Process.replace_byte_range_if_version(
                 buffer,
                 Buffer.version(buffer),
                 position,
                 5,
                 "",
                 source
               )

      assert {[{_, target, _, _}], _, _} = Buffer.task_review_entries(buffer, "task")
      version = Buffer.version(buffer)

      assert {:ok, ^version,
              [
                %{
                  type: :deleted,
                  start_line: ^start_line,
                  count: 0,
                  old_start: ^start_line,
                  old_count: 1,
                  old_lines: ["same"]
                }
              ]} = Buffer.review_source_hunks(buffer, target)

      assert Buffer.content(buffer) == "same"
    end
  end

  test "source hunks retain separate anchors and cumulative old offsets across disjoint edits" do
    buffer = start_supervised!({Buffer, content: "same\nmiddle\nend; original"})
    source = EditSource.minga("task", "two sites")

    for {position, count, text} <- [{{0, 0}, 0, "same\n"}, {{3, 0}, 3, "END"}] do
      assert {:ok, _} =
               Minga.Buffer.Process.replace_byte_range_if_version(
                 buffer,
                 Buffer.version(buffer),
                 position,
                 count,
                 text,
                 source
               )
    end

    assert {:ok, _} =
             Minga.Buffer.Process.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               {3, 5},
               8,
               "human",
               EditSource.user()
             )

    assert {[{_, target, _, _}], _, _} = Buffer.task_review_entries(buffer, "task")
    version = Buffer.version(buffer)

    assert {:ok, ^version,
            [
              %{type: :added, start_line: 0, count: 1, old_start: 0, old_lines: []},
              %{
                type: :modified,
                start_line: 3,
                count: 1,
                old_start: 2,
                old_count: 1,
                old_lines: ["end; human"]
              }
            ]} = Buffer.review_source_hunks(buffer, target)

    assert Buffer.content(buffer) == "same\nsame\nmiddle\nEND; human"
  end

  test "source hunks refuse to project an offer blocked by a later task" do
    buffer = start_supervised!({Buffer, content: "one"})
    assert :ok = Buffer.apply_edit(buffer, 0, 0, 0, 2, "ONE", EditSource.minga("task", "step"))
    assert :ok = Buffer.apply_edit(buffer, 0, 0, 0, 2, "1", EditSource.minga("later", "step"))

    assert {:ok, target, {:minga, "task"}, 1} =
             Buffer.prepare_review(buffer, {:task, {:minga, "task"}})

    assert {:blocked, {:overlaps, blocker}} = Buffer.preview_review(buffer, target)
    assert {:blocked, {:overlaps, ^blocker}} = Buffer.review_source_hunks(buffer, target)
    assert Buffer.content(buffer) == "1"
  end

  @tag :tmp_dir
  test "review locations relocate across edits but cannot name replacement history", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "replacement.txt")
    File.write!(path, "first\nsecond")
    buffer = start_supervised!({Buffer, content: "first\nsecond", swap_dir: nil})
    source = EditSource.minga("task", "one")

    assert :ok = Buffer.apply_edit(buffer, 1, 0, 1, 5, "SECOND", source)
    assert {[{location, _, _, _}], _, {0, 0, _}} = Buffer.task_review_entries(buffer, "task")
    assert :ok = Buffer.move_to(buffer, {0, 0})
    assert :ok = Buffer.insert_text(buffer, "added\n")
    assert {:ok, {2, 0}} = Buffer.move_to_review_unit(buffer, location)

    assert :ok = Buffer.open(buffer, path)
    assert :ok = Buffer.apply_edit(buffer, 1, 0, 1, 5, "NEW", source)
    assert {[{fresh, _, _, _}], _, {0, 0, _}} = Buffer.task_review_entries(buffer, "task")
    assert :unavailable = Buffer.move_to_review_unit(buffer, location)
    assert {:ok, {1, 0}} = Buffer.move_to_review_unit(buffer, fresh)
  end

  @tag :tmp_dir
  test "local review navigation refuses a symlink retargeted after the buffer opened", %{
    tmp_dir: dir
  } do
    link = Path.join(dir, "review.txt")
    File.write!(Path.join(dir, "old.txt"), "first\nsecond")
    File.write!(Path.join(dir, "new.txt"), "first\nsecond")
    File.ln_s!("old.txt", link)
    buffer = start_supervised!({Buffer, file_path: link, swap_dir: nil})
    source = EditSource.minga("task", "step")

    assert :ok = Buffer.apply_edit(buffer, 1, 0, 1, 5, "SECOND", source)
    assert {[{location, _, _, _}], _, {0, 0, _}} = Buffer.task_review_entries(buffer, "task")
    assert {:ok, {1, 0}} = Buffer.move_to_local_review_unit(buffer, location, link)

    File.rm!(link)
    File.ln_s!("new.txt", link)
    assert :ok = Buffer.move_to(buffer, {0, 2})

    assert {:error, :review_source_unavailable} =
             Buffer.move_to_local_review_unit(buffer, location, link)

    assert Buffer.cursor(buffer) == {0, 2}
    assert {[{^location, _, _, _}], _, {0, 0, _}} = Buffer.task_review_entries(buffer, "task")
  end

  @tag :tmp_dir
  test "a delayed review jump cannot move the cursor after it times out", %{tmp_dir: dir} do
    path = Path.join(dir, "review.txt")
    File.write!(path, "first\nsecond")
    buffer = start_supervised!({Buffer, file_path: path, swap_dir: nil})
    source = EditSource.minga("task", "step")

    assert :ok = Buffer.apply_edit(buffer, 1, 0, 1, 5, "SECOND", source)
    assert {[{location, _, _, _}], _, {0, 0, _}} = Buffer.task_review_entries(buffer, "task")
    assert :ok = Buffer.move_to(buffer, {0, 2})

    assert :ok =
             Buffer.batch_decorations(buffer, fn decs ->
               {_, decs} = Decorations.add_fold_region(decs, 0, 1)
               decs
             end)

    assert :ok = :sys.suspend(buffer)

    try do
      assert {:error, :review_source_timeout} =
               Buffer.move_to_local_review_unit(buffer, location, path, 20)
    after
      :ok = :sys.resume(buffer)
    end

    assert Buffer.cursor(buffer) == {0, 2}
    assert [_] = buffer |> Buffer.decorations() |> Decorations.closed_fold_regions()
    assert {[{^location, _, _, _}], _, {0, 0, _}} = Buffer.task_review_entries(buffer, "task")
    assert {:ok, {1, 0}} = Buffer.move_to_local_review_unit(buffer, location, path)
    assert Buffer.cursor(buffer) == {1, 0}
    assert [] = buffer |> Buffer.decorations() |> Decorations.closed_fold_regions()
  end

  test "multiple Keeps report disjoint damage bounded to affected rows and their joins" do
    buffer = start_supervised!({Buffer, content: "abc\nmiddle\nuntouched\nlast\nend\n"})
    assert :ok = Buffer.apply_edit(buffer, 0, 0, 0, 2, "ABC", EditSource.minga("one", "one"))

    assert {:ok, _} =
             Minga.Buffer.Process.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               {4, 3},
               1,
               "",
               EditSource.minga("two", "two")
             )

    assert %RendererConsume{review_lease: before, review_damage: :reset_required} =
             Buffer.renderer_consume(buffer)

    for name <- ["one", "two"] do
      task = {:minga, name}
      assert {:ok, target, ^task, 1} = Buffer.prepare_review(buffer, {:task, task})
      assert :ok = Buffer.decide_review(buffer, target, :keep)
    end

    assert %RendererConsume{
             review_lease: after_keep,
             review_damage: {:since, ^before, [{0, 1}, {3, 4}]},
             changes: {:ok, []},
             snapshot: nil
           } = Buffer.renderer_consume(buffer)

    assert %RendererConsume{review_damage: {:since, ^after_keep, []}} =
             Buffer.renderer_consume(buffer)
  end

  test "keeping the middle unit splits the pending ribbon and refreshes its warm rank" do
    buffer = start_supervised!({Buffer, content: "ab\ncd\nef\ngh\n"})

    for {row, text} <- [{0, "AB"}, {1, "CD"}, {2, "EF"}] do
      assert :ok = Buffer.apply_edit(buffer, row, 0, row, 1, text, EditSource.minga("task", text))
    end

    other_source = EditSource.minga("other", "untouched decision")
    assert :ok = Buffer.apply_edit(buffer, 3, 0, 3, 1, "GH", other_source)
    :ok = Buffer.move_to(buffer, {2, 0})
    assert {{2, 0}, {{1, 2}, _, _, _}} = Buffer.cursor_with_review_position(buffer)
    %{review_lease: before} = Buffer.renderer_consume(buffer)

    assert {:ok, target, {:minga, "task"}, 1} = Buffer.prepare_review(buffer, {:at_byte, 3})
    assert :ok = Buffer.decide_review(buffer, target, :keep)
    assert {{2, 0}, {{2, 3}, _, _, _}} = Buffer.cursor_with_review_position(buffer)

    assert %RendererConsume{review_lease: lease, review_damage: {:since, ^before, damage}} =
             Buffer.renderer_consume(buffer)

    assert {0, 2} in damage
    assert {:ok, regions} = Buffer.render_review_regions(buffer, lease, damage)

    assert for({:text, _, start, stop} <- regions, do: {start, stop}) ==
             [{{0, 0}, 0}, {{2, 0}, 2}]
  end

  test "a presented ribbon prepares exactly its grouped units without using the caret" do
    buffer = start_supervised!({Buffer, content: "one\ntwo\nthree\nunchanged\nfour\n"})

    for {row, old, new} <- [{0, "one", "ONE"}, {1, "two", "TWO"}, {2, "three", "THREE"}] do
      source = EditSource.minga("task", new)
      assert :ok = Buffer.apply_edit(buffer, row, 0, row, byte_size(old), new, source)
    end

    assert :ok = Buffer.apply_edit(buffer, 4, 0, 4, 4, "FOUR", EditSource.minga("other", "four"))
    assert :ok = Buffer.move_to(buffer, {4, 0})
    %{review_lease: lease, version: version} = Buffer.renderer_consume(buffer)

    assert {:ok, [{:text, first, {0, 0}, 2}]} =
             Buffer.render_review_regions(buffer, lease, [{1, 1}])

    assert {:ok, [{:text, other, {4, 0}, 4}]} =
             Buffer.render_review_regions(buffer, lease, [{4, 4}])

    assert {:error, :stale_selection} =
             Buffer.prepare_review(buffer, {:presented_ribbon, lease, {:text, first, {1, 0}}})

    assert {:ok, target, _, 3} =
             Buffer.prepare_review(buffer, {:presented_ribbon, lease, {:text, first, {0, 0}}})

    assert Buffer.cursor(buffer) == {4, 0}
    assert :ok = Buffer.decide_review(buffer, target, :keep)
    assert Buffer.version(buffer) == version

    assert {:error, :stale_selection} =
             Buffer.prepare_review(buffer, {:presented_ribbon, lease, {:text, other, {4, 0}}})

    assert {:ok, _, _, 1} = Buffer.prepare_review(buffer, {:cursor, 1})
  end

  test "a presented deletion head still identifies its exact unit at the end of file" do
    buffer = start_supervised!({Buffer, content: "before tail"})
    assert :ok = Buffer.apply_edit(buffer, 0, 6, 0, 11, "", EditSource.minga("task", "delete"))
    %{review_lease: lease} = Buffer.renderer_consume(buffer)

    assert {:ok, [{:gap, id, {0, 6}} = head]} =
             Buffer.render_review_regions(buffer, lease, [{0, 0}])

    assert {:error, :stale_selection} =
             Buffer.prepare_review(buffer, {:presented_ribbon, lease, {:text, id, {0, 6}}})

    assert {:ok, target, _, 1} = Buffer.prepare_review(buffer, {:presented_ribbon, lease, head})

    assert {:ok, [_receipt]} = Buffer.decide_review(buffer, target, :reject)
    assert Buffer.content(buffer) == "before tail"
  end

  test "review regions join adjacent pieces without bridging disjoint work from the same unit" do
    buffer = start_supervised!({Buffer, content: "abcdef\nmid\nuvwxyz"})
    source = EditSource.minga("task", "resumed")
    other = EditSource.minga("other", "different")

    for {position, count, text, author} <- [
          {{0, 0}, 2, "AB", source},
          {{1, 0}, 1, "M", other},
          {{0, 2}, 2, "CD", source},
          {{2, 1}, 2, "VW", source}
        ] do
      assert {:ok, _} =
               Minga.Buffer.Process.replace_byte_range_if_version(
                 buffer,
                 Buffer.version(buffer),
                 position,
                 count,
                 text,
                 author
               )
    end

    %{review_lease: lease} = Buffer.renderer_consume(buffer)

    assert {:ok, [{:text, unit, {0, 0}, 0}]} =
             Buffer.render_review_regions(buffer, lease, [{0, 0}])

    assert {:ok, [{:text, ^unit, {2, 1}, 2}]} =
             Buffer.render_review_regions(buffer, lease, [{2, 2}])

    assert {:ok,
            [
              {:text, ^unit, {0, 0}, 0},
              {:text, other_unit, {1, 0}, 1},
              {:text, ^unit, {2, 1}, 2}
            ]} = Buffer.render_review_regions(buffer, lease, [{0, 2}])

    assert {:ok, [{:text, ^unit, {0, 0}, 0}, {:text, ^unit, {2, 1}, 2}]} =
             Buffer.render_review_regions(buffer, lease, [{0, 0}, {2, 2}])

    assert other_unit != unit
  end

  test "human edits contribute a bounded strand without hiding the pending review identity" do
    buffer = start_supervised!({Buffer, content: "abc\nplain\nlast"})
    assert :ok = Buffer.apply_edit(buffer, 0, 0, 0, 2, "ABC", EditSource.minga("task", "step"))
    :ok = Buffer.move_to(buffer, {0, 1})
    :ok = Buffer.insert_text(buffer, "!")
    :ok = Buffer.move_to(buffer, {1, 0})
    :ok = Buffer.insert_text(buffer, ">")
    %{review_lease: lease} = Buffer.renderer_consume(buffer)

    assert {:ok, [{:text, _unit, {0, 0}, 0}, {:you, {0, 1}, 0}]} =
             Buffer.render_review_regions(buffer, lease, [{0, 0}])

    assert {:ok, [{:you, {1, 0}, 1}]} = Buffer.render_review_regions(buffer, lease, [{1, 1}])
    assert {:ok, []} = Buffer.render_review_regions(buffer, lease, [{2, 2}])

    :ok = Buffer.move_to(buffer, {0, 1})
    assert :empty = Buffer.prepare_review(buffer, {:cursor, 1})
    :ok = Buffer.move_to(buffer, {0, 2})
    assert {:ok, _, {:minga, "task"}, 1} = Buffer.prepare_review(buffer, {:cursor, 1})
  end

  test "a fully replaced authored row has a shared strand without a new review head" do
    buffer = start_supervised!({Buffer, content: "before\nmiddle\nend\n"})
    source = EditSource.minga("task", "step")
    :ok = Buffer.move_to(buffer, {1, 0})
    assert :ok = Buffer.insert_text(buffer, "one\ntwo\n", source)
    :ok = Buffer.move_to(buffer, {4, 0})
    assert :ok = Buffer.insert_text(buffer, "three\n", source)

    assert {:ok, _} =
             Minga.Buffer.Process.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               {2, 0},
               4,
               "TWO>",
               EditSource.user()
             )

    :ok = Buffer.move_to(buffer, {4, 0})
    assert :ok = Buffer.insert_text(buffer, "!")

    %{review_lease: pending} = Buffer.renderer_consume(buffer)
    assert {:ok, [{:shared, {2, 0}, 2}]} = Buffer.render_review_regions(buffer, pending, [{2, 2}])
    assert {:ok, [{:you, {4, 0}, 4}]} = Buffer.render_review_regions(buffer, pending, [{4, 4}])
    assert :ok = Buffer.move_to(buffer, {1, 0})
    assert {:ok, {3, 0}} = Buffer.move_to_review_change(buffer, :next, 1)

    assert {:ok, target, _, 1} = Buffer.prepare_review(buffer, :latest)
    assert :ok = Buffer.decide_review(buffer, target, :keep)

    %{review_lease: kept, review_damage: {:since, ^pending, damage}} =
      Buffer.renderer_consume(buffer)

    assert Enum.any?(damage, fn {first, last} -> first <= 2 and last >= 2 end)
    assert {:ok, [{:you, {2, 0}, 2}]} = Buffer.render_review_regions(buffer, kept, [{2, 2}])
  end

  test "a human replacement sweeping an already deleted Minga byte remains human" do
    buffer = start_supervised!({Buffer, content: "ab\n"})
    :ok = Buffer.move_to(buffer, {0, 1})
    assert :ok = Buffer.insert_text(buffer, "X", EditSource.minga("task", "step"))
    :ok = Buffer.move_to(buffer, {0, 1})
    assert :ok = Buffer.delete_at(buffer)
    assert :ok = Buffer.apply_edit(buffer, 0, 0, 0, 1, "AB")
    assert Buffer.content(buffer) == "AB\n"
    %{review_lease: lease} = Buffer.renderer_consume(buffer)
    assert {:ok, [{:you, {0, 0}, 0}]} = Buffer.render_review_regions(buffer, lease, [{0, 0}])
  end

  test "a trailing empty line owns the EOF review gap" do
    buffer = start_supervised!({Buffer, content: "one\nx"})
    assert :ok = Buffer.apply_edit(buffer, 1, 0, 1, 0, "", EditSource.minga("task", "step"))
    %{review_lease: lease} = Buffer.renderer_consume(buffer)

    assert {:ok, []} = Buffer.render_review_regions(buffer, lease, [{0, 0}])
    assert {:ok, [{:gap, _group, {1, 0}}]} = Buffer.render_review_regions(buffer, lease, [{1, 1}])
    assert {:ok, []} = Buffer.render_review_regions(buffer, lease, [{2, 2}])

    assert {:ok, target, {:minga, "task"}, 1} = Buffer.prepare_review(buffer, :latest)
    assert :ok = Buffer.decide_review(buffer, target, :keep)
    %{review_lease: kept} = Buffer.renderer_consume(buffer)

    assert {:ok, []} = Buffer.render_review_regions(buffer, kept, [{0, 0}])
    assert {:ok, [{:kept, {1, 0}, 1}]} = Buffer.render_review_regions(buffer, kept, [{1, 1}])
    assert :empty = Buffer.prepare_review(buffer, :latest)
  end

  test "an EOF deletion stays on its own line when the same unit inserted the preceding line" do
    buffer = start_supervised!({Buffer, content: "x"})
    source = EditSource.minga("task", "step")
    edit_at(buffer, {0, 0}, 0, "A\n", source)
    edit_at(buffer, {1, 0}, 1, "", source)

    %{review_lease: lease} = Buffer.renderer_consume(buffer)

    assert {:ok, [{:text, unit, {0, 0}, 0}, {:gap, unit, {1, 0}}]} =
             Buffer.render_review_regions(buffer, lease, [{0, 1}])
  end

  test "split or clipped visible ranges preserve the original head of the same continuous change" do
    buffer = start_supervised!({Buffer, content: "z"})
    step = EditSource.minga("task", "step")
    edit_at(buffer, {0, 0}, 0, "A\n", step)
    edit_at(buffer, {1, 0}, 1, "Z", EditSource.minga("other", "different"))
    edit_at(buffer, {1, 0}, 0, "B\nC\nD\nE", step)

    %{review_lease: lease} = Buffer.renderer_consume(buffer)

    assert {:ok, [{:text, first, {0, 0}, 4}, {:text, other, {4, 1}, 4}]} =
             Buffer.render_review_regions(buffer, lease, [{0, 1}, {3, 4}])

    assert first != other

    assert {:ok, [{:text, ^first, {0, 0}, 4}, {:text, ^other, {4, 1}, 4}]} =
             Buffer.render_review_regions(buffer, lease, [{3, 4}])
  end

  defp edit_at(buffer, position, count, text, author) do
    assert {:ok, _} =
             Minga.Buffer.Process.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               position,
               count,
               text,
               author
             )
  end

  # Opening another file into the buffer records no deltas: the renderer has never seen a text to follow from,
  # so it is told to rebuild its line lineage instead of being handed an empty change list.
  # A reload knows the text before and after it, so the renderer follows it as an edit (#4475).
  @tag :tmp_dir
  test "opening another file requires the renderer to rebuild its lineage, and a reload is an edit",
       %{tmp_dir: dir} do
    path = Path.join(dir, "notes.md")
    other = Path.join(dir, "other.md")
    File.write!(path, "one\ntwo\n")
    File.write!(other, "a\nb\nc\nd\ne\n")

    opened = start_supervised!({Buffer, file_path: path}, id: :open)
    before = Buffer.renderer_consume(opened)
    assert :ok = Buffer.open(opened, other)

    assert %RendererConsume{changes: :reset_required} =
             consumed = Buffer.renderer_consume(opened)

    assert consumed.change_sequence > before.change_sequence
    assert consumed.line_count != before.line_count

    reloaded = start_supervised!({Buffer, file_path: path}, id: :reload)
    before = Buffer.renderer_consume(reloaded)
    File.write!(path, "one\ntwo\nthree\nfour\n")
    assert :ok = Buffer.reload(reloaded)

    assert %RendererConsume{changes: {:ok, [delta]}} =
             consumed = Buffer.renderer_consume(reloaded)

    assert consumed.change_sequence == before.change_sequence + 1
    assert delta.inserted_text == "three\nfour\n"
    assert consumed.line_count == before.line_count + 2
  end

  describe "the last line of text" do
    for {content, line_count, last} <- [
          {"a\nb\nc\n", 4, 2},
          {"a\nb\nc", 3, 2},
          {"a\nb\n\n", 4, 2},
          {"", 1, 0},
          {"\n", 2, 0}
        ] do
      test "#{inspect(content)} has #{line_count} lines and its last line of text is #{last}" do
        buffer = start_supervised!({Buffer, content: unquote(content)})
        snapshot = Buffer.render_snapshot(buffer, 0, 0)

        assert snapshot.line_count == unquote(line_count)
        assert snapshot.ends_with_newline == String.ends_with?(unquote(content), "\n")
        assert RenderSnapshot.last_text_line(snapshot) == unquote(last)
      end
    end

    test "an edit that adds or removes the final newline moves it" do
      buffer = start_supervised!({Buffer, content: "a\nb"})
      assert RenderSnapshot.last_text_line(Buffer.render_snapshot(buffer, 0, 0)) == 1

      :ok = Buffer.move_to(buffer, {1, 1})
      :ok = Buffer.insert_text(buffer, "\n")
      assert RenderSnapshot.last_text_line(Buffer.render_snapshot(buffer, 0, 0)) == 1

      :ok = Buffer.insert_text(buffer, "c")
      assert RenderSnapshot.last_text_line(Buffer.render_snapshot(buffer, 0, 0)) == 2
    end
  end
end
