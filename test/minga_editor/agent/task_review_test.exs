defmodule MingaEditor.Agent.TaskReviewTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Core.Color
  alias Minga.Core.Decorations
  alias MingaEditor.Agent.TaskReview
  alias MingaEditor.Agent.TaskReview.Presentation
  alias MingaEditor.UI.Theme

  test "the tree and locations list agree across files and confirmed decisions" do
    first = changed_buffer("first")
    last = changed_buffer("last")
    files = fn -> [offer(last, "z.ex"), offer(first, "a.ex")] end
    review = TaskReview.refresh(TaskReview.new("task", "Fix retries"), files.(), [])

    assert [
             {"a.ex", {0, 0}, {:review_unit, ^first, _}},
             {"z.ex", {0, 0}, {:review_unit, ^last, _}}
           ] =
             TaskReview.locations(review)

    review = TaskReview.navigate(review, :previous)
    assert {{^last, _}, "z.ex", _, target, _} = TaskReview.selected(review)
    assert {:ok, [_]} = Buffer.decide_review(last, target, :reject)

    review = TaskReview.refresh(review, files.(), [])
    assert [{"a.ex", {0, 0}, {:review_unit, ^first, _}}] = TaskReview.locations(review)
    assert {{^first, _}, "a.ex", _, target, _} = TaskReview.selected(review)
    refute Presentation.build(review).text =~ "Passt."
    assert :ok = Buffer.decide_review(first, target, :keep)

    review = TaskReview.refresh(review, files.(), [])
    assert [] = TaskReview.locations(review)
    %{text: text, cursor_row: row} = completed = Presentation.build(review)
    assert text =~ "Kept 1 · Rejected 1"
    assert text =~ "✓ a.ex  kept"
    assert text =~ "– z.ex  rejected"
    assert text =~ "2 files · +2 −2"
    assert Enum.at(String.split(text, "\n"), row) == "  Passt."
    assert [_] = :binary.matches(text, "Passt.")
    refute text =~ "Unreviewed"
    reply = Presentation.node_at(completed, 0xFFFFFFF1)

    assert [%{requires_current?: false}, %{requires_current?: false}] =
             Enum.filter(reply.fields, &(&1.action == {:command, :task_review_jump}))

    reopened = TaskReview.refresh(TaskReview.new("task", "Fix retries"), files.(), [])
    assert Presentation.build(reopened).text =~ "Nothing left to decide."
    refute Presentation.build(reopened).text =~ "Passt."
    assert Buffer.content(first) == "first"
    assert Buffer.content(last) == "original"
  end

  test "an unavailable history never reads as finished or empty" do
    review = TaskReview.refresh(TaskReview.new("task", "Fix retries"), [], ["closed.ex"])
    %{text: text, cursor_row: row, nodes: nodes} = Presentation.build(review)
    assert text =~ "History unavailable · 1 file"
    assert text =~ "closed.ex"
    assert Enum.at(String.split(text, "\n"), row) =~ "Review incomplete"

    refute Enum.any?(nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_keep_all}))
           end)

    refute text =~ "Passt."
    refute text =~ "Nothing to review."
  end

  test "roomy review text preserves distinct file paths with the same basename" do
    api = changed_buffer("api")
    web = changed_buffer("web")

    review =
      TaskReview.new("task", "Fix settings")
      |> TaskReview.describe("Fix settings", "/project", nil)
      |> TaskReview.refresh(
        [
          offer(api, "/project/apps/api/settings/config.ex"),
          offer(web, "/project/apps/web/settings/config.ex")
        ],
        []
      )

    text = Presentation.build(review).text
    assert text =~ "apps/api/settings/config.ex"
    assert text =~ "apps/web/settings/config.ex"
  end

  test "mixed review shows full paths, kept counts and the selected change" do
    kept = changed_buffer("fixed")
    assert {[{_, target, _, _}], _, _} = Buffer.task_review_entries(kept, "task")
    assert :ok = Buffer.decide_review(kept, target, :keep)
    pending = changed_buffer("one\ntwo\nthree")

    review =
      TaskReview.new("task", "Fix retries")
      |> TaskReview.describe("Fix retries", "/project", {:done, 180_000})
      |> TaskReview.refresh(
        [
          offer(kept, "/project/lib/deeply/nested/retry.ex"),
          offer(pending, "/project/lib/deeply/nested/search_source.ex")
        ],
        []
      )

    %{text: text, cursor_row: cursor_row} = Presentation.build(review)
    lines = String.split(text, "\n")
    assert text =~ "Done 3 min ago · 2 files · +4 −2"
    assert text =~ "Unreviewed · 1 change / 1 file"
    assert Enum.at(lines, cursor_row) =~ "L1:2 replaced 1 line with 3"
    assert text =~ "lib/deeply/nested/search_source.ex  1"
    assert text =~ "Kept · 1 change"

    assert text =~ "lib/deeply/nested/retry.ex  1 · +1 −1"
  end

  test "stationary action fields carry the same semantic command for key and label" do
    review =
      TaskReview.new("task", "Fix retries")
      |> TaskReview.refresh(
        [
          offer(changed_buffer("fixed"), "project_search.ex"),
          offer(changed_buffer("more"), "retry.ex")
        ],
        []
      )

    {key, _, _, _, _} = TaskReview.selected(review)
    view = Presentation.build(TaskReview.show_diff(review, key, [{:added, "fixed"}]))
    refute view.text =~ "Keep all"

    primary = Presentation.node_at(view, 0xFFFFFFF1)
    secondary = Presentation.node_at(view, 0xFFFFFFF2)

    assert for(
             field <- primary.fields,
             field.role in [:key, :keep_key, :reject_key],
             do: field.text
           ) ==
             ["y", "n", "=", "Y", "]h", "↩", "q"]

    assert for(field <- secondary.fields, field.role == :key, do: field.text) ==
             ["[h", "Tab", ":Minga review"]

    required =
      for %{requires_current?: true, action: {:command, command}} <- primary.fields, do: command

    assert Enum.frequencies(required) == %{
             task_review_keep: 2,
             task_review_reject: 2,
             task_review_diff: 2,
             task_review_jump: 2
           }

    refute Enum.any?(secondary.fields, & &1.requires_current?)

    for {label, command} <- [
          {"Keep all", :task_review_keep_all},
          {"Hide diff", :task_review_diff},
          {"Next", :task_review_next},
          {"Prev", :task_review_previous},
          {"Go to", :task_review_jump},
          {"Close", :task_review_close},
          {"Talk", :task_review_conversation},
          {"Quickfix", :task_review_quickfix}
        ] do
      {node, index} =
        Enum.find_value(view.nodes, fn
          %{kind: :actions, fields: fields} = node ->
            case Enum.find_index(fields, &(String.trim(&1.text) == label)) do
              nil -> nil
              index -> {node, index}
            end

          _ ->
            nil
        end)

      assert node.line >= 0xFFFFFFF0
      assert Presentation.field_action(view, node.line, index) == {:command, command}
      assert Presentation.field_action(view, node.line, index - 1) == {:command, command}
    end
  end

  test "rows keep Unicode text, styled diff signs, and exact change identity together" do
    buffer = changed_buffer("änderung")

    review =
      TaskReview.refresh(TaskReview.new("task", "New task"), [offer(buffer, "café.ex")], [])

    assert {key, _, _, _, _} = TaskReview.selected(review)
    review = TaskReview.show_diff(review, key, [{:removed, "original"}, {:added, "änderung"}])
    projection = Presentation.build(review)
    lines = String.split(projection.text, "\n")

    refute projection.text =~ "y Keep"
    assert Enum.at(lines, projection.cursor_row) =~ "└─ L1:1 replaced 1 line with 1"
    assert Presentation.action_at(projection.targets, projection.cursor_row, 14) == {:select, key}
    assert Presentation.action_at(projection.targets, projection.cursor_row + 1, 7) == nil
    assert Enum.at(lines, projection.cursor_row + 1) == "   - original"
    assert Enum.at(lines, projection.cursor_row + 2) == "   + änderung"

    for name <- [:astrodark, :catppuccin_frappe, :catppuccin_latte] do
      theme = Theme.get!(name)
      decorations = Presentation.decorate(Decorations.new(), projection, theme)

      assert Decorations.generated_row_background(decorations, projection.cursor_row) ==
               Theme.role_color(theme, :minga_shade)

      for {offset, fg} <- [{1, theme.git.deleted_fg}, {2, theme.git.added_fg}] do
        line = projection.cursor_row + offset

        assert Decorations.generated_row_background(decorations, line) ==
                 Color.interpolate(theme.editor.bg, fg, 0.15)

        assert [sign, code] =
                 Enum.sort_by(Decorations.highlights_for_line(decorations, line), & &1.start)

        assert sign.style.bold == true and code.style.bold != true
        assert sign.style.fg == fg
        assert code.style.fg == theme.editor.fg
      end
    end

    assert TaskReview.select(review, key) == review
  end

  test "semantic fields map back to exact logical byte ranges and selection does not rebuild text" do
    first = changed_buffer("α")
    second = changed_buffer("β\nγ")

    review =
      TaskReview.refresh(
        TaskReview.new("task", "Réparer"),
        [offer(first, "/a/café.ex"), offer(second, "/b/café.ex")],
        []
      )

    assert {first_key, _, _, _, _} = TaskReview.selected(review)
    {second_key, _, _, _, _} = Enum.at(review.pending, 1)
    view = Presentation.build(review)
    lines = String.split(view.text, "\n")

    assert %{data: %{new_file: false, count: 1}, kind: :file} =
             Enum.find(view.nodes, &(&1.id == {:file, :unreviewed, "/a/café.ex"}))

    for node <- view.nodes, {field, index} <- Enum.with_index(node.fields) do
      text =
        if node.line >= 0xFFFFFFF0,
          do: Enum.map_join(node.fields, & &1.text),
          else: Enum.at(lines, node.line)

      {first_byte, last_byte} = field.range

      assert binary_part(text, first_byte, last_byte - first_byte) == field.text

      assert Presentation.field_action(view, node.line, index) == field.action
    end

    assert group = view.groups[{:file, :unreviewed, "/b/café.ex"}]
    assert group.end_line == view.changes[second_key]
    assert group.start_line < group.end_line
    updated = Presentation.select(view, second_key)
    assert updated.text == view.text
    assert updated.nodes == view.nodes
    assert updated.groups == view.groups
    assert updated.cursor_row == view.changes[second_key]
    assert updated.bands[view.changes[first_key]] == nil
    assert updated.bands[view.changes[second_key]] == :selected
  end

  test "UTF-8 chrome key fields retain byte ranges and exact actions" do
    buffer = changed_buffer("änderung")
    review = TaskReview.refresh(TaskReview.new("task", "Unicode"), [offer(buffer, "café.ex")], [])
    projection = Presentation.build(review)

    node =
      Enum.find(projection.nodes, fn node ->
        Enum.any?(node.fields, &(&1.text == "↩"))
      end)

    assert node.line >= 0xFFFFFFF0
    assert %{kind: :actions} = Presentation.node_at(projection, node.line)

    {jump, jump_index} =
      Enum.find(Enum.with_index(node.fields), fn {field, _} -> field.text == "↩" end)

    assert jump.role == :key
    assert {first, last} = jump.range
    assert last - first == byte_size("↩")

    assert Presentation.field_action(projection, node.line, jump_index) ==
             {:command, :task_review_jump}

    assert Presentation.field_action(projection, node.line, jump_index + 1) ==
             {:command, :task_review_jump}

    refute projection.text =~ "↩"
  end

  test "an empty review highlights Show tasks and offers New task instead of decisions" do
    projection = Presentation.build(TaskReview.new("draft-abcdef", "Minga task"))
    %{text: text, cursor_row: row} = projection

    assert text =~ "Nothing to review."
    assert Enum.at(String.split(text, "\n"), row) =~ "SPC a a Show tasks"
    assert Presentation.action_at(projection.targets, row, 2) == {:command, :agent_tasks}
    assert Presentation.action_at(projection.targets, row + 1, 2) == {:command, :agent_new_task}
    refute text =~ "Unreviewed"
    refute text =~ "Kept"
    refute text =~ "Rejected"
  end

  defp changed_buffer(text) do
    buffer = start_supervised!({Buffer, content: "original"}, id: make_ref())
    assert :ok = Buffer.apply_edit(buffer, 0, 0, 0, 7, text, EditSource.minga("task", text))
    buffer
  end

  defp offer(buffer, path), do: {buffer, path, Buffer.task_review_entries(buffer, "task")}
end
