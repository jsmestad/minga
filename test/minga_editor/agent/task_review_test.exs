defmodule MingaEditor.Agent.TaskReviewTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Core.Color
  alias Minga.Core.Decorations
  alias Minga.Core.Face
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
    %{text: text, cursor_row: row} = Presentation.build(review)
    assert text =~ "Kept 1 · Rejected 1"
    assert text =~ "✓ a.ex  kept"
    assert text =~ "– z.ex  rejected"
    assert text =~ "2 files · Known +1 −1"
    assert Enum.at(String.split(text, "\n"), row) == "  Passt."
    assert [_] = :binary.matches(text, "Passt.")
    refute text =~ "Unreviewed"
    reopened = TaskReview.refresh(TaskReview.new("task", "Fix retries"), files.(), [])
    assert Presentation.build(reopened).text =~ "Nothing left to decide."
    refute Presentation.build(reopened).text =~ "Passt."
    assert Buffer.content(first) == "first"
    assert Buffer.content(last) == "original"
  end

  test "an unavailable history never reads as finished or empty" do
    review = TaskReview.refresh(TaskReview.new("task", "Fix retries"), [], ["closed.ex"])
    %{text: text, cursor_row: row} = Presentation.build(review)
    assert text =~ "History unavailable · 1 file"
    assert text =~ "closed.ex"
    assert Enum.at(String.split(text, "\n"), row) =~ "Review incomplete"
    refute text =~ "Keep all"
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
    assert Enum.at(lines, cursor_row) =~ "› L1:2 replaced 1→3 lines"
    assert text =~ "lib/deeply/nested/search_source.ex  1"
    assert text =~ "Kept · 1 change"

    assert text =~ "lib/deeply/nested/retry.ex  1 · +1 −1"
  end

  test "the compact action band fits whole controls without splitting their hits" do
    review =
      TaskReview.new("task", "Fix retries")
      |> TaskReview.refresh([offer(changed_buffer("fixed"), "project_search.ex")], [])

    {key, _, _, _, _} = TaskReview.selected(review)
    view = Presentation.build(TaskReview.show_diff(review, key, [{:added, "fixed"}]))
    lines = String.split(view.text, "\n")

    for {label, command} <- [
          {"Keep all", :task_review_keep_all},
          {"Hide diff", :task_review_diff},
          {"Go to", :task_review_jump},
          {"Close", :task_review_close},
          {"Talk", :task_review_conversation},
          {"Quickfix", :task_review_quickfix}
        ] do
      {text, row} = Enum.find(Enum.with_index(lines), &String.contains?(elem(&1, 0), label))
      assert Minga.Core.Unicode.display_width(text) <= 27
      {byte, length} = :binary.match(text, label)
      assert Presentation.action_at(view.targets, row, byte + length - 1) == {:command, command}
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

    assert hd(lines) =~ "y Keep"
    assert Enum.at(lines, projection.cursor_row) =~ "└─› L1:1 replaced 1→1 line"
    assert Presentation.action_at(projection.targets, projection.cursor_row, 14) == {:select, key}
    assert Presentation.action_at(projection.targets, projection.cursor_row + 1, 7) == nil
    assert Enum.at(lines, projection.cursor_row + 1) == "   - original"
    assert Enum.at(lines, projection.cursor_row + 2) == "   + änderung"

    for name <- [:astrodark, :catppuccin_frappe, :catppuccin_latte] do
      theme = Theme.get!(name)
      decorations = Presentation.decorate(Decorations.new(), projection, theme)
      assert Decorations.generated_row_background(decorations, 0) == theme.popup.bg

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

  test "UTF-8 key styling ends at the grapheme and hit targets remain source bytes" do
    buffer = changed_buffer("änderung")
    review = TaskReview.refresh(TaskReview.new("task", "Unicode"), [offer(buffer, "café.ex")], [])
    projection = Presentation.build(review)
    decorations = Presentation.decorate(Decorations.new(), projection, Theme.get!(:minga_default))

    {text, line} =
      projection.text
      |> String.split("\n")
      |> Enum.with_index()
      |> Enum.find(fn {text, _line} -> String.contains?(text, "↩") end)

    spans = Decorations.highlights_for_line(decorations, line)
    segments = Decorations.merge_highlights([{text, Face.new()}], spans, line)
    assert for({key, %{bold: true}} <- segments, do: key) == ["=", "↩", "q"]

    {jump_byte, _} = :binary.match(text, "↩")
    {close_byte, _} = :binary.match(text, "Close")

    assert {:command, :task_review_jump} =
             Presentation.action_at(projection.targets, line, jump_byte)

    assert {:command, :task_review_close} =
             Presentation.action_at(projection.targets, line, close_byte)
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
