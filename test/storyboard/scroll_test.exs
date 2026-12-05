defmodule Minga.Storyboard.ScrollTest do
  @moduledoc """
  Scrolling the realistic fixture file the way a working day does, by keys and by the wheel, checked against what the committed frame presents.

  Both frontends move their own presentation offset for a wheel or touchpad gesture and report it as one `scroll_batch` intent; the BEAM commits the position and the frontend drops its offset. These tests send that intent (`Session.wheel/2`) and read the committed viewport and rows (`Session.presented/1`), so they prove the BEAM half of each scrolling contract on the real file: the rows a frontend shows once its local offset is gone. The frontend halves live in `go/tui/internal/ui/storyboard_scroll_test.go` and `macos/Tests/MingaTests/StoryboardScrollTests.swift`.

  Each describe block names the scrolling bug it guards.
  """

  use ExUnit.Case, async: true

  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Session
  alias MingaEditor.Frontend.Capabilities

  @moduletag :storyboard

  @file_lines Session.fixture_project()
              |> Path.join(Session.default_file())
              |> File.read!()
              |> String.split("\n")

  @last_line length(@file_lines) - 1

  # The file ends with a newline, which ends its last line of text instead of starting another (#4687), so the empty
  # last line after it never comes to the top alone.
  "" = List.last(@file_lines)
  @last_text_line @last_line - 1

  # The start file opens with its cursor on line 293, the last row above the bottom scroll margin of a 35-row window.
  @start_line elem(Session.default_cursor(), 0)
  @start_top 264
  @rows 35
  @half_page div(@rows, 2)

  describe "text width available to horizontal cursor motion" do
    for {frontend, line_count, reserved} <- [
          {:tui, 40, 1},
          {:tui, 1, 0},
          {:native_gui, 40, 0}
        ] do
      test "#{frontend} with #{line_count} lines reserves #{reserved} scrollbar cells" do
        session =
          Session.start(
            rendering: :enabled,
            file_name: "notes.txt",
            content:
              String.duplicate("x", 200) <> String.duplicate("\nshort", unquote(line_count) - 1),
            cursor: {0, 0},
            capabilities: %Capabilities{frontend_type: unquote(frontend), semantic_ui: true}
          )
          |> Session.open_file()
          |> paste_prompt(":", "set nowrap")
          |> Session.settle()

        try do
          session = Session.press(session, "$")
          presented = Session.presented(session)

          %{geometry: %{viewport: %{cols: pane_cols}}} =
            Minga.Test.HeadlessPort.window(session.ctx.port, Session.window_id(session))

          assert cursor(session) == {0, 199}
          assert presented.text_cols == pane_cols - unquote(reserved)
          assert presented.left == 200 - presented.text_cols
        after
          Session.stop(session)
        end
      end
    end
  end

  describe "bug 1: keys and the wheel reach the same viewport" do
    setup :open_file

    test "the file opens where the scroll tests expect it", %{session: session} do
      assert %{top: @start_top, rows: @rows} = Session.presented(session)
      assert cursor(session) == Session.default_cursor()
    end

    test "ten ⌃e presses and a ten-line wheel scroll commit the same top", %{session: session} do
      by_keys = session |> Session.press(String.duplicate("⌃e ", 10)) |> Session.presented()
      by_wheel = fresh() |> Session.wheel(10) |> Session.presented()

      assert by_keys.top == @start_top + 10
      assert by_wheel.top == by_keys.top
      assert by_wheel.visible == by_keys.visible
    end

    test "⌃d and a half-page wheel scroll commit the same top", %{session: session} do
      by_keys = session |> Session.press("⌃d") |> Session.presented()
      by_wheel = fresh() |> Session.wheel(@half_page) |> Session.presented()

      assert by_keys.top == @start_top + @half_page
      assert by_wheel.top == by_keys.top
    end

    test "⌃u and a half-page wheel scroll back up commit the same top", %{session: session} do
      by_keys = session |> Session.press("⌃d ⌃u") |> Session.presented()

      by_wheel =
        fresh() |> Session.wheel(@half_page) |> Session.wheel(-@half_page) |> Session.presented()

      assert by_wheel.top == @start_top

      assert by_keys.top == by_wheel.top,
             "⌃d ⌃u left the view at line #{by_keys.top}; the wheel returned to #{by_wheel.top}"
    end

    test "the wheel scrolls a wrapped window by visual rows, as ⌃e does", %{session: session} do
      session = wrap(session)
      before = Session.presented(session)
      by_keys = session |> Session.press(String.duplicate("⌃e ", 10)) |> Session.presented()
      by_wheel = fresh() |> wrap() |> Session.wheel(10) |> Session.presented()

      refute by_wheel.top == before.top and by_wheel.row_offset == before.row_offset
      assert {by_wheel.top, by_wheel.row_offset} == {by_keys.top, by_keys.row_offset}
      assert by_wheel.visible == by_keys.visible
    end
  end

  describe "bug 2: rows at the scrolled position are the file's content" do
    setup :open_file

    # Like Neovim, Zed and VS Code, the wheel scrolls past the end until the last line of text is the top row.
    test "a long wheel scroll shows the file's lines at the new top, down to the last line", %{
      session: session
    } do
      presented = session |> Session.wheel(1_000) |> Session.presented()

      assert presented.top == @last_text_line
      assert_rows_are_file(presented)
      assert presented.last_row_visible?
    end

    test "every step of a continuous wheel scroll shows the file's lines at its top", %{
      session: session
    } do
      Enum.reduce(1..12, {session, @start_top}, fn _step, {session, top} ->
        session = Session.wheel(session, 3)
        presented = Session.presented(session)
        expected = min(top + 3, length(@file_lines) - @rows)

        assert presented.top == expected
        assert_rows_are_file(presented)
        {session, expected}
      end)
    end

    test "scrolling back up by the wheel shows the lines above, not the rows it left", %{
      session: session
    } do
      presented = session |> Session.wheel(-1_000) |> Session.presented()

      assert presented.top == 0
      assert_rows_are_file(presented)
    end

    test "a wrapped window scrolled far shows the file's text at its top", %{session: session} do
      presented = session |> wrap() |> Session.wheel(100) |> Session.presented()

      assert presented.top > @start_top
      assert_wrapped_rows_are_file(presented)
    end
  end

  describe "bug 3: the wheel view stays put when the cursor is off-screen" do
    setup :open_file

    test "the wheel moves the view but never the cursor", %{session: session} do
      session = Session.wheel(session, 100)
      presented = Session.presented(session)

      assert cursor(session) == Session.default_cursor()
      assert presented.top > @start_line, "the cursor line should now be above the view"
    end

    test "frames that do not move the cursor keep the scrolled view", %{session: session} do
      session = Session.wheel(session, 100)
      scrolled = Session.presented(session)

      for {label, change} <- [
            {"a background warning", &Session.interrupt(&1, "The test watcher stopped")},
            {"Escape in Normal mode", &Session.press(&1, "esc")},
            {"another frame after a short pause", &Session.press(&1, "(pause)")}
          ] do
        presented = session |> change.() |> Session.presented()

        assert presented.top == scrolled.top,
               "#{label} snapped the view from line #{scrolled.top} back to #{presented.top}"

        assert cursor(session) == Session.default_cursor()
      end
    end

    # A frontend reports its grid again whenever its row fit or its chrome changes (ADR-0001), so a resize to the
    # same grid is an ordinary event while you read a scrolled file.
    test "a frontend's grid report keeps the scrolled view", %{session: session} do
      session = Session.wheel(session, 100)
      scrolled = Session.presented(session)
      presented = session |> Session.resize(120, 36) |> Session.presented()

      assert presented.top == scrolled.top,
             "the grid report moved the view from line #{scrolled.top} to #{presented.top}"

      assert cursor(session) == Session.default_cursor()
    end

    test "a grid report keeps a view scrolled past the end of the file", %{session: session} do
      session = Session.wheel(session, 1_000)
      presented = session |> Session.resize(120, 30) |> Session.presented()

      assert presented.top == @last_text_line,
             "the grid report moved the view from the last line of text to line #{presented.top}"
    end

    test "a wrapped window keeps its wheel view through frames that do not move the cursor", %{
      session: session
    } do
      session = session |> wrap() |> Session.wheel(100)
      scrolled = Session.presented(session)
      presented = session |> Session.interrupt("The test watcher stopped") |> Session.presented()

      assert {presented.top, presented.row_offset} == {scrolled.top, scrolled.row_offset}
    end

    test "⌃d and ⌃u after a wheel scroll page from the scrolled view, not back at the cursor", %{
      session: session
    } do
      session = Session.wheel(session, 50)
      scrolled = Session.presented(session)
      assert scrolled.top > @start_line, "the cursor line should be above the view"

      down = Session.press(session, "⌃d")
      assert Session.presented(down).top == scrolled.top + @half_page

      up = Session.press(down, "⌃u")
      assert Session.presented(up).top == scrolled.top
    end

    test "the next cursor motion brings the cursor back into view", %{session: session} do
      session = session |> Session.wheel(100) |> Session.press("j")
      presented = Session.presented(session)
      {line, _col} = cursor(session)

      assert line == @start_line + 1
      assert line in presented.top..(presented.top + presented.rows - 1)
    end
  end

  describe "bug 4: the bottom of a wrapped buffer is reachable" do
    # At 60 columns most code lines near the end of the file wrap, so the last screen is mostly continuation rows.
    setup :open_narrow_file

    test "the narrow wrapped window really wraps the end of the file", %{session: session} do
      presented = session |> Session.press("G") |> Session.presented()

      assert presented.total_visual_rows > presented.total_lines
      assert Enum.any?(presented.visible, &(&1.kind == :wrap_continuation))
    end

    test "G shows the last visual row on the bottom row", %{session: session} do
      session = Session.press(session, "G")
      presented = Session.presented(session)

      assert cursor(session) == {@last_line, 0}
      assert presented.last_row_visible?, last_row_report(presented)
      assert length(presented.visible) == presented.rows
    end

    test "a long wheel scroll shows the last visual row", %{session: session} do
      presented = session |> Session.wheel(2_000) |> Session.presented()

      assert presented.last_row_visible?, last_row_report(presented)
      assert Enum.any?(presented.visible, &(&1.line == @last_line))
    end

    # Like Neovim, Zed and VS Code, and like an unwrapped pane, the wheel goes past the end of the file.
    test "the wheel stops with the last line of text at the top", %{session: session} do
      presented = session |> Session.wheel(2_000) |> Session.presented()

      assert {presented.top, presented.row_offset} == {@last_text_line, 0}
      assert [%{line: @last_text_line}, %{line: @last_line}] = presented.visible
      assert presented.last_row_visible?
    end

    test "⌃f repeated to the end shows the last visual row", %{session: session} do
      session = Session.press(session, String.duplicate("⌃f ", 12))
      presented = Session.presented(session)

      assert presented.last_row_visible?, last_row_report(presented)
    end
  end

  describe "a wrapped pane scrolls past the end of the file" do
    setup :open_narrow_file

    test "a view scrolled past the end stays through frames that do not move the cursor", %{
      session: session
    } do
      session = Session.wheel(session, 2_000)
      scrolled = Session.presented(session)

      for {label, change} <- [
            {"a background warning", &Session.interrupt(&1, "The test watcher stopped")},
            {"Escape in Normal mode", &Session.press(&1, "esc")}
          ] do
        presented = session |> change.() |> Session.presented()

        assert {presented.top, presented.row_offset} == {scrolled.top, scrolled.row_offset},
               "#{label} moved the view from #{scrolled.top}+#{scrolled.row_offset} to " <>
                 "#{presented.top}+#{presented.row_offset}"
      end
    end

    test "the wheel scrolls back up from the view past the end, not from the last full page", %{
      session: session
    } do
      presented = session |> Session.wheel(2_000) |> Session.wheel(-3) |> Session.presented()

      # Three rows above the last line of text, its one row, and the empty line after the final newline.
      assert [_, _, _, _, _] = presented.visible
      assert presented.last_row_visible?
    end

    test "⌃e goes past the end until the last line of text is the top row, keeping the cursor in view",
         %{
           session: session
         } do
      session = Session.press(session, "G " <> String.duplicate("⌃e ", 40))
      presented = Session.presented(session)

      assert [%{line: @last_text_line}, %{line: @last_line}] = presented.visible
      assert cursor(session) == {@last_line, 0}
    end

    test "⌃d goes past the end with the wheel, and the cursor stops on the last line", %{
      session: session
    } do
      # Each ⌃d and each half-page wheel scroll commit the same view, down to the last line of text at the top.
      {final, by_wheel} =
        Enum.reduce_while(1..30, {session, fresh_narrow()}, fn step, {by_keys, by_wheel} ->
          by_keys = Session.press(by_keys, "⌃d")
          by_wheel = Session.wheel(by_wheel, @half_page)
          keys = Session.presented(by_keys)
          wheel = Session.presented(by_wheel)

          assert {keys.top, keys.row_offset} == {wheel.top, wheel.row_offset},
                 "⌃d number #{step} committed #{keys.top}+#{keys.row_offset}; " <>
                   "the wheel committed #{wheel.top}+#{wheel.row_offset}"

          {line, _col} = cursor(by_keys)

          assert line in Enum.map(keys.visible, & &1.line),
                 "⌃d number #{step} left the cursor off screen"

          if match?([%{line: @last_text_line}, %{line: @last_line}], keys.visible),
            do: {:halt, {by_keys, by_wheel}},
            else: {:cont, {by_keys, by_wheel}}
        end)

      Session.stop(by_wheel)
      assert [%{line: @last_text_line}, %{line: @last_line}] = Session.presented(final).visible
      assert cursor(final) == {@last_line, 0}
    end

    test "zt on the last line brings it to the top, past the end of the file", %{session: session} do
      session = Session.press(session, "G z t")
      presented = Session.presented(session)

      assert presented.top == @last_line
      assert [%{line: @last_line}] = presented.visible
      assert cursor(session) == {@last_line, 0}
    end

    test "G after a wheel scroll past the end keeps the view past the end", %{session: session} do
      session = session |> Session.wheel(2_000) |> Session.press("G")
      presented = Session.presented(session)

      assert cursor(session) == {@last_line, 0}
      assert length(presented.visible) < presented.rows
      assert presented.last_row_visible?
    end

    test "a search that jumps down to the end puts the last row on the bottom row", %{
      session: session
    } do
      # Only the confirmed search matters here. Paste the query instead of searching every prefix.
      session = paste_prompt(session, "/", "normalize_path(path)") |> Session.settle()
      # `n` from the top jumps with the prompt closed, so the pane has all its rows.
      session = Session.press(session, "gg n")
      presented = Session.presented(session)

      assert elem(cursor(session), 0) == @last_line - 2
      assert length(presented.visible) == presented.rows
      assert presented.last_row_visible?, last_row_report(presented)
    end

    test "a grid report keeps a wrapped view scrolled past the end", %{session: session} do
      session = Session.wheel(session, 2_000)
      scrolled = Session.presented(session)

      taller = session |> Session.resize(60, 30) |> Session.presented()
      assert {taller.top, taller.row_offset} == {scrolled.top, scrolled.row_offset}

      # A new width rewraps the lines, so only the top line stays.
      wider = session |> Session.resize(80, 30) |> Session.presented()
      assert wider.top == scrolled.top
    end
  end

  # The wheel and ⌃e stop with the last line of text on the top row, as in Neovim. A final newline ends that line
  # instead of starting another, so the empty line after it is not a line of text and never comes to the top alone.
  describe "scrolling past the end keeps the last line of text in view (#4687)" do
    @numbered Enum.map_join(0..79, "\n", &"line #{&1}")

    test "without a final newline the wheel and ⌃e stop with the last line on the top row" do
      for presented <- scrolled_to_end(@numbered) do
        assert presented.top == 79
        assert [%{line: 79, text: "line 79"}] = presented.visible
      end
    end

    test "with a final newline the wheel and ⌃e stop with the last line of text on the top row" do
      for presented <- scrolled_to_end(@numbered <> "\n") do
        assert presented.top == 79
        assert [%{line: 79, text: "line 79"}, %{line: 80, text: ""}] = presented.visible
      end
    end

    test "a wrapped last line stops with its first row on the top row" do
      long = String.duplicate("wrapped words ", 12)

      for content <- [@numbered <> "\n" <> long <> "\n", @numbered <> "\n" <> long] do
        for presented <- scrolled_to_end(content, width: 60, wrap: true) do
          assert {presented.top, presented.row_offset} == {80, 0}

          assert [%{line: 80, kind: :normal}, %{line: 80, kind: :wrap_continuation} | _] =
                   presented.visible
        end
      end
    end

    test "an empty file and a file that is only a newline show an empty line and do not scroll" do
      for content <- ["", "\n"], presented <- scrolled_to_end(content) do
        assert presented.top == 0
        assert [%{line: 0, text: ""} | _] = presented.visible
      end
    end
  end

  # The task-review scenes seed three agent edits on lines 259 to 261, below the start view. The view follows the
  # cursor only when a frame draws it, so the seeded view depended on whether a frame happened to land between two
  # edits, and themes of one scene drew the file at different tops.
  describe "seeded review edits are each drawn, so the view stops in the same place every run" do
    test "the first edit's frame scrolls the file up to it and the later edits stay in view" do
      session = Session.start(rendering: :enabled, review_edits: review_edits())

      scroll_margin =
        Minga.Buffer.get_option(EditorCase.active_buffer(session.ctx), :scroll_margin)

      assert %{top: top} = Session.presented(session)
      assert cursor(session) == {261, 79}

      assert top == 259 - scroll_margin,
             "the view stopped at line #{top}, as if the first edit's frame was never drawn"
    end
  end

  @spec review_edits() :: [tuple()]
  defp review_edits do
    source = Minga.Buffer.EditSource.minga("plan-limit", "scroll")
    file = Session.default_file()

    [
      Session.fixture_edit(file, 259, "line: line_num,", "line: max(line_num, 1),", source),
      Session.fixture_edit(file, 260, "col: col,", "col: min(col, byte_size(text)),", source),
      Session.fixture_edit(
        file,
        261,
        ~S'text: String.trim_trailing(text, "\n")',
        ~S'text: String.trim_trailing(text, "\n") |> String.trim_trailing("\r")',
        source
      )
    ]
  end

  defp open_file(_context), do: %{session: fresh()}
  defp open_narrow_file(_context), do: %{session: fresh_narrow()}

  # The view after a long wheel scroll down and after many ⌃e presses, for a plain text start file with this content.
  # A plain text file has no grammar, so an empty file has no highlights to wait for.
  @spec scrolled_to_end(String.t(), keyword()) :: [Session.presented()]
  defp scrolled_to_end(content, opts \\ []) do
    for scroll <- [&Session.wheel(&1, 1_000), &Session.press(&1, String.duplicate("⌃e ", 200))] do
      session =
        Session.start(
          rendering: :enabled,
          file_name: "notes.txt",
          content: content,
          width: Keyword.get(opts, :width, 120)
        )
        |> Session.open_file()

      session = if Keyword.get(opts, :wrap, false), do: wrap(session), else: session
      presented = session |> scroll.() |> Session.presented()
      Session.stop(session)
      presented
    end
  end

  @spec fresh() :: Session.t()
  defp fresh, do: Session.start(rendering: :enabled) |> Session.open_file()

  @spec fresh_narrow() :: Session.t()
  defp fresh_narrow,
    do: Session.start(rendering: :enabled, width: 60) |> Session.open_file() |> wrap()

  @spec wrap(Session.t()) :: Session.t()
  defp wrap(session), do: paste_prompt(session, ":", "set wrap") |> Session.settle()

  @spec paste_prompt(Session.t(), String.t(), String.t()) :: Session.t()
  defp paste_prompt(session, opener, text) do
    session = Session.press(session, opener)
    send(session.ctx.editor, {:minga_input, {:paste_event, text}})
    Session.press(session, "↩")
  end

  @spec cursor(Session.t()) :: {non_neg_integer(), non_neg_integer()}
  defp cursor(session) do
    session.ctx |> EditorCase.active_window_buffer() |> Minga.Buffer.cursor()
  end

  @spec assert_rows_are_file(Session.presented()) :: :ok
  defp assert_rows_are_file(presented) do
    # Past the end of the file the rows below the last line are empty.
    assert length(presented.visible) == min(presented.rows, length(@file_lines) - presented.top)

    for {row, rank} <- Enum.with_index(presented.visible) do
      assert row.line == presented.top + rank,
             "row #{rank} shows line #{row.line}, expected #{presented.top + rank}"

      assert row.text == Enum.at(@file_lines, row.line),
             "row #{rank} shows #{inspect(row.text)} for line #{row.line}"
    end

    :ok
  end

  # A wrapped line's rows, read in order, spell the line; the first visible group may start mid-line.
  @spec assert_wrapped_rows_are_file(Session.presented()) :: :ok
  defp assert_wrapped_rows_are_file(presented) do
    assert length(presented.visible) == presented.rows

    presented.visible
    |> Enum.chunk_by(& &1.line)
    |> Enum.each(fn [%{line: line} | _] = rows ->
      text = Enum.map_join(rows, "", & &1.text)
      file = Enum.at(@file_lines, line)

      assert String.contains?(normalize(file), normalize(text)),
             "line #{line} shows #{inspect(text)}, which is not the file's #{inspect(file)}"
    end)
  end

  @spec normalize(String.t()) :: String.t()
  defp normalize(text), do: String.replace(text, ~r/\s+/, " ")

  @spec last_row_report(Session.presented()) :: String.t()
  defp last_row_report(presented) do
    shown = presented.visible |> Enum.map(& &1.line) |> Enum.uniq() |> Enum.join(", ")

    "the last visual row (line #{@last_line}) is not presented: top #{presented.top}+#{presented.row_offset}, " <>
      "#{presented.rows} rows of #{presented.total_visual_rows}, lines shown: #{shown}"
  end
end
