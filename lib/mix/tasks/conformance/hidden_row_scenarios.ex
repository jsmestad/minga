defmodule Mix.Tasks.Conformance.HiddenRowScenarios do
  @moduledoc """
  Conformance transcripts for unwrapped resident stores with closed folds (#4388, protocol version 66).

  Each store comes from `MingaEditor.RenderModel.Window.RowLayout`, the layout the editor lays a resident window out
  with: a row for every line, a one-line fold header in its first line's place, and every virtual row, hidden or not.
  The hidden ranges are the layout's own. Payloads come from `WindowEncoder`, and every expectation is computed from
  the rows and the ranges, so no rank in this module is typed by hand.

  Store indices name rows (`rows`, `line_ranks`, `hidden_ranges`, `normalized_store_index`). Visible ranks are what a
  frontend presents (`visible_rows`, `scroll_bounds`, and the rank a pointer lands on). See
  `test/conformance/corpus/README.md`.
  """

  alias Minga.Core.Decorations
  alias Minga.Core.Face
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias Minga.Frontend.Adapter.GUI.WindowEncoder
  alias Minga.RenderModel.Window, as: RW
  alias Minga.RenderModel.Window.GutterMetrics
  alias Minga.RenderModel.Window.PaneGeometry
  alias Minga.RenderModel.Window.Row
  alias Minga.RenderModel.Window.RowDelta
  alias Minga.RenderModel.Window.ScrollPresentation
  alias Minga.RenderModel.Window.Viewport
  alias MingaEditor.FoldMap
  alias MingaEditor.RenderModel.Window.RowLayout

  @op_window_content 0x80
  @op_rows_delta 0xA2
  @below_slot 0x0800_0000

  # The rejected-frame transcript builds stores whose ranges break the rules on purpose, an empty range among them,
  # so a range here is looser than `RW.hidden_range/0`.
  @typep store :: %{
           rows: [Row.t()],
           hidden: [{non_neg_integer(), non_neg_integer()}],
           lines: non_neg_integer()
         }
  @typep transcript :: %{optional(String.t()) => term()}

  @doc "Builds every hidden-row transcript."
  @spec build_all() :: [transcript()]
  def build_all do
    [
      resident_fold_source_lines(),
      resident_fold_toggle_hidden_rows(),
      resident_adjacent_folds(),
      resident_fold_at_line_zero(),
      resident_fold_to_last_line(),
      resident_virtual_rows_around_fold(),
      resident_hidden_rows_rejected(),
      folded_resident_pointer_and_scroll_bounds(),
      resident_virtual_rows_after_fold(),
      resident_click_after_fold_above_view(),
      resident_wheel_after_fold_above_view()
    ]
  end

  # ── Store transcripts ─────────────────────────────────────────────────────

  @spec resident_fold_source_lines() :: transcript()
  defp resident_fold_source_lines do
    texts = ~w(alpha run one two three omega tail)
    closed = store(7, [{1, 4}], [], texts)
    grown = store(7, [{1, 5}], [], texts)
    opened = store(7, [], [], texts)

    win1 = resident(closed, full_refresh: true)
    win2 = resident(grown, full_refresh: false)
    win3 = resident(opened, full_refresh: false)

    transcript(
      "resident_fold_source_lines",
      "store",
      "A resident store with a closed fold over lines 1 to 4 holds a row for every line. The header stands for one line and takes line 1's place; lines 2 to 4 keep their rows, and the frame's hidden ranges hide them. Every row's line is the sum of the counts before it. The fold then also hides line 5: no row changes, so the frame is an A2 with no splice that carries only the new list. Then the fold opens: a one-row splice turns the header back into line 1's row, and the frame has no hidden-rows section, which means no row is hidden.",
      [
        frame(@op_window_content, "keyframe with lines 1 to 4 folded", encode(win1), win1, %{
          "line_ranks" => line_ranks(win1, [0, 1, 3, 4, 5, 6])
        }),
        frame(
          @op_rows_delta,
          "the fold also hides line 5: no splice, a new list",
          delta(win2, win1),
          win2,
          %{
            "line_ranks" => line_ranks(win2, [5, 6])
          }
        ),
        frame(@op_rows_delta, "the fold opens: one row and no list", delta(win3, win2), win3, %{
          "line_ranks" => line_ranks(win3, [1, 5, 6])
        })
      ]
    )
  end

  @spec resident_fold_toggle_hidden_rows() :: transcript()
  defp resident_fold_toggle_hidden_rows do
    specs = [{:above, 3, "a note on a line the fold hides"}]
    opened = store(8, [], specs)
    closed = store(8, [{2, 5}], specs)

    win1 = resident(opened, full_refresh: true)
    win2 = resident(closed, full_refresh: false)
    win3 = resident(opened, full_refresh: false)

    transcript(
      "resident_fold_toggle_hidden_rows",
      "store",
      "Closing a fold over lines 2 to 5 replaces one row, line 2's, with the fold header, and the frame names the rows the fold hides, the note above line 3 among them. Opening it replaces the header with line 2's row and clears the list. Neither frame sends a hidden row: the hidden rows stay in the store the whole time.",
      [
        frame(@op_window_content, "keyframe with no fold", encode(win1), win1, %{}),
        frame(@op_rows_delta, "the fold closes: one row and the list", delta(win2, win1), win2, %{
          "line_ranks" => line_ranks(win2, [2, 3, 6])
        }),
        frame(@op_rows_delta, "the fold opens: one row and no list", delta(win3, win2), win3, %{
          "line_ranks" => line_ranks(win3, [2, 3, 6])
        })
      ]
    )
  end

  @spec resident_adjacent_folds() :: transcript()
  defp resident_adjacent_folds do
    folded = store(9, [{1, 3}, {4, 6}], [])
    win = resident(folded, full_refresh: true, top: 7)

    transcript(
      "resident_adjacent_folds",
      "store",
      "Two closed folds that touch, lines 1 to 3 and 4 to 6. Each header stays visible, so the second header is the visible row between the two hidden ranges. The anchor is line 7, the fourth visible row.",
      [
        frame(@op_window_content, "keyframe with two adjacent folds", encode(win), win, %{
          "line_ranks" => line_ranks(win, [1, 2, 4, 5, 7]),
          "scroll_bounds" => scroll_bounds(win)
        })
      ]
    )
  end

  @spec resident_fold_at_line_zero() :: transcript()
  defp resident_fold_at_line_zero do
    folded = store(6, [{0, 3}], [])
    top = resident(folded, full_refresh: true)
    below = resident(folded, full_refresh: true, top: 4)

    transcript(
      "resident_fold_at_line_zero",
      "store",
      "A fold that starts at line 0: the header is store row 0, and the hidden range starts at row 1. Anchored on line 4, the anchor is the second visible row.",
      [
        frame(@op_window_content, "keyframe anchored on the header", encode(top), top, %{
          "line_ranks" => line_ranks(top, [0, 1, 3, 4]),
          "scroll_bounds" => scroll_bounds(top)
        }),
        frame(@op_window_content, "the same store anchored on line 4", encode(below), below, %{
          "scroll_bounds" => scroll_bounds(below)
        })
      ]
    )
  end

  @spec resident_fold_to_last_line() :: transcript()
  defp resident_fold_to_last_line do
    folded = store(8, [{3, 7}], [])
    win = resident(folded, full_refresh: true, top: 3)

    transcript(
      "resident_fold_to_last_line",
      "store",
      "A fold that ends on the last line: its hidden range runs to the end of the store, and the header is the last visible row.",
      [
        frame(@op_window_content, "keyframe with lines 3 to 7 folded", encode(win), win, %{
          "line_ranks" => line_ranks(win, [3, 4, 7]),
          "scroll_bounds" => scroll_bounds(win)
        })
      ]
    )
  end

  @spec resident_virtual_rows_around_fold() :: transcript()
  defp resident_virtual_rows_around_fold do
    specs = [
      {:above, 3, "above the header"},
      {:below, 3, "below the header"},
      {:above, 4, "on a hidden line"},
      {:below, 6, "below the last hidden line"},
      {:above, 7, "above the line after the fold"}
    ]

    folded = store(10, [{3, 6}], specs)
    # Anchored on the row above line 3: it is the second row of line 2's group.
    win = resident(folded, full_refresh: true, top: 2, offset: 1)

    transcript(
      "resident_virtual_rows_around_fold",
      "store",
      "Virtual rows around a fold over lines 3 to 6. The rows above and below the header line stay visible. The rows on hidden lines are hidden, including the row below the last hidden line. The row above the line after the fold stays visible, though it sits in the group of line 6, a hidden line. The anchor is the row above the header line, the second row of line 2's group.",
      [
        frame(@op_window_content, "keyframe with virtual rows around a fold", encode(win), win, %{
          "line_ranks" => line_ranks(win, [2, 3, 4, 6, 7]),
          "scroll_bounds" => scroll_bounds(win)
        })
      ]
    )
  end

  @spec resident_hidden_rows_rejected() :: transcript()
  defp resident_hidden_rows_rejected do
    folded = store(8, [{2, 5}], [])
    valid = resident(folded, full_refresh: true)

    # A store laid out the version 65 way: one header that stands for the fold's four lines, and no hidden rows.
    v65_rows =
      Enum.take(folded.rows, 2) ++
        [fold_row(2, header_text(2, 5), 4)] ++ Enum.drop(folded.rows, 6)

    v65 = resident(%{folded | rows: v65_rows, hidden: []}, full_refresh: true)

    cases = [
      {"the ranges are out of order",
       resident(%{folded | hidden: [{6, 1}, {3, 1}]}, full_refresh: true)},
      {"no visible row separates two ranges",
       resident(%{folded | hidden: [{3, 2}, {5, 1}]}, full_refresh: true)},
      {"a range hides no rows", resident(%{folded | hidden: [{3, 0}]}, full_refresh: true)},
      # Anchored on line 6, a visible row, so only the range's start breaks a rule.
      {"a range starts at store row 0",
       resident(%{folded | hidden: [{0, 2}]}, full_refresh: true, top: 6)},
      {"a range runs past the store", resident(%{folded | hidden: [{3, 6}]}, full_refresh: true)},
      {"the anchor's row is hidden", resident(folded, full_refresh: true, top: 4)},
      {"a fold header counts more than one line", v65}
    ]

    steps =
      Enum.flat_map(cases, fn {note, invalid} ->
        [
          frame(@op_window_content, "valid keyframe", encode(valid), valid, %{}),
          frame(@op_window_content, "rejected: " <> note, encode(invalid), valid, %{
            "store_rejected" => true
          })
        ]
      end)

    transcript(
      "resident_hidden_rows_rejected",
      "store",
      "Each rule a final unwrapped resident store must keep about hidden rows, broken once. A frontend rejects the whole frame and keeps the store, the hidden ranges and the anchor it had. A valid keyframe comes before each rejected frame.",
      steps
    )
  end

  # ── Input transcripts ─────────────────────────────────────────────────────

  @spec folded_resident_pointer_and_scroll_bounds() :: transcript()
  defp folded_resident_pointer_and_scroll_bounds do
    folded = store(50, [{10, 30}], [])
    win = resident(folded, full_refresh: true, top: 5, content_height: 10)
    below = resident(folded, full_refresh: true, top: 35, content_height: 10)
    offset = 4

    transcript(
      "folded_resident_pointer_and_scroll_bounds",
      "input",
      "An unwrapped resident store with lines 10 to 30 folded holds 50 rows, and 20 of them are hidden, so a local scroll works in the 30 visible rows. The committed anchor, line 5, is visible rank 5, and the last top a local scroll may reach is the last visible row. A pointer row resolves through the local offset to a visible rank, then to a store row, then to that row's line.",
      [
        frame(
          @op_window_content,
          "keyframe anchored at line 5, with lines 10 to 30 folded",
          encode(win),
          win,
          %{
            "anchor" => anchor(win),
            "scroll_bounds" => scroll_bounds(win)
          }
        ),
        inject_offset(offset),
        # Visible rank 5 + 4 + 1 is the fold header.
        pointer(win, offset, 1),
        # Visible rank 12 is the second row after the fold: line 32.
        pointer(win, offset, 3),
        frame(
          @op_window_content,
          "the same store anchored at line 35, below the fold",
          encode(below),
          below,
          %{
            "anchor" => anchor(below),
            "scroll_bounds" => scroll_bounds(below)
          }
        ),
        pointer(below, 0, 2)
      ]
    )
  end

  @spec resident_virtual_rows_after_fold() :: transcript()
  defp resident_virtual_rows_after_fold do
    specs = fn lens ->
      [{:above, 21, lens}, {:below, 25, "note one"}, {:below, 25, "note two"}]
    end

    folded = store(40, [{10, 20}], specs.("run test"))
    changed = store(40, [{10, 20}], specs.("debug test"))

    # Anchored on line 25, two rows into its group: the second note below it.
    win = resident(folded, full_refresh: true, top: 25, offset: 2, content_height: 10)
    changed_win = resident(changed, full_refresh: false, top: 25, offset: 2, content_height: 10)

    transcript(
      "resident_virtual_rows_after_fold",
      "input",
      "A resident store with a closed fold and virtual rows, as a window with code lenses holds it. The row above line 21, the first line after the fold, stays visible, though it sits in the group of line 20, a hidden line. The committed anchor is line 25 and the second row of its group, a virtual row below it, and a pointer on that row reports line 25. A new text for the row above line 21 replaces only that row.",
      [
        frame(
          @op_window_content,
          "keyframe anchored two rows into line 25's group",
          encode(win),
          win,
          %{
            "anchor" => anchor(win),
            "line_ranks" => line_ranks(win, [10, 20, 21, 25, 26]),
            "scroll_bounds" => scroll_bounds(win)
          }
        ),
        pointer(win, 0, 0),
        pointer(win, 0, 1),
        frame(
          @op_rows_delta,
          "the row above the line after the fold gets new text",
          delta(changed_win, win),
          changed_win,
          %{
            "line_ranks" => line_ranks(changed_win, [20, 21]),
            "scroll_bounds" => scroll_bounds(changed_win)
          }
        )
      ]
    )
  end

  @spec resident_click_after_fold_above_view() :: transcript()
  defp resident_click_after_fold_above_view do
    opened = resident(store(60, [], []), full_refresh: true, top: 40, content_height: 10)
    closed = resident(store(60, [{10, 30}], []), full_refresh: false, top: 40, content_height: 10)
    offset = 2

    transcript(
      "resident_click_after_fold_above_view",
      "input",
      "A local scroll of two rows from line 40, then a fold over lines 10 to 30 closes above the view. The anchor is still line 40, so the local offset survives, but line 40 is now visible rank 20. A click resolves through visible ranks to the row the user sees.",
      [
        frame(
          @op_window_content,
          "keyframe anchored at line 40 with no fold",
          encode(opened),
          opened,
          %{
            "scroll_bounds" => scroll_bounds(opened)
          }
        ),
        inject_offset(offset),
        frame(@op_rows_delta, "a fold closes above the view", delta(closed, opened), closed, %{
          "anchor" => anchor(closed),
          "offset_discarded" => discarded?(opened, closed),
          "scroll_bounds" => scroll_bounds(closed)
        }),
        pointer(closed, offset, 1)
      ]
    )
  end

  @spec resident_wheel_after_fold_above_view() :: transcript()
  defp resident_wheel_after_fold_above_view do
    closed = resident(store(60, [{10, 30}], []), full_refresh: true, top: 40, content_height: 10)
    opened = resident(store(60, [], []), full_refresh: false, top: 40, content_height: 10)

    transcript(
      "resident_wheel_after_fold_above_view",
      "input",
      "A wheel scroll of three rows from line 40 with lines 10 to 30 folded, then the fold opens above the view, then the wheel scrolls two more rows. The anchor is still line 40, now visible rank 40, so the offset of five rows counts from there.",
      [
        frame(
          @op_window_content,
          "keyframe anchored at line 40, lines 10 to 30 folded",
          encode(closed),
          closed,
          %{
            "scroll_bounds" => scroll_bounds(closed)
          }
        ),
        wheel(3),
        frame(@op_rows_delta, "the fold above the view opens", delta(opened, closed), opened, %{
          "anchor" => anchor(opened),
          "offset_discarded" => discarded?(closed, opened),
          "scroll_bounds" => scroll_bounds(opened)
        }),
        wheel(2),
        pointer(opened, 5, 1)
      ]
    )
  end

  # ── Stores from the row layout ────────────────────────────────────────────

  # The store `RowLayout` lays out for `lines` lines with closed window folds and virtual lines. `specs` are
  # `{:above | :below, line, text}`. A line's own row shows `texts` when given, or "line N".
  @spec store(
          non_neg_integer(),
          [{non_neg_integer(), non_neg_integer()}],
          list(),
          [String.t()] | nil
        ) ::
          store()
  defp store(lines, folds, specs, texts \\ nil) do
    layout = RowLayout.new(fold_map(folds), decorations(specs), lines)

    rows =
      Enum.flat_map(0..(lines - 1)//1, fn line ->
        {above, below} = RowLayout.virtual_lines(layout, line)
        text = if texts, do: Enum.at(texts, line), else: "line #{line}"

        head =
          case RowLayout.role(layout, line) do
            {:header, hidden} -> fold_row(line, header_text(line, line + hidden), 1)
            _line_or_hidden -> source_row(line, text)
          end

        # A row above a line sits in the group of the line before it, so that is the line a frontend gives it.
        above_line = max(line - 1, 0)

        virtual_rows(above, line, 0, above_line) ++
          [head] ++ virtual_rows(below, line, @below_slot, line)
      end)

    hidden = RowLayout.hidden_ranges(layout)

    unless RowLayout.store_rows(layout) == length(rows) do
      raise "conformance store for #{inspect(folds)} has #{length(rows)} rows, the layout #{RowLayout.store_rows(layout)}"
    end

    %{rows: rows, hidden: hidden, lines: lines}
  end

  defp virtual_rows(virtual_texts, line, first_slot, shown_line) do
    virtual_texts
    |> Enum.with_index(first_slot)
    |> Enum.map(fn {%{segments: segments}, slot} ->
      text = Enum.map_join(segments, fn {text, _face} -> text end)

      %Row{
        row_id: Row.stable_decoration_id(:virtual_line, line, slot),
        row_type: :virtual_line,
        buf_line: shown_line,
        visual_index: 0,
        text: text,
        spans: [],
        content_hash: Row.compute_hash(text, [])
      }
    end)
  end

  defp fold_map(folds) do
    Enum.reduce(folds, FoldMap.new(), fn {first, last}, map ->
      FoldMap.fold(map, FoldRange.new!(first, last))
    end)
  end

  defp decorations(specs) do
    Enum.reduce(specs, Decorations.new(), fn {placement, line, text}, decs ->
      {_id, decs} =
        Decorations.add_virtual_text(decs, {line, 0},
          segments: [{text, Face.new()}],
          placement: placement
        )

      decs
    end)
  end

  defp header_text(first, last), do: "line #{first} ··· #{last - first} lines"

  defp source_row(line, text) do
    %Row{
      row_id: Row.stable_id(:normal, line),
      row_type: :normal,
      buf_line: line,
      visual_index: 0,
      text: text,
      spans: [],
      content_hash: Row.compute_hash(text, [])
    }
  end

  defp fold_row(line, text, source_lines) do
    %Row{
      row_id: Row.stable_id(:fold_start, line),
      row_type: :fold_start,
      buf_line: line,
      visual_index: line,
      text: text,
      spans: [],
      source_lines: source_lines,
      content_hash: Row.compute_fold_hash(text, [], source_lines)
    }
  end

  # ── Windows and frames ────────────────────────────────────────────────────

  @spec resident(store(), keyword()) :: RW.t()
  defp resident(%{rows: rows, hidden: hidden, lines: lines}, opts) do
    width = 40
    height = Keyword.get(opts, :content_height, 10)
    gutter = 5

    geometry = %PaneGeometry{
      window_id: 1,
      total_rect: {0, 0, width + gutter, height},
      content_rect: {0, 0, width, height},
      text_rect: {0, gutter, width, height},
      gutter_rect: {0, 0, gutter, height},
      clip_rect: {0, 0, width, height},
      viewport: %Viewport{
        top: Keyword.get(opts, :top, 0),
        left: 0,
        rows: height,
        cols: width,
        total_lines: lines,
        visual_row_offset: Keyword.get(opts, :offset, 0),
        total_visual_rows: length(rows)
      },
      gutter_metrics: %GutterMetrics{line_number_width: 4, sign_col_width: 1},
      hit_regions: []
    }

    %RW{
      window_id: 1,
      content_kind: :buffer,
      rect: {0, 0, width, height},
      rows: rows,
      cursor_row: 0,
      cursor_col: 0,
      cursor_shape: :block,
      content_epoch: 1,
      full_refresh: Keyword.fetch!(opts, :full_refresh),
      row_store_mode: {:resident, length(rows)},
      hidden_ranges: hidden,
      geometry: geometry
    }
  end

  defp encode(%RW{} = win), do: WindowEncoder.encode_window_content(win)

  defp delta(%RW{} = win, %RW{rows: before}) do
    {encoded, _refs?} =
      WindowEncoder.encode_rows_delta(
        win,
        RowDelta.from_snapshots(before, win.rows),
        Map.new(before, &{&1.row_id, &1.content_hash})
      )

    encoded
  end

  # Every frame expects the store it leaves (`win`'s): its rows, its hidden ranges and how many rows show.
  defp frame(opcode, note, payload, %RW{} = win, expect) do
    %{
      "kind" => "frame",
      "opcode" => opcode,
      "note" => note,
      "payload_base64" => Base.encode64(payload),
      "expect" => Map.merge(store_expect(win), expect)
    }
  end

  defp inject_offset(row_offset),
    do: %{
      "kind" => "inject_offset",
      "window_id" => 1,
      "row_offset" => row_offset,
      "col_offset" => 0
    }

  defp wheel(delta), do: %{"kind" => "wheel", "window_id" => 1, "delta" => delta}

  # A pointer `pointer_row` rows below the top of the view, with `local_offset` rows of local scroll.
  defp pointer(%RW{} = win, local_offset, pointer_row) do
    rank = anchor_rank(win) + local_offset + pointer_row
    index = store_index(win.hidden_ranges, rank)

    %{
      "kind" => "pointer",
      "window_id" => 1,
      "pointer_row" => pointer_row,
      "pointer_col" => 3,
      "expect" => %{
        "normalized_buffer_line" => Enum.at(row_lines(win.rows), index),
        "normalized_store_index" => index
      }
    }
  end

  defp transcript(name, category, description, steps) do
    %{
      "name" => name,
      "category" => category,
      "description" => description,
      "frontends" => %{"swift" => true, "go" => true, "go_skip_reason" => nil},
      "steps" => steps
    }
  end

  # ── Expectations ──────────────────────────────────────────────────────────

  @spec store_expect(RW.t()) :: map()
  defp store_expect(%RW{} = win) do
    %{
      "store_present" => true,
      "rows" => rows_expect(win.rows),
      "hidden_ranges" => hidden_expect(win.hidden_ranges),
      "visible_rows" => visible_rows(win)
    }
  end

  defp rows_expect(rows) do
    rows
    |> Enum.zip(row_lines(rows))
    |> Enum.map(fn {%Row{} = row, line} ->
      %{
        "row_id" => Integer.to_string(row.row_id),
        "content_hash" => row.content_hash,
        "buf_line" => line
      }
    end)
  end

  defp hidden_expect(hidden),
    do: Enum.map(hidden, fn {start, count} -> %{"start_row" => start, "row_count" => count} end)

  # For each line, the store index of its group's first row and of the row that carries its count.
  defp line_ranks(%RW{rows: rows}, lines) do
    for line <- lines do
      count_row = count_row(rows, line)

      %{
        "line" => line,
        "group_first_rank" => if(line == 0, do: 0, else: count_row),
        "count_row_rank" => count_row
      }
    end
  end

  defp scroll_bounds(%RW{} = win),
    do: %{"anchor_rank" => anchor_rank(win), "max_top_rank" => max(visible_rows(win) - 1, 0)}

  defp anchor(%RW{} = win) do
    %ScrollPresentation{anchor_top: top, anchor_left: left} = ScrollPresentation.from_window(win)
    %{"top" => top, "left" => left}
  end

  # The frontend keeps its local offset only when the new frame keeps the anchor key and the scroll authority.
  defp discarded?(%RW{} = before, %RW{} = next) do
    prev = ScrollPresentation.from_window(before)
    next = ScrollPresentation.from_window(next)

    next.reset_required or next.scroll_seq > prev.scroll_seq or
      {prev.content_epoch, prev.layout_generation, prev.anchor_top, prev.anchor_left} !=
        {next.content_epoch, next.layout_generation, next.anchor_top, next.anchor_left}
  end

  # The visible rank of the committed anchor's row: its line's group start plus the offset, less the hidden rows.
  defp anchor_rank(%RW{rows: rows, hidden_ranges: hidden, geometry: %{viewport: vp}}) do
    first = if vp.top == 0, do: 0, else: count_row(rows, vp.top)
    visible_rank(hidden, first + vp.visual_row_offset)
  end

  defp visible_rows(%RW{rows: rows, hidden_ranges: hidden}),
    do: length(rows) - Enum.sum_by(hidden, &elem(&1, 1))

  defp visible_rank(hidden, index),
    do: index - Enum.sum_by(hidden, fn {start, count} -> if start < index, do: count, else: 0 end)

  defp store_index(hidden, rank) do
    Enum.reduce(hidden, rank, fn {start, count}, index ->
      if start <= index, do: index + count, else: index
    end)
  end

  # Each row's line: the sum of the counts before the row that starts its group.
  defp row_lines(rows) do
    {lines, _next} =
      Enum.map_reduce(rows, {0, 0}, fn %Row{} = row, {line, next_line} ->
        count = Row.source_lines(row)
        line = if count > 0, do: next_line, else: line
        {line, {line, next_line + count}}
      end)

    lines
  end

  defp count_row(rows, line) do
    rows
    |> Enum.map(&Row.source_lines/1)
    |> Enum.scan(&(&1 + &2))
    |> Enum.find_index(&(&1 > line))
  end
end
