defmodule Minga.Test.Storyboard.Scenarios.Navigation do
  @moduledoc """
  Registry entries for keyboard navigation through the realistic fixture project: paging, jumps, scroll commands, the scroll margin, horizontal scroll, folds, search, diagnostics, matching pairs, the jump list and long lists.

  Each entry ends on its own frame and checks where the cursor and the committed viewport land. The ids belong to the journeys whose keys they press (`edit`, `search`, `code`, `files`). They live together because they share the window checks, and they come first in the registry because each one is a narrower frame than the resting view or surface it shares a screen with (`edit.plain`, `code.diagnostics.in_file`, `files.project_find`).

  Every entry renders (`rendering: :enabled`), so the model carries the committed viewport (`Minga.Test.Storyboard.Model.window/0`). The start file opens with its cursor on line 293 in a 35-row window whose top is line 264, so the cursor sits on the last row above the bottom scroll margin. The scroll margin is the `scroll_margin` default, 5 rows.

  A reach path is chosen so that its frame is not also another entry's frame: the cursor line, and where it sits in the window, name the scenario.
  """

  import ExUnit.Assertions

  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Scenarios.Edit
  alias Minga.Test.Storyboard.Session

  @search Session.default_file()
  @go_reader "tui/internal/port/reader.go"

  @start_line elem(Session.default_cursor(), 0)
  @start_top 264
  @rows 35
  @margin 5
  @half div(@rows, 2)
  @lines 408

  # The long line of the moduledoc: 342 columns of ripgrep flags.
  @long_line 20

  # `@search_timeout_ms` is used on line 378 and declared on line 37: both off-screen from the start.
  @search_below 378
  @search_above 37

  # The `{` that opens `ReadPackets` in the Go reader and its `}` 37 lines below, more than a window apart.
  @brace_open Session.fixture_position(@go_reader, 68, "{")
  @brace_close 105

  # A project with more files than the find-file picker lists at once.
  @inventory for index <- 1..300,
                 do: "lib/ledger/reports/monthly_#{String.pad_leading("#{index}", 3, "0")}.ex"

  @doc "Every navigation entry."
  @spec entries() :: [Entry.t()]
  def entries do
    edit_entries() ++ search_entries() ++ code_entries() ++ files_entries()
  end

  @spec edit_entries() :: [Entry.t()]
  defp edit_entries do
    [
      editor("edit.nav.half_page_down", "1 ⌃d", &cursor_line?(&1, @start_line + @half), [
        Check.new(
          "⌃d moves the cursor and the view down half a window together",
          &assert_scrolled(&1, @half)
        )
      ]),
      editor("edit.nav.half_page_up", "1 ⌃u", &cursor_line?(&1, @start_line - @half), [
        Check.new(
          "⌃u moves the cursor and the view up half a window together",
          &assert_scrolled(&1, -@half)
        )
      ]),
      editor("edit.nav.page_down", "1 ⌃f", &cursor_moved?(&1, (@rows - 2)..@rows), [
        Check.new(
          "⌃f moves the view down a window, keeping at most two lines, with the cursor",
          &assert_paged(&1, 1)
        )
      ]),
      editor("edit.nav.page_up", "1 ⌃b", &cursor_moved?(&1, -@rows..-(@rows - 2)//1), [
        Check.new(
          "⌃b moves the view up a window, keeping at most two lines, with the cursor",
          &assert_paged(&1, -1)
        )
      ]),
      editor("edit.nav.last_line", "1 G", &cursor_line?(&1, @lines - 1), [
        Check.new("G puts the last line on the bottom row", fn model ->
          assert %{cursor: {407, 0}, top: 373, last_line_shown?: true} = model.window
          model
        end)
      ]),
      editor("edit.nav.first_line", "1 G g g", &cursor_line?(&1, 0), [
        Check.new("g g returns to the first line at the top", fn model ->
          assert %{cursor: {0, _}, top: 0} = model.window
          model
        end)
      ]),
      editor("edit.nav.center", "1 z z", &cursor_row?(&1, @start_line, @half), [
        Check.new("z z puts the cursor line in the middle row", fn model ->
          assert %{cursor: {@start_line, _}, top: top} = model.window
          assert top == @start_line - @half
          model
        end)
      ]),
      editor("edit.nav.cursor_top", "1 M z t", &cursor_row?(&1, @start_top + @half, @margin), [
        Check.new("z t puts the cursor line at the top, inside the scroll margin", fn model ->
          assert %{cursor: {line, _}, top: top} = model.window
          assert line == @start_top + @half
          assert top == line - @margin
          model
        end)
      ]),
      editor(
        "edit.nav.cursor_bottom",
        "1 M z b",
        &cursor_row?(&1, @start_top + @half, @rows - 1 - @margin),
        [
          Check.new(
            "z b puts the cursor line at the bottom, inside the scroll margin",
            fn model ->
              assert %{cursor: {line, _}, top: top} = model.window
              assert line == @start_top + @half
              assert top == line - (@rows - 1 - @margin)
              model
            end
          )
        ]
      ),
      editor("edit.nav.margin_bottom", "1 j", &cursor_line?(&1, @start_line + 1), [
        Check.new(
          "j into the bottom scroll margin scrolls one line and keeps the margin",
          fn model ->
            assert %{cursor: {line, _}, top: top} = model.window
            assert top == @start_top + 1
            assert line - top == @rows - 1 - @margin
            model
          end
        )
      ]),
      editor("edit.nav.margin_top", "1 25k", &cursor_line?(&1, @start_line - 25), [
        Check.new(
          "k into the top scroll margin scrolls one line and keeps the margin",
          fn model ->
            assert %{cursor: {line, _}, top: top} = model.window
            assert top == @start_top - 1
            assert line - top == @margin
            model
          end
        )
      ]),
      editor("edit.nav.long_line_end", "1 g g 20j $", &cursor_line?(&1, @long_line), [
        Check.new("$ on a 342-column line scrolls the view right to show the cursor", fn model ->
          assert %{cursor: {@long_line, col}, left: left, text_cols: cols} = model.window
          assert col == 341
          assert left > 0
          assert col >= left and col < left + cols
          model
        end),
        Check.new(
          "the view scrolls no further right than the end of the line needs",
          fn model ->
            assert %{cursor: {_line, col}, left: left, text_cols: cols} = model.window
            assert left == col - cols + 1
            model
          end
        )
      ]),
      editor(
        "edit.nav.folded_half_page",
        "z M z o ⌃d",
        &folded_away_from_top?/1,
        [
          Check.new("⌃d over closed folds lands the cursor on a visible line", fn model ->
            assert %{cursor: {line, _}, shown: shown} = model.window

            assert line in shown,
                   "the cursor is on line #{line}, inside a closed fold; the window shows #{inspect(shown)}"

            model
          end),
          Check.new("⌃d over closed folds scrolls the view by half a window of visible rows", fn
            model ->
              assert %{top: top} = model.window
              assert top > 0, "the view stayed at the top of the folded file"
              model
          end)
        ],
        # z M needs the parser's folds, so the file opens before the first key.
        open: true
      ),
      editor(
        "edit.nav.jump_list",
        "1 100G 300G ⌃o ⌃o ⌃i",
        &cursor_line?(&1, 99),
        [
          Check.new(
            "⌃o and ⌃i return to an off-screen jump with the cursor in view",
            &assert_cursor_in_view/1
          )
        ]
      ),
      Entry.built("edit.nav.matching_pair",
        start: [rendering: :enabled, file_name: @go_reader, cursor: @brace_open],
        reach: "1 %",
        recognize: &(Edit.plain?(&1) and cursor_line?(&1, @brace_close)),
        checks: [
          Check.new(
            "% on an opening brace jumps to its closing brace below the window",
            fn model ->
              assert %{cursor: {@brace_close, 0}} = model.window
              assert_cursor_in_view(model)
            end
          )
        ]
      )
    ]
  end

  @spec search_entries() :: [Entry.t()]
  defp search_entries do
    [
      editor(
        "search.buffer.next_offscreen",
        "1 /search_timeout_ms ↩ n",
        &cursor_line?(&1, @search_above),
        [
          Check.new(
            "n wraps to a match above the window and brings it into view",
            &assert_cursor_in_view/1
          )
        ]
      ),
      editor(
        "search.buffer.previous_offscreen",
        "1 /search_timeout_ms ↩ n N",
        &cursor_line?(&1, @search_below),
        [
          Check.new(
            "N returns to the match below the window and brings it into view",
            &assert_cursor_in_view/1
          )
        ]
      )
    ]
  end

  @spec code_entries() :: [Entry.t()]
  defp code_entries do
    [
      Entry.built("code.diagnostics.offscreen",
        start: [rendering: :enabled, diagnostics: diagnostics()],
        reach: "] e ] e ] e",
        recognize: &(Edit.home?(&1) and cursor_line?(&1, 380)),
        checks: [
          Check.new(
            "] e to a diagnostic below the window brings its line into view",
            &assert_cursor_in_view/1
          )
        ]
      )
    ]
  end

  @spec files_entries() :: [Entry.t()]
  defp files_entries do
    [
      Entry.built("files.project_find.list_end",
        start: [rendering: :enabled, file_picker_inventory: @inventory],
        reach: "1 SPC SPC ⌃k",
        recognize: &picker_at_end?/1,
        checks: [
          Check.new(
            "⌃k from the first match wraps to the last match the picker offers",
            fn model ->
              picker = model.ui.picker
              assert picker.filtered_count > 100
              assert picker.selected_index == length(picker.items) - 1
              assert selected_label(picker) =~ "monthly_#{picker.filtered_count}.ex"
              model
            end
          )
        ]
      ),
      Entry.built("files.tree.list_end",
        # A short window, so the tree has more rows than it can show.
        start: [rendering: :enabled, height: 8],
        reach: "1 SPC o p G",
        recognize: &tree_at_end?/1,
        checks: [
          Check.new("G in the tree selects its last row", fn model ->
            tree = model.ui.file_tree
            assert length(tree.rows) > 8
            assert List.last(tree.rows).id == tree.selected_id
            model
          end)
        ]
      )
    ]
  end

  @spec editor(String.t(), String.t(), (Model.t() -> boolean()), [Check.t()], keyword()) ::
          Entry.t()
  defp editor(id, reach, recognize, checks, start \\ []) do
    Entry.built(id,
      start: [rendering: :enabled] ++ start,
      reach: reach,
      recognize: &(Edit.plain?(&1) and recognize.(&1)),
      checks: checks
    )
  end

  @spec cursor_line?(Model.t(), non_neg_integer()) :: boolean()
  defp cursor_line?(%Model{window: %{cursor: {line, _col}}}, line), do: true
  defp cursor_line?(%Model{}, _line), do: false

  # The cursor moved from the start line by a number of lines in `range`.
  @spec cursor_moved?(Model.t(), Range.t()) :: boolean()
  defp cursor_moved?(%Model{window: %{cursor: {line, _col}}}, range),
    do: (line - @start_line) in range

  defp cursor_moved?(%Model{}, _range), do: false

  # The cursor is on `line`, `row` rows below the top of the window.
  @spec cursor_row?(Model.t(), non_neg_integer(), non_neg_integer()) :: boolean()
  defp cursor_row?(%Model{window: %{cursor: {line, _col}, top: top}}, line, row),
    do: line - top == row

  defp cursor_row?(%Model{}, _line, _row), do: false

  @spec folded_away_from_top?(Model.t()) :: boolean()
  defp folded_away_from_top?(%Model{window: %{cursor: {line, _col}, shown: shown}}),
    do: line > 0 and folded?(shown)

  defp folded_away_from_top?(%Model{}), do: false

  # A closed fold shows its first line and skips the rest, so the shown lines jump.
  @spec folded?([non_neg_integer()]) :: boolean()
  defp folded?(shown),
    do: shown |> Enum.chunk_every(2, 1, :discard) |> Enum.any?(fn [a, b] -> b > a + 1 end)

  @spec picker_at_end?(Model.t()) :: boolean()
  defp picker_at_end?(%Model{ui: %{picker: %{visible?: true} = picker}} = model) do
    model.picker_title =~ ~r/find file/i and picker.selected_index > 0 and
      picker.selected_index == length(picker.items) - 1
  end

  defp picker_at_end?(%Model{}), do: false

  @spec selected_label(Minga.RenderModel.UI.Picker.t()) :: String.t()
  defp selected_label(picker) do
    Enum.find_value(picker.items, "", fn item ->
      if item.activation_id == picker.selected_item_id, do: item.label
    end)
  end

  @spec tree_at_end?(Model.t()) :: boolean()
  defp tree_at_end?(
         %Model{ui: %{file_tree: %{rows: [_ | _] = rows, selected_id: selected}}} = model
       ),
       do: Model.open?(model, :file_tree) and List.last(rows).id == selected

  defp tree_at_end?(%Model{}), do: false

  # Paging keeps the cursor on its screen row: the cursor and the view move by the same lines.
  @spec assert_scrolled(Model.t(), integer()) :: Model.t()
  defp assert_scrolled(%Model{window: %{cursor: {line, _col}, top: top}} = model, lines) do
    assert line == @start_line + lines

    assert top == @start_top + lines,
           "the cursor moved #{lines} lines but the view moved #{top - @start_top} (top #{top})"

    model
  end

  # Vim keeps two lines of the old window on screen; a full window is also a page.
  @spec assert_paged(Model.t(), 1 | -1) :: Model.t()
  defp assert_paged(%Model{window: %{cursor: {line, _col}, top: top}} = model, direction) do
    moved = (top - @start_top) * direction

    assert moved in (@rows - 2)..@rows,
           "the view moved #{moved * direction} lines (top #{top}); a page is #{@rows - 2} to #{@rows}"

    assert line - top == @start_line - @start_top,
           "the cursor left its screen row: line #{line} on row #{line - top}"

    model
  end

  # The cursor is on a visible row, outside the scroll margins unless the window is clamped at an end of the file.
  @spec assert_cursor_in_view(Model.t()) :: Model.t()
  defp assert_cursor_in_view(%Model{window: window} = model) do
    %{cursor: {line, _col}, top: top, rows: rows, lines: lines, shown: shown} = window

    assert line in shown, "line #{line} is not in view; the window shows #{inspect(shown)}"

    assert line - top >= @margin or top == 0,
           "line #{line} is #{line - top} rows from the top (top #{top}); the margin is #{@margin}"

    assert top + rows - 1 - line >= @margin or top + rows >= lines,
           "line #{line} is #{top + rows - 1 - line} rows from the bottom (top #{top}); the margin is #{@margin}"

    model
  end

  # Three diagnostics in the start file below the cursor: `] e` steps to each in turn.
  @spec diagnostics() :: [{Path.t(), [Minga.Diagnostics.Diagnostic.t()]}]
  defp diagnostics do
    records =
      for {severity, line, token, message} <- [
            {:error, 295, "col: 0", "The pattern %{col: 0} can never match"},
            {:warning, 314, "flags", "variable \"flags\" is unused"},
            {:info, 380, ~S'"#{label} timed out"',
             "Say how long the scan ran before it timed out"}
          ] do
        {line, col} = Session.fixture_position(@search, line, token)

        %Minga.Diagnostics.Diagnostic{
          range: %{
            start_line: line,
            start_col: col,
            end_line: line,
            end_col: col + byte_size(token)
          },
          severity: severity,
          source: "Expert",
          message: message
        }
      end

    [{@search, records}]
  end
end
