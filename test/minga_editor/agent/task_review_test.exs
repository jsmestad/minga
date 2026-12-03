defmodule MingaEditor.Agent.TaskReviewTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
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

    review = TaskReview.refresh(TaskReview.new("task", "Fix retries"), files.(), [])
    assert [] = TaskReview.locations(review)
    %{text: text, cursor_row: row} = Presentation.build(review)
    assert text =~ "  Kept\n  a.ex · 1 change"
    assert text =~ "  Rejected\n  z.ex · 1 change"
    assert Enum.at(String.split(text, "\n"), row) == "  Passt. All changes reviewed."
    assert [_] = :binary.matches(text, "Passt.")
    refute text =~ "Unreviewed"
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
    refute text =~ "No changes to review."
  end

  test "rows keep Unicode text, styled diff signs, and exact change identity together" do
    buffer = changed_buffer("änderung")

    review =
      TaskReview.refresh(TaskReview.new("task", "New task"), [offer(buffer, "café.ex")], [])

    assert {key, _, _, _, {:snippet, "änderung"}} = TaskReview.selected(review)
    review = TaskReview.show_diff(review, key, [{:removed, "original"}, {:added, "änderung"}])
    projection = Presentation.build(review)
    lines = String.split(projection.text, "\n")

    assert Enum.take(lines, 2) == ["  Task review", "  Changes to café.ex"]
    assert Enum.at(lines, projection.cursor_row) =~ "└─ › L1:1  änderung"
    assert Presentation.action_at(projection.targets, projection.cursor_row, 14) == {:select, key}
    assert Presentation.action_at(projection.targets, projection.cursor_row + 1, 7) == nil
    assert Enum.at(lines, projection.cursor_row + 1) == "       - original"
    assert Enum.at(lines, projection.cursor_row + 2) == "       + änderung"

    for name <- [:astrodark, :catppuccin_frappe, :catppuccin_latte] do
      theme = Theme.get!(name)
      decorations = Presentation.decorate(Decorations.new(), projection, theme)
      assert Decorations.generated_row_background(decorations, 0) == theme.popup.bg
      assert [%{style: %{fg: header_fg}}] = Decorations.highlights_for_line(decorations, 0)
      assert header_fg == theme.popup.fg
      keep_row = Enum.find_index(lines, &String.contains?(&1, "y Keep"))
      assert Decorations.generated_row_background(decorations, keep_row) == nil
      assert Decorations.generated_row_background(decorations, projection.cursor_row) == nil

      for {offset, fg} <- [{1, theme.git.deleted_fg}, {2, theme.git.added_fg}] do
        line = projection.cursor_row + offset
        assert Decorations.generated_row_background(decorations, line) == nil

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

  test "an empty generic review identifies the task and offers no empty tree sections" do
    %{text: text, cursor_row: row} =
      Presentation.build(TaskReview.new("draft-abcdef", "Minga task"))

    assert String.starts_with?(text, "  Task review\n  Task · draft-abcdef\n")
    assert Enum.at(String.split(text, "\n"), row) == "  No changes to review."
    assert text =~ "SPC a a Tasks"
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
