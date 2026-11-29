defmodule Mix.Tasks.Conformance.Gen do
  @shortdoc "Generates the frontend conformance transcript corpus from the real encoder"

  @moduledoc """
  Generates the shared frontend conformance transcript corpus (#2667).

  This task drives the real GUI adapter encoders and render models to produce binary payload sequences plus expected-outcome JSON.
  The Swift (`macos/Tests/MingaTests`) and Go (`go/tui/internal/ui`) test suites execute this corpus so a divergence between frontends fails a build instead of surfacing as a rendering or input bug.
  Native-only transcripts are enumerated with an explicit Go skip reason.

  Window payloads come from `WindowEncoder`, chat payloads from `AgentTranscriptEncoder`, and keyboard ownership from `FocusOwnerEncoder`.
  Window expectations follow the render-model structs and the reconciliation rule in `docs/GUI_PROTOCOL.md`; focus expectations follow the committed owner and native lifecycle contract.
  No wire bytes are hand-typed.

  The ten native-only focus scenarios exercise AppKit lifecycle events. The seven
  shared focus scenarios derive their committed owner from `MingaEditor.FocusOwner`
  and run the same complete frame batches on both frontend consumers.

  ## Usage

      mix conformance.gen

  Writes the corpus under `test/conformance/corpus/`.
  The format is documented in `test/conformance/corpus/README.md`.
  """

  use Mix.Task

  alias Minga.Config.Options
  alias Minga.Frontend.Adapter.GUI, as: AdapterGUI
  alias Minga.Frontend.Adapter.GUI.AgentChatMessageCodec
  alias Minga.Frontend.Adapter.GUI.AgentTranscriptEncoder
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.FocusOwnerEncoder
  alias Minga.Frontend.Adapter.GUI.ThemeEncoder
  alias Minga.Frontend.Adapter.GUI.WindowEncoder
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.AgentChat
  alias Minga.RenderModel.UI.FocusOwner
  alias Minga.RenderModel.UI.Theme
  alias Minga.RenderModel.Window, as: RW
  alias Minga.RenderModel.Window.GutterMetrics
  alias Minga.RenderModel.Window.PaneGeometry
  alias Minga.RenderModel.Window.Row
  alias Minga.RenderModel.Window.RowDelta
  alias Minga.RenderModel.Window.ScrollPresentation
  alias Minga.RenderModel.Window.Viewport

  @corpus_dir "test/conformance/corpus"

  @op_window_content 0x80
  @op_overlay_delta 0xA0
  @op_viewport_delta 0xA1
  @op_rows_delta 0xA2
  @op_gui_agent_transcript Opcodes.gui_agent_transcript()
  @op_gui_focus_owner Opcodes.gui_focus_owner()

  @typep sp :: ScrollPresentation.t()
  @typep transcript :: %{optional(String.t()) => term()}

  @doc "Builds and writes the full conformance corpus."
  @spec run([String.t()]) :: :ok
  def run(args) do
    Mix.Task.run("app.start")
    File.mkdir_p!(Path.join(@corpus_dir, "store"))
    File.mkdir_p!(Path.join(@corpus_dir, "input"))
    File.mkdir_p!(Path.join(@corpus_dir, "chat"))
    File.mkdir_p!(Path.join(@corpus_dir, "focus"))
    File.mkdir_p!(Path.join(@corpus_dir, "recovery"))
    File.mkdir_p!(Path.join(@corpus_dir, "pixels"))

    # The chat family uses the semantic transcript selector. It reads the
    # resident byte-cap option from Config, so start its ETS-backed server for
    # this run and stop it afterward when this task started it.
    started? = ensure_options_server()

    try do
      transcripts = build_all()

      if "--check" in args do
        check_deterministic!(transcripts, build_all())
        Enum.each(transcripts, &check_transcript!/1)
        check_index!(transcripts)
      else
        Enum.each(transcripts, &write_transcript/1)
        write_index(transcripts)
      end

      Mix.shell().info(
        "conformance.gen: wrote #{length(transcripts)} transcripts to #{@corpus_dir}"
      )
    after
      if started?, do: GenServer.stop(Options.default_server())
    end

    :ok
  end

  @spec check_deterministic!([transcript()], [transcript()]) :: :ok
  defp check_deterministic!(first, second) do
    unless length(first) == length(second) do
      Mix.raise(
        "conformance generation is nondeterministic: transcript count #{length(first)} != #{length(second)}"
      )
    end

    Enum.each(Enum.zip(first, second), fn {left, right} ->
      if left != right do
        key = first_difference(left, right, "")

        Mix.raise(
          "conformance generation is nondeterministic: #{left["category"]}/#{left["name"]} at #{key}"
        )
      end
    end)
  end

  @spec first_difference(term(), term(), String.t()) :: String.t() | nil
  defp first_difference(value, value, _path), do: nil

  defp first_difference(left, right, path) when is_map(left) and is_map(right) do
    keys = Enum.sort(Enum.uniq(Map.keys(left) ++ Map.keys(right)))

    Enum.find_value(keys, fn key ->
      next = if path == "", do: to_string(key), else: path <> "." <> to_string(key)

      case {Map.fetch(left, key), Map.fetch(right, key)} do
        {{:ok, left}, {:ok, right}} -> first_difference(left, right, next)
        _missing -> next
      end
    end)
  end

  defp first_difference(left, right, path) when is_list(left) and is_list(right) do
    if length(left) != length(right) do
      path <> ".length"
    else
      left
      |> Enum.zip(right)
      |> Enum.with_index()
      |> Enum.find_value(fn {{left, right}, index} ->
        first_difference(left, right, path <> "[#{index}]")
      end)
    end
  end

  defp first_difference(_left, _right, path), do: path

  # Starts the default Config.Options server if one is not already running.
  # Returns true when this task started it (so the caller stops it).
  @spec ensure_options_server() :: boolean()
  defp ensure_options_server do
    case Options.start_link() do
      {:ok, _pid} -> true
      {:error, {:already_started, _pid}} -> false
    end
  end

  @spec build_all() :: [transcript()]
  defp build_all do
    [
      keyframe_decode(),
      rows_delta_ref_resolution(),
      structural_insert_preserves_identity(),
      resident_fold_source_lines(),
      resident_leading_virtual_rows(),
      resident_virtual_rows_after_fold(),
      wrapped_resident_fold_source_lines(),
      ref_miss_full_recovery(),
      cursor_only_overlay_delta(),
      layout_generation_full_replace(),
      reset_required_discard(),
      accessibility_mapping(),
      production_render_boundaries(),
      drag_selection_active_offset(),
      folded_resident_pointer_and_scroll_bounds(),
      hml_after_scroll_report(),
      scroll_seq_strictly_newer_discard(),
      same_top_jump_discards(),
      wheel_momentum_during_ctrl_d(),
      append_while_scrolled_up(),
      pin_to_bottom_resume(),
      session_switch_full_replace(),
      trim_front_eviction_midstream(),
      epoch_flip_midstream(),
      streaming_tail_patch(),
      picker_focus_survives_window_becoming_key(),
      prompt_returns_to_editor_after_native_modal(),
      inline_edit_survives_swiftui_rebuild(),
      file_drop_returns_to_named_owner(),
      pointer_return_respects_named_owner(),
      agent_overlay_toggle_keeps_owner(),
      owner_change_deferred_during_local_text_editing(),
      owner_applied_when_responder_registers_late(),
      keyframe_reasserts_owner(),
      native_text_editing_returns_to_latest_owner()
    ] ++
      Mix.Tasks.Conformance.FocusScenarios.build_all() ++
      Mix.Tasks.Conformance.RecoveryScenarios.build_all() ++
      Mix.Tasks.Conformance.PixelScenarios.build_all()
  end

  # ── Store lifecycle transcripts (AC1) ─────────────────────────────────────

  @spec keyframe_decode() :: transcript()
  defp keyframe_decode do
    rows = rows_for(0, 5)
    win = window(window_id: 1, rows: rows, top: 0, epoch: 1, full_refresh: true, scroll_seq: 0)

    transcript(
      "keyframe_decode",
      "store",
      %{swift: true, go: true},
      "First 0x80 keyframe decodes to a resident row set keyed by row_id + content_hash, with the committed anchor and a reset_required discard (full_refresh).",
      [
        frame(@op_window_content, "keyframe", WindowEncoder.encode_window_content(win), %{
          "store_present" => true,
          "rows" => rows_expect(rows),
          "anchor" => anchor(win),
          "cursor_row" => 0
        })
      ]
    )
  end

  @spec rows_delta_ref_resolution() :: transcript()
  defp rows_delta_ref_resolution do
    rows1 = rows_for(0, 5)
    win1 = window(window_id: 1, rows: rows1, top: 0, epoch: 1, full_refresh: true)

    # Row 2 gets new content; the other four stay retained and encode as refs.
    changed = row(2, "changed line 2")
    rows2 = List.replace_at(rows1, 2, changed)
    retained = rows1 |> List.delete_at(2) |> hashes()
    win2 = window(window_id: 1, rows: rows2, top: 0, epoch: 1, full_refresh: false)

    {rows_delta, false} =
      WindowEncoder.encode_rows_delta(win2, RowDelta.from_snapshots(rows1, rows2), retained)

    transcript(
      "rows_delta_ref_resolution",
      "store",
      %{swift: true, go: true},
      "A v11 0xA2 row splice carries only the changed full row while retaining the immutable prefix and suffix in place.",
      [
        frame(@op_window_content, "keyframe", WindowEncoder.encode_window_content(win1), %{
          "store_present" => true,
          "rows" => rows_expect(rows1)
        }),
        # Inject a live offset first so offset_discarded => false is a real
        # assertion that the row-delta PRESERVED the offset, not a trivial pass on
        # a window that never had one (#2667 coverage note).
        inject_offset(1, 2, 0),
        frame(@op_rows_delta, "row splice (1 full insert)", rows_delta, %{
          "store_present" => true,
          "rows" => rows_expect(rows2),
          "anchor" => anchor(win2),
          "offset_discarded" => discarded?(scroll(win1), scroll(win2))
        })
      ]
    )
  end

  @spec structural_insert_preserves_identity() :: transcript()
  defp structural_insert_preserves_identity do
    rows1 = [
      source_row(0, 0, "duplicate"),
      source_row(1, 1, "duplicate"),
      source_row(2, 2, "tail")
    ]

    win1 = window(window_id: 1, rows: rows1, top: 0, epoch: 1, full_refresh: true)

    rows2 = [
      source_row(3, 0, "inserted"),
      source_row(0, 1, "duplicate"),
      source_row(1, 2, "duplicate"),
      source_row(2, 3, "tail")
    ]

    win2 = window(window_id: 1, rows: rows2, top: 0, epoch: 1, full_refresh: false)

    {rows_delta, false} =
      WindowEncoder.encode_rows_delta(win2, RowDelta.from_snapshots(rows1, rows2), %{})

    transcript(
      "structural_insert_preserves_identity",
      "store",
      %{swift: true, go: true},
      "Inserting a logical line at the top keeps duplicate surviving row IDs while updating their positional buf_line metadata in one transactional A2 snapshot.",
      [
        frame(
          @op_window_content,
          "duplicate-line keyframe",
          WindowEncoder.encode_window_content(win1),
          %{
            "store_present" => true,
            "rows" => rows_expect(rows1)
          }
        ),
        frame(@op_rows_delta, "top insert (durable IDs, updated positions)", rows_delta, %{
          "store_present" => true,
          "rows" => rows_expect(rows2)
        })
      ]
    )
  end

  # ── Resident source-line counts (#4388, protocol version 64) ─────────────
  #
  # A resident row's source line is the sum of the counts before it. These transcripts give every row its
  # current line (`rows`) and, for chosen lines, the first rank of the line's group and the rank of the row that
  # carries the group's count (`line_ranks`). Retained rows keep the `buf_line` they were first sent with, so a
  # frontend that reads the embedded position instead of summing counts fails them.

  @spec resident_fold_source_lines() :: transcript()
  defp resident_fold_source_lines do
    header = "def run do ··· folded"

    closed = [
      source_row(0, 0, "alpha"),
      fold_row(1, header, 4),
      source_row(5, 5, "omega"),
      source_row(6, 6, "tail")
    ]

    # The fold now also hides line 5. Its header text and spans are unchanged; only its count differs.
    grown = [source_row(0, 0, "alpha"), fold_row(1, header, 5), source_row(6, 6, "tail")]

    opened =
      for line <- 0..6 do
        source_row(line, line, Enum.at(~w(alpha run one two three omega tail), line))
      end

    win1 = resident_window(closed, 7, full_refresh: true)
    win2 = resident_window(grown, 7, full_refresh: false)
    win3 = resident_window(opened, 7, full_refresh: false)

    {grow_delta, _refs?} =
      WindowEncoder.encode_rows_delta(
        win2,
        RowDelta.from_snapshots(closed, grown),
        hashes(closed)
      )

    {open_delta, _refs?} =
      WindowEncoder.encode_rows_delta(win3, RowDelta.from_snapshots(grown, opened), hashes(grown))

    transcript(
      "resident_fold_source_lines",
      "store",
      %{swift: true, go: true},
      "A resident store with a closed fold: the fold header stands for four lines, so the rows after it take their lines from the counts before them and a hidden line resolves to the header. The fold then hides one more line while its text and spans stay the same, which must arrive as a whole row with a new content hash, and then opens as an ordinary splice.",
      [
        frame(
          @op_window_content,
          "resident keyframe with a closed fold over lines 1 to 4",
          WindowEncoder.encode_window_content(win1),
          %{
            "store_present" => true,
            "rows" => rows_expect(closed),
            "line_ranks" => [
              line_rank(0, 0, 0),
              line_rank(1, 1, 1),
              line_rank(3, 1, 1),
              line_rank(4, 1, 1),
              line_rank(5, 2, 2),
              line_rank(6, 3, 3)
            ]
          }
        ),
        frame(@op_rows_delta, "the fold hides line 5 too; header text unchanged", grow_delta, %{
          "store_present" => true,
          "rows" => rows_expect(grown),
          "line_ranks" => [line_rank(5, 1, 1), line_rank(6, 2, 2)]
        }),
        frame(@op_rows_delta, "the fold opens", open_delta, %{
          "store_present" => true,
          "rows" => rows_expect(opened),
          "line_ranks" => [line_rank(1, 1, 1), line_rank(5, 5, 5), line_rank(6, 6, 6)]
        })
      ]
    )
  end

  @spec resident_leading_virtual_rows() :: transcript()
  defp resident_leading_virtual_rows do
    rows = [
      virtual_row(0, 0, "lens above the first line"),
      virtual_row(0, 1, "second lens"),
      source_row(0, 0, "first"),
      source_row(1, 1, "second"),
      virtual_row(1, 0, "note under the second line"),
      source_row(2, 2, "third")
    ]

    win = resident_window(rows, 3, full_refresh: true)

    # Anchored on the second virtual row above line 0: line 0's group starts at rank 0, so the offset is 1.
    inside_run = resident_window(rows, 3, full_refresh: true, offset: 1)

    transcript(
      "resident_leading_virtual_rows",
      "store",
      %{swift: true, go: true},
      "A resident store that begins with two virtual rows. They belong to line 0's group, so that group starts at rank 0 while the row that carries its count, and its gutter entry, is at rank 2. A virtual row after a line belongs to that line. An anchor inside the leading run counts from rank 0.",
      [
        frame(
          @op_window_content,
          "resident keyframe with virtual rows above line 0",
          WindowEncoder.encode_window_content(win),
          %{
            "store_present" => true,
            "rows" => rows_expect(rows),
            "anchor" => anchor(win),
            "line_ranks" => [line_rank(0, 0, 2), line_rank(1, 3, 3), line_rank(2, 5, 5)],
            "scroll_bounds" => %{"anchor_rank" => 0, "max_top_rank" => length(rows) - 1}
          }
        ),
        frame(
          @op_window_content,
          "the same store anchored on the second virtual row above line 0",
          WindowEncoder.encode_window_content(inside_run),
          %{
            "store_present" => true,
            "rows" => rows_expect(rows),
            "anchor" => anchor(inside_run),
            "scroll_bounds" => %{"anchor_rank" => 1, "max_top_rank" => length(rows) - 1}
          }
        )
      ]
    )
  end

  # A store a resident window with code lenses and a closed fold holds (#4388): lines 0 to 9, a fold over lines 10 to
  # 20, a virtual row above line 21, lines 21 to 25, two virtual rows below line 25, then lines 26 to 39. The row
  # above line 21 is known by line 21 but sits in the fold header's group, the row before it, so its line is 10.
  @spec virtual_rows_after_fold(String.t()) :: [Row.t()]
  defp virtual_rows_after_fold(lens) do
    Enum.map(0..9, &source_row(&1, &1, "line #{&1}")) ++
      [fold_row(10, "def run do ··· folded", 11), Row.reposition(virtual_row(21, 0, lens), 10)] ++
      Enum.map(21..25, &source_row(&1, &1, "line #{&1}")) ++
      [virtual_row(25, 0x0800_0000, "note one"), virtual_row(25, 0x0800_0001, "note two")] ++
      Enum.map(26..39, &source_row(&1, &1, "line #{&1}"))
  end

  @spec resident_virtual_rows_after_fold() :: transcript()
  defp resident_virtual_rows_after_fold do
    rows = virtual_rows_after_fold("run test")
    # Anchored on line 25, two rows into its group: the second note below it, at rank 16 + 2.
    win = resident_window(rows, 40, full_refresh: true, top: 25, offset: 2, content_height: 10)

    changed = virtual_rows_after_fold("debug test")
    changed_win = resident_window(changed, 40, full_refresh: false, top: 25, offset: 2)

    {lens_delta, _refs?} =
      WindowEncoder.encode_rows_delta(
        changed_win,
        RowDelta.from_snapshots(rows, changed),
        hashes(rows)
      )

    transcript(
      "resident_virtual_rows_after_fold",
      "input",
      %{swift: true, go: true},
      "A resident store with a closed fold and virtual rows, as a window with code lenses holds it. The virtual row above the first line after the fold belongs to the fold header's group, so that line's group starts at its own row. The committed anchor is line 25 and the second row of its group, a virtual row below it: the top rank is the rank of line 25's row plus two, and a pointer on that row reports line 25. A new text for the row above the line after the fold replaces the fold header's group and keeps every rank.",
      [
        frame(
          @op_window_content,
          "resident keyframe anchored two rows into line 25's group",
          WindowEncoder.encode_window_content(win),
          %{
            "store_present" => true,
            "rows" => rows_expect(rows),
            "anchor" => anchor(win),
            "line_ranks" => [
              line_rank(10, 10, 10),
              line_rank(20, 10, 10),
              line_rank(21, 12, 12),
              line_rank(25, 16, 16),
              line_rank(26, 19, 19)
            ],
            "scroll_bounds" => %{"anchor_rank" => 18, "max_top_rank" => length(rows) - 1}
          }
        ),
        %{
          "kind" => "pointer",
          "window_id" => 1,
          "pointer_row" => 0,
          "pointer_col" => 3,
          "expect" => %{
            # Rank 18 is the second virtual row below line 25, which reports the line of its group.
            "normalized_buffer_line" => 25
          }
        },
        %{
          "kind" => "pointer",
          "window_id" => 1,
          "pointer_row" => 1,
          "pointer_col" => 3,
          "expect" => %{"normalized_buffer_line" => 26}
        },
        frame(
          @op_rows_delta,
          "the virtual row above the line after the fold gets new text",
          lens_delta,
          %{
            "store_present" => true,
            "rows" => rows_expect(changed),
            "line_ranks" => [line_rank(20, 10, 10), line_rank(21, 12, 12)],
            "scroll_bounds" => %{"anchor_rank" => 18, "max_top_rank" => length(changed) - 1}
          }
        )
      ]
    )
  end

  @spec wrapped_resident_fold_source_lines() :: transcript()
  defp wrapped_resident_fold_source_lines do
    rows = [
      source_row(0, 0, "a long first line that"),
      continuation_row(0, 1, "wraps once"),
      fold_row(1, "def run do ··· folded", 3),
      continuation_row(1, 1, "and its header wraps"),
      source_row(4, 4, "tail")
    ]

    win = resident_window(rows, 5, full_refresh: true, wrapped: true)

    transcript(
      "wrapped_resident_fold_source_lines",
      "store",
      %{swift: true, go: true},
      "The wrapped resident mode uses the same source-line rule as the unwrapped one: a fold header counts for the lines it stands for, and a wrap continuation belongs to the row before it.",
      [
        frame(
          @op_window_content,
          "wrapped resident keyframe with a closed fold over lines 1 to 3",
          WindowEncoder.encode_window_content(win),
          %{
            "store_present" => true,
            "rows" => rows_expect(rows),
            "line_ranks" => [
              line_rank(0, 0, 0),
              line_rank(1, 2, 2),
              line_rank(3, 2, 2),
              line_rank(4, 4, 4)
            ]
          }
        )
      ]
    )
  end

  @spec ref_miss_full_recovery() :: transcript()
  defp ref_miss_full_recovery do
    rows1 = rows_for(0, 5)
    win1 = window(window_id: 1, rows: rows1, top: 0, epoch: 1, full_refresh: true)

    # The delta references a row (buf_line 99) the frontend never stored, so the
    # ref cannot resolve and the retained window must be dropped.
    absent = row(99, "phantom line 99")
    rows2 = [Enum.at(rows1, 0), absent]
    retained = hashes([Enum.at(rows1, 0), absent])
    win2 = window(window_id: 1, rows: rows2, top: 0, epoch: 1, full_refresh: false)

    {rows_delta, true} =
      WindowEncoder.encode_rows_delta(win2, RowDelta.from_snapshots(rows1, rows2), retained)

    rows3 = rows_for(0, 5)
    win3 = window(window_id: 1, rows: rows3, top: 0, epoch: 2, full_refresh: true)

    transcript(
      "ref_miss_full_recovery",
      "store",
      %{swift: true, go: true},
      "A 0xA2 ref to an unretained row_id drops the resident window; the following 0x80 recovery frame (new epoch) rebuilds it.",
      [
        frame(@op_window_content, "keyframe", WindowEncoder.encode_window_content(win1), %{
          "store_present" => true,
          "rows" => rows_expect(rows1)
        }),
        frame(@op_rows_delta, "rows-delta with unresolvable ref", rows_delta, %{
          "store_present" => false
        }),
        frame(
          @op_window_content,
          "recovery keyframe",
          WindowEncoder.encode_window_content(win3),
          %{
            "store_present" => true,
            "rows" => rows_expect(rows3),
            "anchor" => anchor(win3)
          }
        )
      ]
    )
  end

  @spec cursor_only_overlay_delta() :: transcript()
  defp cursor_only_overlay_delta do
    rows = rows_for(0, 5)
    # Non-reset keyframe: a local offset only ever exists on a committed
    # non-reset frame, so the injected-offset coverage of offset_discarded => false
    # (a cursor-only 0xA0 preserving the offset) must ride a reset_required = false
    # frame, not a full_refresh keyframe (#2667 coverage note).
    win1 = window(window_id: 1, rows: rows, top: 0, epoch: 1, full_refresh: false, cursor_row: 0)
    win2 = window(window_id: 1, rows: rows, top: 0, epoch: 1, full_refresh: false, cursor_row: 3)

    transcript(
      "cursor_only_overlay_delta",
      "store",
      %{swift: true, go: true},
      "A 0xA0 overlay delta moves the cursor without touching the retained row set or the committed anchor.",
      [
        frame(@op_window_content, "keyframe", WindowEncoder.encode_window_content(win1), %{
          "store_present" => true,
          "rows" => rows_expect(rows),
          "cursor_row" => 0
        }),
        # Inject a live offset first so offset_discarded => false is a real
        # assertion that a cursor-only 0xA0 delta PRESERVED the offset, not a
        # trivial pass on a window that never had one (#2667 coverage note).
        inject_offset(1, 2, 0),
        frame(
          @op_overlay_delta,
          "cursor-only overlay delta",
          WindowEncoder.encode_overlay_delta(win2),
          %{
            "store_present" => true,
            "rows" => rows_expect(rows),
            "anchor" => anchor(win1),
            "cursor_row" => 3,
            "offset_discarded" => discarded?(scroll(win1), scroll(win2))
          }
        )
      ]
    )
  end

  @spec layout_generation_full_replace() :: transcript()
  defp layout_generation_full_replace do
    rows1 = rows_for(0, 5)

    win1 =
      window(window_id: 1, rows: rows1, top: 0, epoch: 1, full_refresh: true, content_width: 40)

    # A width change alters layout_generation, so the anchor key mismatches and the
    # frontend must replace content and discard any local offset.
    rows2 = for i <- 0..4, do: row(i, "rewrapped #{i}")

    win2 =
      window(window_id: 1, rows: rows2, top: 0, epoch: 1, full_refresh: false, content_width: 64)

    transcript(
      "layout_generation_full_replace",
      "store",
      %{swift: true, go: true},
      "A layout_generation change (width/wrap) mismatches the offset-transform anchor key, so the frontend discards its local offset and fully replaces the resident rows.",
      [
        frame(
          @op_window_content,
          "keyframe (width 40)",
          WindowEncoder.encode_window_content(win1),
          %{
            "store_present" => true,
            "rows" => rows_expect(rows1)
          }
        ),
        inject_offset(1, 4, 0),
        frame(
          @op_window_content,
          "keyframe (width 64, new layout_generation)",
          WindowEncoder.encode_window_content(win2),
          %{
            "store_present" => true,
            "rows" => rows_expect(rows2),
            "anchor" => anchor(win2),
            "offset_discarded" => discarded?(scroll(win1), scroll(win2))
          }
        )
      ]
    )
  end

  @spec reset_required_discard() :: transcript()
  defp reset_required_discard do
    rows1 = rows_for(0, 5)
    win1 = window(window_id: 1, rows: rows1, top: 0, epoch: 1, full_refresh: false, scroll_seq: 2)

    win2 =
      window(
        window_id: 1,
        rows: rows_for(0, 5),
        top: 0,
        epoch: 1,
        full_refresh: true,
        scroll_seq: 2
      )

    transcript(
      "reset_required_discard",
      "store",
      %{swift: true, go: true},
      "A frame with reset_required (full_refresh) forces the frontend to discard any local offset before adopting the new anchor.",
      [
        frame(
          @op_window_content,
          "non-reset keyframe",
          WindowEncoder.encode_window_content(win1),
          %{
            "store_present" => true
          }
        ),
        inject_offset(1, 3, 0),
        frame(
          @op_window_content,
          "reset_required keyframe",
          WindowEncoder.encode_window_content(win2),
          %{
            "store_present" => true,
            "offset_discarded" => true
          }
        )
      ]
    )
  end

  @spec accessibility_mapping() :: transcript()
  defp accessibility_mapping do
    tab_window =
      window(
        window_id: 7,
        rows: [accessibility_row(0, :normal, "\t\ta🙂b")],
        content_width: 1,
        content_height: 1,
        viewport_left: 0,
        full_refresh: false,
        accessibility_generation: 90,
        accessibility_cursor: {0, 0},
        accessibility_selection_ranges: [{0, 0, 1}],
        selection: %Minga.RenderModel.Window.Selection{
          type: :char,
          start_row: 0,
          start_col: 0,
          end_row: 0,
          end_col: 0
        }
      )

    second_tab_window = %{tab_window | accessibility_selection_ranges: [{0, 1, 2}]}

    {tab_commands, caches} = AdapterGUI.encode_windows([tab_window], Caches.new())
    {second_tab_commands, caches} = AdapterGUI.encode_windows([second_tab_window], caches)

    rows = [
      accessibility_row(0, :normal, "a\tb"),
      accessibility_row(1, :wrap_continuation, "wrapped 🙂"),
      fold_row(2, "folded ··· 3 lines", 4),
      accessibility_row(3, :virtual_line, "virtual note")
    ]

    win =
      window(
        window_id: 7,
        rows: rows,
        content_width: 8,
        content_height: 4,
        viewport_left: 1,
        full_refresh: false,
        accessibility_generation: 91,
        accessibility_cursor: {0, 2},
        accessibility_selection_ranges: [{0, 1, 2}, {1, 0, 7}, {2, 0, 6}, {3, 0, 7}],
        selection: %Minga.RenderModel.Window.Selection{
          type: :block,
          start_row: 0,
          start_col: 1,
          end_row: 3,
          end_col: 7
        }
      )

    {mapping_commands, _caches} = AdapterGUI.encode_windows([win], caches)

    tab_payload = window_frame_payload!(tab_commands, @op_window_content)
    second_tab_payload = window_frame_payload!(second_tab_commands, @op_viewport_delta)
    mapping_payload = window_frame_payload!(mapping_commands, @op_window_content)

    transcript(
      "accessibility_mapping",
      "store",
      %{swift: true, go: false, go_skip_reason: "macOS accessibility projection contract"},
      "Real adapter frames carry pane lifetime, exact UTF-16 cursor and block ranges, tab text, wrap/fold/virtual row kinds, and horizontal viewport clipping metadata into the Swift decoder. A selection move between consecutive zero-width tabs must emit and apply a content delta even when display-column selection is unchanged.",
      [
        frame(
          @op_window_content,
          "BEAM-authored first zero-width tab boundary",
          tab_payload,
          %{
            "store_present" => true,
            "accessibility_generation" => 90,
            "accessibility_cursor" => [0, 0],
            "accessibility_ranges" => [[0, 0, 1]],
            "accessibility_selected_text" => "\t",
            "viewport_left" => 0,
            "row_types" => [0],
            "row_text" => ["\t\ta🙂b"]
          }
        ),
        frame(
          @op_viewport_delta,
          "same display-column selection moves to the second zero-width tab",
          second_tab_payload,
          %{
            "store_present" => true,
            "accessibility_generation" => 90,
            "accessibility_cursor" => [0, 0],
            "accessibility_ranges" => [[0, 1, 2]],
            "accessibility_selected_text" => "\t",
            "viewport_left" => 0,
            "row_types" => [0],
            "row_text" => ["\t\ta🙂b"]
          }
        ),
        frame(
          @op_window_content,
          "BEAM-authored accessibility mapping",
          mapping_payload,
          %{
            "store_present" => true,
            "accessibility_generation" => 91,
            "accessibility_cursor" => [0, 2],
            "accessibility_ranges" => [[0, 1, 2], [1, 0, 7], [2, 0, 6], [3, 0, 7]],
            "viewport_left" => 1,
            "row_types" => [0, 4, 1, 2],
            "row_text" => ["a\tb", "wrapped 🙂", "folded ··· 3 lines", "virtual note"]
          }
        )
      ]
    )
  end

  @spec production_render_boundaries() :: transcript()
  defp production_render_boundaries do
    transcript(
      "production_render_boundaries",
      "store",
      %{swift: true, go: true},
      "Compact production fixture expanded deterministically by every client: a >65,535-byte row carrier, exactly 65,536 resident rows, a near-start structural edit, retained refs and ref miss, stale content epoch and recovery generation, then reset/full recovery.",
      [
        %{
          "kind" => "production_fixture",
          "fixture" => %{
            "row_count" => 65_536,
            "comparison_row_count" => 5_000,
            "wide_text_bytes" => 65_536,
            "visible_rows" => 24,
            "overscan_rows" => 2,
            "ordinary_edit_index" => 32_768,
            "structural_edit_index" => 1,
            "content_epoch" => 7,
            "stale_content_epoch" => 6,
            "recovery_generation" => 11,
            "stale_recovery_generation" => 10,
            "row_text_prefix" => "production-row-"
          },
          "operations" => [
            %{"name" => "keyframe", "expect_status" => "accepted", "full_resets" => 1},
            %{
              "name" => "ordinary_edit",
              "expect_status" => "accepted",
              "full_resets" => 0,
              "splices" => 1,
              "changed_rows" => 1
            },
            %{
              "name" => "structural_edit_near_start",
              "expect_status" => "accepted",
              "full_resets" => 0,
              "splices" => 1,
              "changed_rows" => 1
            },
            %{"name" => "retained_reference", "expect_status" => "accepted", "ids_resolved" => 1},
            %{"name" => "reference_miss", "expect_status" => "recovery_required"},
            %{"name" => "stale_content_epoch", "expect_status" => "stale_discarded"},
            %{"name" => "stale_recovery_generation", "expect_status" => "stale_discarded"},
            %{
              "name" => "reset_full_recovery",
              "expect_status" => "accepted",
              "full_resets" => 1
            }
          ]
        }
      ]
    )
  end

  # ── Input-resolution transcripts (AC2) ────────────────────────────────────

  @spec drag_selection_active_offset() :: transcript()
  defp drag_selection_active_offset do
    rows = rows_for(40, 10)

    win =
      window(window_id: 1, rows: rows, top: 40, epoch: 1, full_refresh: true, content_height: 10)

    row_offset = 3
    pointer_row = 2

    transcript(
      "drag_selection_active_offset",
      "input",
      %{swift: true, go: true},
      "With a nonzero local scroll offset active, a drag pointer at a content-relative row is normalized through the presentation offset transform before it is sent to the BEAM, so it maps to the visually-correct buffer line.",
      [
        frame(
          @op_window_content,
          "keyframe anchored at line 40",
          WindowEncoder.encode_window_content(win),
          %{
            "store_present" => true,
            "anchor" => anchor(win)
          }
        ),
        inject_offset(1, row_offset, 0),
        %{
          "kind" => "pointer",
          "window_id" => 1,
          "pointer_row" => pointer_row,
          "pointer_col" => 3,
          "expect" => %{
            # anchor_top + clamp(pointer_row + row_offset, 0, height-1)
            "normalized_buffer_line" => 40 + pointer_row + row_offset
          }
        }
      ]
    )
  end

  @spec folded_resident_pointer_and_scroll_bounds() :: transcript()
  defp folded_resident_pointer_and_scroll_bounds do
    # Lines 0 to 9, a closed fold over lines 10 to 30, then lines 31 to 49: 50 lines in 30 rows.
    rows =
      Enum.map(0..9, &source_row(&1, &1, "line #{&1}")) ++
        [fold_row(10, "def run do ··· folded", 21)] ++
        Enum.map(31..49, &source_row(&1, &1, "line #{&1}"))

    win = resident_window(rows, 50, full_refresh: true, top: 5, content_height: 10)

    # The same store anchored below the fold, where a row's rank and its line differ: line 35 is rank 15.
    below = resident_window(rows, 50, full_refresh: true, top: 35, content_height: 10)

    row_offset = 4

    transcript(
      "folded_resident_pointer_and_scroll_bounds",
      "input",
      %{swift: true, go: true},
      "An unwrapped resident store with a closed fold has fewer rows than lines, so local scrolling works in rows: the committed anchor line 5 is rank 5, the last top a local scroll may reach is the last row, and a pointer row is resolved through the local offset to a rank and then to that row's source line.",
      [
        frame(
          @op_window_content,
          "resident keyframe anchored at line 5, with lines 10 to 30 folded",
          WindowEncoder.encode_window_content(win),
          %{
            "store_present" => true,
            "anchor" => anchor(win),
            # A local scroll in a resident store may bring the last row to the top, as it does in a plain file.
            "scroll_bounds" => %{"anchor_rank" => 5, "max_top_rank" => length(rows) - 1}
          }
        ),
        inject_offset(1, row_offset, 0),
        %{
          "kind" => "pointer",
          "window_id" => 1,
          "pointer_row" => 1,
          "pointer_col" => 3,
          "expect" => %{
            # Rank 5 + 4 + 1 = 10, the fold header, which reports the fold's first line.
            "normalized_buffer_line" => 10
          }
        },
        %{
          "kind" => "pointer",
          "window_id" => 1,
          "pointer_row" => 3,
          "pointer_col" => 3,
          "expect" => %{
            # Rank 12 is the second row after the fold: line 32, not line 12.
            "normalized_buffer_line" => 32
          }
        },
        frame(
          @op_window_content,
          "the same store anchored at line 35, below the fold",
          WindowEncoder.encode_window_content(below),
          %{
            "store_present" => true,
            "anchor" => anchor(below),
            "scroll_bounds" => %{"anchor_rank" => 15, "max_top_rank" => length(rows) - 1}
          }
        ),
        %{
          "kind" => "pointer",
          "window_id" => 1,
          "pointer_row" => 2,
          "pointer_col" => 3,
          "expect" => %{
            # No local offset: rank 15 + 2 = 17, which is line 37.
            "normalized_buffer_line" => 37
          }
        }
      ]
    )
  end

  @spec hml_after_scroll_report() :: transcript()
  defp hml_after_scroll_report do
    rows = rows_for(10, 10)

    win1 =
      window(
        window_id: 1,
        rows: rows,
        top: 10,
        epoch: 1,
        full_refresh: true,
        scroll_seq: 3,
        cursor_row: 0
      )

    # After a free-scroll report, the BEAM commits the same top it was told (an
    # echo: scroll_seq does NOT advance) and resolves H/M/L against that reported
    # top, moving only the cursor. The frontend must keep its local offset (no
    # re-anchor storm) because the committed top equals the reported top.
    win2 =
      window(
        window_id: 1,
        rows: rows,
        top: 10,
        epoch: 1,
        full_refresh: false,
        scroll_seq: 3,
        cursor_row: 5
      )

    {viewport_delta, true} = WindowEncoder.encode_viewport_delta(win2, hashes(rows))

    transcript(
      "hml_after_scroll_report",
      "input",
      %{swift: true, go: true},
      "An H/M/L command that resolves against a just-reported scroll top commits an echo frame (same anchor, same scroll_seq) that moves only the cursor; the frontend keeps its local offset instead of re-anchoring every wheel/trackpad frame.",
      [
        frame(
          @op_window_content,
          "keyframe anchored at line 10",
          WindowEncoder.encode_window_content(win1),
          %{
            "store_present" => true,
            "cursor_row" => 0
          }
        ),
        inject_offset(1, 2, 0),
        frame(@op_viewport_delta, "H/M/L echo commit (cursor to row 5)", viewport_delta, %{
          "store_present" => true,
          "anchor" => anchor(win2),
          "cursor_row" => 5,
          "offset_discarded" => discarded?(scroll(win1), scroll(win2))
        })
      ]
    )
  end

  @spec scroll_seq_strictly_newer_discard() :: transcript()
  defp scroll_seq_strictly_newer_discard do
    rows = rows_for(0, 10)
    win1 = window(window_id: 1, rows: rows, top: 0, epoch: 1, full_refresh: true, scroll_seq: 5)

    # Identical anchor key (same epoch/layout/top/left) but a strictly newer
    # scroll_seq: a BEAM-initiated jump raced a local scroll and coincidentally
    # landed on the same top. Only the sequence increase disambiguates it.
    win2 = window(window_id: 1, rows: rows, top: 0, epoch: 1, full_refresh: false, scroll_seq: 6)
    {viewport_delta, true} = WindowEncoder.encode_viewport_delta(win2, hashes(rows))

    transcript(
      "scroll_seq_strictly_newer_discard",
      "input",
      %{swift: true, go: true},
      "A strictly-newer scroll_seq with an identical anchor key forces a local-offset discard, disambiguating a BEAM jump that landed on the same top from a routine echo.",
      [
        frame(
          @op_window_content,
          "keyframe (scroll_seq 5)",
          WindowEncoder.encode_window_content(win1),
          %{
            "store_present" => true
          }
        ),
        inject_offset(1, 3, 0),
        frame(@op_viewport_delta, "same anchor, scroll_seq 6", viewport_delta, %{
          "store_present" => true,
          "anchor" => anchor(win2),
          "offset_discarded" => discarded?(scroll(win1), scroll(win2))
        })
      ]
    )
  end

  @spec same_top_jump_discards() :: transcript()
  defp same_top_jump_discards do
    rows = rows_for(0, 10)
    win1 = window(window_id: 1, rows: rows, top: 0, epoch: 1, full_refresh: true, scroll_seq: 5)

    # A jump that lands on exactly the previous/echoed top. The settle-time top
    # comparison cannot see it, but the authoritative-scroll marker set by the jump
    # command bumps scroll_seq anyway (#2652), so the frame carries scroll_seq 6 and
    # the frontend discards its local offset. The anchor key is byte-identical to
    # win1's; only the sequence increase disambiguates the jump from an echo.
    win2 = window(window_id: 1, rows: rows, top: 0, epoch: 1, full_refresh: false, scroll_seq: 6)
    {viewport_delta, true} = WindowEncoder.encode_viewport_delta(win2, hashes(rows))

    transcript(
      "same_top_jump_discards",
      "input",
      %{swift: true, go: true},
      "An authoritative viewport jump (zz already centered, a search hit already on screen) lands on exactly the previous top. The explicit authoritative-scroll marker bumps scroll_seq even with an unchanged anchor, so the frontend discards its local offset (#2652).",
      [
        frame(
          @op_window_content,
          "keyframe (scroll_seq 5)",
          WindowEncoder.encode_window_content(win1),
          %{
            "store_present" => true
          }
        ),
        inject_offset(1, 3, 0),
        frame(
          @op_viewport_delta,
          "same anchor, scroll_seq 6 (authoritative marker bump)",
          viewport_delta,
          %{
            "store_present" => true,
            "anchor" => anchor(win2),
            "offset_discarded" => discarded?(scroll(win1), scroll(win2))
          }
        )
      ]
    )
  end

  @spec wheel_momentum_during_ctrl_d() :: transcript()
  defp wheel_momentum_during_ctrl_d do
    rows = rows_for(8, 10)
    win1 = window(window_id: 1, rows: rows, top: 8, epoch: 1, full_refresh: true, scroll_seq: 5)

    # Momentum keeps feeding wheel deltas (inject a growing offset) while ctrl-d's
    # authoritative anchor lands. In the residence config the committed top equals
    # the reported top, so only the scroll_seq bump forces the discard. Two rounds
    # model momentum still firing AFTER the first authoritative anchor.
    win2 = window(window_id: 1, rows: rows, top: 8, epoch: 1, full_refresh: false, scroll_seq: 6)
    {delta1, true} = WindowEncoder.encode_viewport_delta(win2, hashes(rows))
    win3 = window(window_id: 1, rows: rows, top: 8, epoch: 1, full_refresh: false, scroll_seq: 7)
    {delta2, true} = WindowEncoder.encode_viewport_delta(win3, hashes(rows))

    transcript(
      "wheel_momentum_during_ctrl_d",
      "input",
      %{swift: true, go: true},
      "Wheel momentum keeps feeding local-offset updates while ctrl-d's authoritative anchor lands on the same top; each authoritative commit bumps scroll_seq, which must discard the leftover momentum offset even though momentum is still active.",
      [
        frame(
          @op_window_content,
          "keyframe (scroll_seq 5)",
          WindowEncoder.encode_window_content(win1),
          %{
            "store_present" => true
          }
        ),
        inject_offset(1, 6, 0),
        frame(@op_viewport_delta, "first ctrl-d authoritative anchor (scroll_seq 6)", delta1, %{
          "store_present" => true,
          "offset_discarded" => discarded?(scroll(win1), scroll(win2))
        }),
        inject_offset(1, 2, 0),
        frame(
          @op_viewport_delta,
          "momentum continues; second authoritative anchor (scroll_seq 7)",
          delta2,
          %{
            "store_present" => true,
            "offset_discarded" => discarded?(scroll(win2), scroll(win3))
          }
        )
      ]
    )
  end

  # ── Resident agent-transcript transcripts (0x86, #2654 slice 5) ───────────
  #
  # A NEW transcript family. The frames are produced by the real
  # AgentTranscriptEncoder (so an encoder change regenerates the corpus and drift
  # is caught) and folded through the frontends' real resident-store apply
  # functions (Swift AgentChatState.applyTranscript, Go residentTranscript.apply).
  #
  # Two things are asserted per transcript:
  #
  #   * `transcript_frame.expect.transcript` — the resident store's {epoch, count,
  #     truncated, message_ids} after applying the frame. This is the SHARED
  #     parity core: both frontends decode the same encoder bytes and must produce
  #     the identical id list. The BEAM oracle re-decodes the same bytes as a
  #     self-check (test/conformance/agent_transcript_corpus_test.exs).
  #
  #   * Position preservation, per-frontend because the offset models differ. Swift
  #     is SwiftUI-native (ForEach id stability preserves the scroll), so its runner
  #     asserts an anchor id stays at a store index (`transcript_assert.swift`). Go
  #     owns a top-anchored scroll offset in the store, so its runner drives the
  #     pure scrollBy/resolveScroll functions and asserts the offset + pin state
  #     (`transcript_scroll.go`, `transcript_assert.go`). Both frontends run every
  #     chat transcript; there are no go_skip entries.

  @spec append_while_scrolled_up() :: transcript()
  defp append_while_scrolled_up do
    m1 = for i <- 1..8, do: chat_msg(i, "message #{i}")
    {f1, caches1} = AgentTranscriptEncoder.encode(chat_model(1, m1), Caches.new())

    m2 = Enum.concat(m1, [chat_msg(9, "message 9")])
    {f2, _caches2} = AgentTranscriptEncoder.encode(chat_model(1, m2), caches1)

    chat_transcript(
      "append_while_scrolled_up",
      "A resident append at the bottom while the reader is scrolled up preserves the reading position: the id at the reader's anchor stays at the same store index (Swift SwiftUI id stability), and the Go top-anchored resolveScroll offset is unchanged by the bottom growth.",
      [
        transcript_frame(
          "full_replace, 8 messages",
          f1,
          chat_expect(1, false, Enum.to_list(1..8))
        ),
        transcript_scroll("reader scrolls up 4 rows, leaving the bottom", -4, %{
          "max_top" => 6,
          "expect_top_offset" => 2,
          "expect_pinned" => false,
          "expect_pin_transition" => "scrolled_away"
        }),
        transcript_frame(
          "append message 9 at the bottom",
          f2,
          chat_expect(1, false, Enum.to_list(1..9))
        ),
        transcript_assert(
          "reading position preserved across the append",
          %{"anchor_index" => 2, "anchor_id" => 3},
          %{"max_top" => 7, "expect_top_offset" => 2, "expect_pinned" => false}
        )
      ]
    )
  end

  @spec pin_to_bottom_resume() :: transcript()
  defp pin_to_bottom_resume do
    m1 = for i <- 1..6, do: chat_msg(i, "msg #{i}")
    {f1, caches1} = AgentTranscriptEncoder.encode(chat_model(1, m1), Caches.new())

    m2 = Enum.concat(m1, [chat_msg(7, "msg 7")])
    {f2, _caches2} = AgentTranscriptEncoder.encode(chat_model(1, m2), caches1)

    chat_transcript(
      "pin_to_bottom_resume",
      "A reader scrolls up (unpins), then scrolls back to the bottom (re-pins, emitting the returned-to-bottom edge). A following append is then followed: Go stays pinned; the Swift store's newest message is at the tail the bottom-anchored view follows.",
      [
        transcript_frame(
          "full_replace, 6 messages",
          f1,
          chat_expect(1, false, Enum.to_list(1..6))
        ),
        transcript_scroll("reader scrolls up 3 rows", -3, %{
          "max_top" => 4,
          "expect_top_offset" => 1,
          "expect_pinned" => false,
          "expect_pin_transition" => "scrolled_away"
        }),
        transcript_scroll("reader scrolls back to the bottom", 3, %{
          "max_top" => 4,
          "expect_top_offset" => 4,
          "expect_pinned" => true,
          "expect_pin_transition" => "returned"
        }),
        transcript_frame(
          "append message 7 while pinned",
          f2,
          chat_expect(1, false, Enum.to_list(1..7))
        ),
        transcript_assert(
          "pinned view follows the new bottom message",
          %{"anchor_index" => 6, "anchor_id" => 7},
          %{"max_top" => 5, "expect_pinned" => true}
        )
      ]
    )
  end

  @spec session_switch_full_replace() :: transcript()
  defp session_switch_full_replace do
    m1 = for i <- 1..5, do: chat_msg(i, "old #{i}")
    {f1, caches1} = AgentTranscriptEncoder.encode(chat_model(1, m1), Caches.new())

    # A new session: a different epoch and a disjoint id space. The epoch flip
    # forces a full_replace regardless of message content.
    m2 = for i <- 0..3, do: chat_msg(100 + i, "new #{i}")
    {f2, _caches2} = AgentTranscriptEncoder.encode(chat_model(2, m2), caches1)

    chat_transcript(
      "session_switch_full_replace",
      "A session switch arrives as a full_replace at a new epoch. It resets the resident store to the new session's messages and re-pins to the bottom, discarding any prior local scroll offset.",
      [
        transcript_frame(
          "full_replace, session 1 (epoch 1)",
          f1,
          chat_expect(1, false, Enum.to_list(1..5))
        ),
        transcript_scroll("reader scrolls up 2 rows in session 1", -2, %{
          "max_top" => 3,
          "expect_top_offset" => 1,
          "expect_pinned" => false,
          "expect_pin_transition" => "scrolled_away"
        }),
        transcript_frame(
          "session switch: full_replace at epoch 2",
          f2,
          chat_expect(2, false, [100, 101, 102, 103])
        ),
        transcript_assert(
          "session switch re-pins to the bottom and resets the offset",
          %{"anchor_index" => 0, "anchor_id" => 100},
          %{"max_top" => 2, "expect_top_offset" => 0, "expect_pinned" => true}
        )
      ]
    )
  end

  @spec trim_front_eviction_midstream() :: transcript()
  defp trim_front_eviction_midstream do
    # Each entry is 8 (id+len) + 200 (body) = 208 wire bytes; four fit under the
    # 1000-byte cap, a fifth does not. Growing to six messages evicts the two
    # oldest from the semantic resident suffix and marks the stream truncated.
    m1 = for i <- 1..4, do: sized_chat_msg(i, 200)
    {f1, caches1} = AgentTranscriptEncoder.encode(chat_model(1, m1, 1_000), Caches.new())

    m2 = for i <- 1..6, do: sized_chat_msg(i, 200)
    {f2, _caches2} = AgentTranscriptEncoder.encode(chat_model(1, m2, 1_000), caches1)

    chat_transcript(
      "trim_front_eviction_midstream",
      "Streaming past the resident byte cap evicts the oldest messages from the store front (append trim_front) and flags the stream truncated, instead of degrading to a full_replace per frame. Both frontends drop the trimmed prefix and keep the most-recent contiguous suffix.",
      [
        transcript_frame(
          "full_replace, 4 messages under the cap",
          f1,
          chat_expect(1, false, [1, 2, 3, 4])
        ),
        transcript_frame(
          "append past the cap: front eviction (trim_front) + truncated",
          f2,
          chat_expect(1, true, [3, 4, 5, 6])
        )
      ]
    )
  end

  @spec epoch_flip_midstream() :: transcript()
  defp epoch_flip_midstream do
    m1 = [chat_msg(1, "a"), chat_msg(2, "b"), chat_msg(3, "c")]
    {f1, caches1} = AgentTranscriptEncoder.encode(chat_model(5, m1), Caches.new())

    m2 = Enum.concat(m1, [chat_msg(4, "d")])
    {f2, caches2} = AgentTranscriptEncoder.encode(chat_model(5, m2), caches1)

    # Same messages, new epoch: the epoch token flip alone forces a full_replace.
    {f3, _caches3} = AgentTranscriptEncoder.encode(chat_model(6, m2), caches2)

    chat_transcript(
      "epoch_flip_midstream",
      "An in-epoch append followed by an epoch flip. The append stays incremental; the epoch flip forces a full_replace even though the messages are unchanged, and both frontends adopt the new epoch.",
      [
        transcript_frame("full_replace at epoch 5", f1, chat_expect(5, false, [1, 2, 3])),
        transcript_frame(
          "append message 4 within epoch 5",
          f2,
          chat_expect(5, false, [1, 2, 3, 4])
        ),
        transcript_frame(
          "epoch flip to 6 forces a full_replace",
          f3,
          chat_expect(6, false, [1, 2, 3, 4])
        )
      ]
    )
  end

  @spec streaming_tail_patch() :: transcript()
  defp streaming_tail_patch do
    m1 = [chat_msg(1, "question"), {2, {:assistant, "par"}}]
    {f1, caches1} = AgentTranscriptEncoder.encode(chat_model(1, m1), Caches.new())

    # The streaming assistant message (id 2) grows in place: same id, new content.
    m2 = [chat_msg(1, "question"), {2, {:assistant, "partial answer"}}]
    {f2, _caches2} = AgentTranscriptEncoder.encode(chat_model(1, m2), caches1)

    chat_transcript(
      "streaming_tail_patch",
      "The streaming last message is patched in place by id (same id, new content). The store count stays 2 with ids [1, 2]; a frontend that appended instead of upserting by id would show a duplicate, which the count assertion catches.",
      [
        transcript_frame(
          "full_replace, user + streaming assistant",
          f1,
          chat_expect(1, false, [1, 2])
        ),
        transcript_frame(
          "streaming tail patch of message 2 (same id, new content)",
          f2,
          chat_expect(1, false, [1, 2])
        )
      ]
    )
  end

  # ── Chat builders + step shaping ──────────────────────────────────────────

  @spec chat_model(non_neg_integer(), [AgentChat.message()], pos_integer() | nil) :: AgentChat.t()
  defp chat_model(epoch, messages, max_bytes \\ nil)

  defp chat_model(epoch, messages, nil) do
    %AgentChat{visible?: true, resident_messages: messages, transcript_epoch: epoch}
  end

  defp chat_model(epoch, messages, max_bytes) do
    {resident_messages, resident_truncated?} =
      AgentChat.resident_suffix(messages, max_bytes, &AgentChatMessageCodec.resident_entry_size/1)

    %AgentChat{
      visible?: true,
      resident_messages: resident_messages,
      resident_truncated?: resident_truncated?,
      transcript_epoch: epoch
    }
  end

  @spec chat_msg(pos_integer(), String.t()) :: AgentChat.message()
  defp chat_msg(id, text), do: {id, {:assistant, text}}

  # A user message whose encoded body is exactly `body_bytes` (>= 5): the body is
  # 0x01 + len:u32 + text, so the text length is body_bytes - 5. Used to hit the
  # resident byte cap deterministically.
  @spec sized_chat_msg(pos_integer(), pos_integer()) :: AgentChat.message()
  defp sized_chat_msg(id, body_bytes) when body_bytes >= 5 do
    {id, {:user, String.duplicate("x", body_bytes - 5)}}
  end

  @spec chat_expect(non_neg_integer(), boolean(), [pos_integer()]) :: map()
  defp chat_expect(epoch, truncated?, ids) do
    %{
      "epoch" => epoch,
      "count" => length(ids),
      "truncated" => truncated?,
      "message_ids" => ids
    }
  end

  @spec transcript_frame(String.t(), binary(), map()) :: map()
  defp transcript_frame(note, frame, expect_transcript) do
    %{
      "kind" => "transcript_frame",
      "opcode" => @op_gui_agent_transcript,
      "note" => note,
      "payload_base64" => Base.encode64(frame),
      "expect" => %{"transcript" => expect_transcript}
    }
  end

  @spec transcript_scroll(String.t(), integer(), map()) :: map()
  defp transcript_scroll(note, rows, go) do
    %{"kind" => "transcript_scroll", "note" => note, "rows" => rows, "go" => go}
  end

  @spec transcript_assert(String.t(), map(), map()) :: map()
  defp transcript_assert(note, swift, go) do
    %{"kind" => "transcript_assert", "note" => note, "swift" => swift, "go" => go}
  end

  @spec chat_transcript(String.t(), String.t(), [map()]) :: transcript()
  defp chat_transcript(name, description, steps) do
    transcript(name, "chat", %{swift: true, go: true}, description, steps)
  end

  # ── Native keyboard ownership transcripts (#3512) ──────────────────────────

  @spec picker_focus_survives_window_becoming_key() :: transcript()
  defp picker_focus_survives_window_becoming_key do
    focus_transcript(
      "picker_focus_survives_window_becoming_key",
      "Window activation reapplies the committed picker owner, not the editor view.",
      [
        focus_frame("picker owns keyboard input", :picker_query, :picker, "picker_query"),
        native_event("window_did_become_key", "activate the editor window", %{}, "picker_query")
      ]
    )
  end

  @spec prompt_returns_to_editor_after_native_modal() :: transcript()
  defp prompt_returns_to_editor_after_native_modal do
    focus_transcript(
      "prompt_returns_to_editor_after_native_modal",
      "A native modal temporarily suspends focus application; closing it restores the committed prompt owner.",
      [
        focus_frame("prompt uses the editor responder", :editor_view, :prompt, "editor_view"),
        native_event("native_modal_began", "open a native modal scope", %{}, "editor_view"),
        focus_frame(
          "defer picker ownership during the modal",
          :picker_query,
          :picker,
          "editor_view"
        ),
        focus_frame(
          "prompt becomes the latest pending owner",
          :editor_view,
          :prompt,
          "editor_view"
        ),
        native_event("native_modal_ended", "close the native modal scope", %{}, "editor_view"),
        native_event(
          "native_modal_restored",
          "retry native modal restoration",
          %{},
          "editor_view"
        )
      ]
    )
  end

  @spec inline_edit_survives_swiftui_rebuild() :: transcript()
  defp inline_edit_survives_swiftui_rebuild do
    focus_transcript(
      "inline_edit_survives_swiftui_rebuild",
      "A SwiftUI hierarchy update cannot replace the committed inline-edit responder with the editor view.",
      [
        focus_frame("inline edit owns keyboard input", :inline_edit, :inline_edit, "inline_edit"),
        native_event(
          "swiftui_hierarchy_rebuilt",
          "retry after SwiftUI updates",
          %{},
          "inline_edit"
        )
      ]
    )
  end

  @spec file_drop_returns_to_named_owner() :: transcript()
  defp file_drop_returns_to_named_owner do
    focus_transcript(
      "file_drop_returns_to_named_owner",
      "File-drop completion restores the named picker responder instead of inferring editor focus.",
      [
        focus_frame("picker owns keyboard input", :picker_query, :picker, "picker_query"),
        native_event("file_drop_completed", "finish the native file drop", %{}, "picker_query")
      ]
    )
  end

  @spec pointer_return_respects_named_owner() :: transcript()
  defp pointer_return_respects_named_owner do
    focus_transcript(
      "pointer_return_respects_named_owner",
      "Returning the pointer to the editor leaves the committed search field in control of keyboard input.",
      [
        focus_frame("search owns keyboard input", :search_query, :search, "search_query"),
        native_event("pointer_returned", "return the pointer to the editor", %{}, "search_query")
      ]
    )
  end

  @spec agent_overlay_toggle_keeps_owner() :: transcript()
  defp agent_overlay_toggle_keeps_owner do
    focus_transcript(
      "agent_overlay_toggle_keeps_owner",
      "Agent overlay key routing can change without inventing a different keyboard owner.",
      [
        focus_frame("agent uses the editor responder", :editor_view, :agent, "editor_view"),
        native_event(
          "agent_overlay_visibility_changed",
          "show the agent overlay",
          %{"visible" => true},
          "editor_view"
        ),
        native_event(
          "agent_overlay_visibility_changed",
          "hide the agent overlay",
          %{"visible" => false},
          "editor_view"
        )
      ]
    )
  end

  @spec owner_change_deferred_during_local_text_editing() :: transcript()
  defp owner_change_deferred_during_local_text_editing do
    rename = %{"kind" => "workspace_rename"}
    icon_search = %{"kind" => "workspace_icon_search"}

    focus_transcript(
      "owner_change_deferred_during_local_text_editing",
      "Both frontend-local text leases retain native focus while frames arrive, then apply the latest committed owner when editing ends.",
      [
        focus_frame("editor initially owns keyboard input", :editor_view, :editor, "editor_view"),
        native_event(
          "local_text_editing_began",
          "begin workspace rename",
          rename,
          "local_text_field"
        ),
        focus_frame(
          "defer picker ownership during rename",
          :picker_query,
          :picker,
          "local_text_field"
        ),
        native_event(
          "local_text_editing_ended",
          "finish workspace rename",
          rename,
          "picker_query"
        ),
        native_event(
          "local_text_editing_began",
          "begin workspace icon search",
          icon_search,
          "local_text_field"
        ),
        focus_frame(
          "defer search ownership during icon search",
          :search_query,
          :search,
          "local_text_field"
        ),
        native_event(
          "local_text_editing_ended",
          "finish workspace icon search",
          icon_search,
          "search_query"
        )
      ]
    )
  end

  @spec owner_applied_when_responder_registers_late() :: transcript()
  defp owner_applied_when_responder_registers_late do
    focus_transcript(
      "owner_applied_when_responder_registers_late",
      "An unavailable responder retains pending ownership until registration; later removal of an inactive field cannot steal focus.",
      [
        focus_frame(
          "editor owns input before inline registration",
          :editor_view,
          :editor,
          "editor_view"
        ),
        focus_frame(
          "inline edit has not registered yet",
          :inline_edit,
          :inline_edit,
          "editor_view"
        ),
        native_event(
          "responder_registered",
          "register the pending inline editor",
          %{"kind" => "inline_edit"},
          "inline_edit"
        ),
        focus_frame(
          "native field editing defers return to editor",
          :editor_view,
          :editor,
          "inline_edit"
        ),
        native_event(
          "native_text_editing_ended",
          "finish editing the inline field",
          %{},
          "editor_view"
        ),
        native_event(
          "responder_unregistered",
          "remove the inactive inline editor",
          %{"kind" => "inline_edit"},
          "editor_view"
        ),
        native_event(
          "responder_registered",
          "register the replacement inline editor",
          %{"kind" => "inline_edit"},
          "editor_view"
        )
      ]
    )
    |> Map.put("setup", %{"unregistered_responders" => ["inline_edit"]})
  end

  @spec keyframe_reasserts_owner() :: transcript()
  defp keyframe_reasserts_owner do
    focus_transcript(
      "keyframe_reasserts_owner",
      "A fresh encoder cache re-emits an unchanged owner on a keyframe; first-frame and pointer lifecycle events preserve it.",
      [
        focus_frame("picker owner in initial keyframe", :picker_query, :picker, "picker_query"),
        native_event(
          "first_frame_rendered",
          "record the first rendered frame",
          %{},
          "picker_query"
        ),
        native_event("pointer_returned", "return the pointer to the editor", %{}, "picker_query"),
        focus_frame(
          "same picker owner reasserted by keyframe",
          :picker_query,
          :picker,
          "picker_query"
        )
      ]
    )
  end

  @spec native_text_editing_returns_to_latest_owner() :: transcript()
  defp native_text_editing_returns_to_latest_owner do
    focus_transcript(
      "native_text_editing_returns_to_latest_owner",
      "Native field editing defers an incoming editor owner until AppKit ends editing and the policy retries.",
      [
        focus_frame("picker field starts native editing", :picker_query, :picker, "picker_query"),
        focus_frame(
          "editor owner is pending during native editing",
          :editor_view,
          :editor,
          "picker_query"
        ),
        native_event(
          "native_text_editing_ended",
          "finish native picker editing",
          %{},
          "editor_view"
        )
      ]
    )
  end

  @spec focus_frame(String.t(), FocusOwner.responder(), FocusOwner.surface(), String.t()) :: map()
  defp focus_frame(note, responder, surface, first_responder) do
    owner = %FocusOwner{responder: responder, surface: surface, window_id: 1, generation: 1}
    # Each focus frame is a keyframe snapshot, including unchanged ownership.
    {payload, _caches} = FocusOwnerEncoder.encode(owner, Caches.new())
    frame(@op_gui_focus_owner, note, payload, %{"first_responder" => first_responder})
  end

  @spec native_event(String.t(), String.t(), map(), String.t()) :: map()
  defp native_event(event, note, args, first_responder) do
    %{
      "kind" => "native_event",
      "event" => event,
      "note" => note,
      "args" => args,
      "expect" => %{"first_responder" => first_responder}
    }
  end

  @spec focus_transcript(String.t(), String.t(), [map()]) :: transcript()
  defp focus_transcript(name, description, steps) do
    transcript(
      name,
      "focus",
      %{
        swift: true,
        go: false,
        go_skip_reason: "no native responder chain; keyboard owner is BEAM-routed"
      },
      description,
      steps |> Enum.with_index(1) |> Enum.map(&focus_transaction/1)
    )
  end

  @spec focus_transaction({map(), pos_integer()}) :: map()
  defp focus_transaction({%{"kind" => "frame", "payload_base64" => encoded} = step, sequence}) do
    # Focus does not depend on theme colors; supply every required slot through the real encoder.
    slots = Enum.concat([1..0x17, 0x20..0x2A, 0x30..0x3A, [0x40], 0x50..0x62, 0xA0..0xAE])
    model = %Theme{name: :focus_conformance, color_slots: Enum.map(slots, &{&1, 0})}
    {theme, _caches} = ThemeEncoder.encode(model, Caches.new())

    begin_frame =
      :begin_frame
      |> Writer.new()
      |> Writer.uint8(:opcode, Opcodes.begin_frame())
      |> Writer.uint32(:frame_seq, sequence)
      |> Writer.uint32(:base_frame_seq, 0)
      |> Writer.uint32(:generation, 1)
      |> Writer.finish()

    commit_frame =
      :commit_frame
      |> Writer.new()
      |> Writer.uint8(:opcode, Opcodes.commit_frame())
      |> Writer.uint32(:frame_seq, sequence)
      |> Writer.uint32(:input_seq, 0)
      |> Writer.finish()

    payload =
      IO.iodata_to_binary([
        begin_frame,
        theme,
        Base.decode64!(encoded),
        commit_frame
      ])

    %{step | "payload_base64" => Base.encode64(payload)}
  end

  defp focus_transaction({step, _sequence}), do: step

  # ── Reconciliation rule (mirrors docs/GUI_PROTOCOL.md) ────────────────────

  # These clauses mirror the documented offset-transform reconciliation rule so
  # the expected offset_discarded matches the real frontend decision functions
  # (Swift shouldResetScrollPresentation / Go localPresentation.reconcileScroll).
  @spec discarded?(sp(), sp()) :: boolean()
  defp discarded?(_prev, %ScrollPresentation{reset_required: true}), do: true

  defp discarded?(%ScrollPresentation{scroll_seq: p}, %ScrollPresentation{scroll_seq: n})
       when n > p,
       do: true

  defp discarded?(%ScrollPresentation{} = prev, %ScrollPresentation{} = next),
    do: not same_anchor_key?(prev, next)

  @spec same_anchor_key?(sp(), sp()) :: boolean()
  defp same_anchor_key?(%ScrollPresentation{} = a, %ScrollPresentation{} = b) do
    a.content_epoch == b.content_epoch and a.layout_generation == b.layout_generation and
      a.anchor_top == b.anchor_top and a.anchor_left == b.anchor_left
  end

  # ── Render-model builders ─────────────────────────────────────────────────

  @spec window(keyword()) :: RW.t()
  defp window(opts) do
    wid = Keyword.fetch!(opts, :window_id)
    rows = Keyword.fetch!(opts, :rows)
    top = Keyword.get(opts, :top, 0)
    width = Keyword.get(opts, :content_width, 40)
    height = Keyword.get(opts, :content_height, 10)

    %RW{
      window_id: wid,
      content_kind: :buffer,
      rect: {0, 0, width, height},
      rows: rows,
      cursor_row: Keyword.get(opts, :cursor_row, 0),
      cursor_col: Keyword.get(opts, :cursor_col, 0),
      cursor_shape: :block,
      content_epoch: Keyword.get(opts, :epoch, 1),
      full_refresh: Keyword.get(opts, :full_refresh, true),
      contiguous_rows: true,
      scroll_seq: Keyword.get(opts, :scroll_seq, 0),
      selection: Keyword.get(opts, :selection),
      accessibility_generation: Keyword.get(opts, :accessibility_generation, 0),
      accessibility_cursor: Keyword.get(opts, :accessibility_cursor),
      accessibility_selection_ranges: Keyword.get(opts, :accessibility_selection_ranges, []),
      geometry: geometry(wid, top, Keyword.get(opts, :viewport_left, 0), width, height)
    }
  end

  @spec geometry(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          PaneGeometry.t()
  defp geometry(wid, top, left, width, height) do
    gutter = 5

    %PaneGeometry{
      window_id: wid,
      total_rect: {0, 0, width + gutter, height},
      content_rect: {0, 0, width, height},
      text_rect: {0, gutter, width, height},
      gutter_rect: {0, 0, gutter, height},
      clip_rect: {0, 0, width, height},
      viewport: %Viewport{
        top: top,
        left: left,
        rows: height,
        cols: width,
        total_lines: 1000,
        visual_row_offset: 0,
        total_visual_rows: 1000
      },
      gutter_metrics: %GutterMetrics{line_number_width: 4, sign_col_width: 1},
      hit_regions: []
    }
  end

  @spec rows_for(non_neg_integer(), non_neg_integer()) :: [Row.t()]
  defp rows_for(start, count) do
    for i <- 0..(count - 1), do: row(start + i, "line #{start + i}")
  end

  @spec row(non_neg_integer(), String.t()) :: Row.t()
  defp row(buf_line, text) do
    %Row{
      row_id: Row.stable_id(:normal, buf_line),
      row_type: :normal,
      buf_line: buf_line,
      visual_index: buf_line,
      text: text,
      spans: [],
      content_hash: Row.compute_hash(text, [])
    }
  end

  @spec accessibility_row(non_neg_integer(), Row.row_type(), String.t()) :: Row.t()
  defp accessibility_row(buf_line, row_type, text) do
    %Row{
      row_id: Row.stable_id(row_type, buf_line),
      row_type: row_type,
      buf_line: buf_line,
      visual_index: buf_line,
      text: text,
      spans: [],
      content_hash: Row.compute_hash(text, [])
    }
  end

  # A closed fold's header: it stands for its own line and the lines the fold hides.
  @spec fold_row(non_neg_integer(), String.t(), pos_integer()) :: Row.t()
  defp fold_row(buf_line, text, source_lines) do
    %Row{
      row_id: Row.stable_id(:fold_start, buf_line),
      row_type: :fold_start,
      buf_line: buf_line,
      visual_index: buf_line,
      text: text,
      spans: [],
      source_lines: source_lines,
      content_hash: Row.compute_fold_hash(text, [], source_lines)
    }
  end

  # A complete resident store: `total_lines` source lines shown as exactly these rows.
  @spec resident_window([Row.t()], non_neg_integer(), keyword()) :: RW.t()
  defp resident_window(rows, total_lines, opts) do
    win =
      window(
        [window_id: 1, rows: rows, epoch: 1, top: Keyword.get(opts, :top, 0)] ++
          Keyword.take(opts, [:full_refresh, :content_height])
      )

    viewport = %{
      win.geometry.viewport
      | total_lines: total_lines,
        total_visual_rows: length(rows),
        visual_row_offset: Keyword.get(opts, :offset, 0)
    }

    %{
      win
      | row_store_mode: {:resident, length(rows)},
        wrapped: Keyword.get(opts, :wrapped, false),
        contiguous_rows: false,
        geometry: %{win.geometry | viewport: viewport}
    }
  end

  @spec virtual_row(non_neg_integer(), non_neg_integer(), String.t()) :: Row.t()
  defp virtual_row(buf_line, slot, text) do
    %Row{
      row_id: Row.stable_decoration_id(:virtual_line, buf_line, slot),
      row_type: :virtual_line,
      buf_line: buf_line,
      visual_index: 0,
      text: text,
      spans: [],
      content_hash: Row.compute_hash(text, [])
    }
  end

  @spec continuation_row(non_neg_integer(), pos_integer(), String.t()) :: Row.t()
  defp continuation_row(buf_line, slot, text) do
    %Row{
      row_id: Row.stable_id(:wrap_continuation, buf_line, slot),
      row_type: :wrap_continuation,
      buf_line: buf_line,
      visual_index: 0,
      text: text,
      spans: [],
      content_hash: Row.compute_hash(text, [])
    }
  end

  # For one source line: the first rank of its group, and the rank of the row that carries the group's count.
  @spec line_rank(non_neg_integer(), non_neg_integer(), non_neg_integer()) :: map()
  defp line_rank(line, group_first_rank, count_row_rank),
    do: %{
      "line" => line,
      "group_first_rank" => group_first_rank,
      "count_row_rank" => count_row_rank
    }

  @spec source_row(non_neg_integer(), non_neg_integer(), String.t()) :: Row.t()
  defp source_row(source_id, buf_line, text) do
    %Row{
      row_id: Row.stable_id(:normal, source_id),
      row_type: :normal,
      buf_line: buf_line,
      visual_index: 0,
      text: text,
      spans: [],
      content_hash: Row.compute_hash(text, [])
    }
  end

  @spec hashes([Row.t()]) :: %{non_neg_integer() => non_neg_integer()}
  defp hashes(rows), do: Map.new(rows, fn %Row{} = r -> {r.row_id, r.content_hash} end)

  @spec scroll(RW.t()) :: sp()
  defp scroll(%RW{} = win), do: ScrollPresentation.from_window(win)

  @spec anchor(RW.t()) :: %{String.t() => non_neg_integer()}
  defp anchor(%RW{} = win) do
    %ScrollPresentation{anchor_top: top, anchor_left: left} = scroll(win)
    %{"top" => top, "left" => left}
  end

  # ── Step + transcript shaping ─────────────────────────────────────────────

  @spec window_frame_payload!([binary()], non_neg_integer()) :: binary()
  defp window_frame_payload!(commands, expected_opcode) do
    Enum.find(commands, fn
      <<^expected_opcode, _rest::binary>> -> true
      _command -> false
    end) || raise "missing window frame opcode 0x#{Integer.to_string(expected_opcode, 16)}"
  end

  @spec frame(non_neg_integer(), String.t(), binary(), map()) :: map()
  defp frame(opcode, note, payload, expect) do
    %{
      "kind" => "frame",
      "opcode" => opcode,
      "note" => note,
      "payload_base64" => Base.encode64(payload),
      "expect" => expect
    }
  end

  @spec inject_offset(non_neg_integer(), integer(), integer()) :: map()
  defp inject_offset(window_id, row_offset, col_offset) do
    %{
      "kind" => "inject_offset",
      "window_id" => window_id,
      "row_offset" => row_offset,
      "col_offset" => col_offset
    }
  end

  @spec rows_expect([Row.t()]) :: [map()]
  defp rows_expect(rows) do
    Enum.map(rows, fn %Row{} = r ->
      %{
        "row_id" => Integer.to_string(r.row_id),
        "content_hash" => r.content_hash,
        "buf_line" => r.buf_line
      }
    end)
  end

  @spec transcript(String.t(), String.t(), map(), String.t(), [map()]) :: transcript()
  defp transcript(name, category, frontends, description, steps) do
    %{
      "name" => name,
      "category" => category,
      "description" => description,
      "frontends" => %{
        "swift" => Map.get(frontends, :swift, true),
        "go" => Map.get(frontends, :go, true),
        "go_skip_reason" => Map.get(frontends, :go_skip_reason)
      },
      "steps" => steps
    }
  end

  @spec write_transcript(transcript()) :: :ok
  defp write_transcript(%{"name" => name, "category" => category} = transcript) do
    path = Path.join([@corpus_dir, category, name <> ".json"])
    File.write!(path, JSON.encode!(transcript) <> "\n")
    :ok
  end

  @spec check_transcript!(transcript()) :: :ok
  defp check_transcript!(%{"name" => name, "category" => category} = transcript) do
    check_bytes!(
      Path.join([@corpus_dir, category, name <> ".json"]),
      JSON.encode!(transcript) <> "\n"
    )
  end

  @spec check_bytes!(String.t(), binary()) :: :ok
  defp check_bytes!(path, expected) do
    case File.read(path) do
      {:ok, ^expected} ->
        :ok

      {:ok, actual} ->
        key =
          case JSON.decode(actual) do
            {:ok, recorded} ->
              first_difference(recorded, JSON.decode!(expected), "") || "JSON encoding"

            {:error, _reason} ->
              "invalid JSON"
          end

        Mix.raise("conformance corpus differs: #{path} at #{key}; run mix conformance.gen")

      {:error, reason} ->
        Mix.raise(
          "cannot read conformance corpus #{path}: #{inspect(reason)}; run mix conformance.gen"
        )
    end
  end

  @spec check_index!([transcript()]) :: :ok
  defp check_index!(transcripts) do
    check_bytes!(Path.join(@corpus_dir, "index.json"), JSON.encode!(index(transcripts)) <> "\n")
  end

  @spec write_index([transcript()]) :: :ok
  defp write_index(transcripts) do
    File.write!(Path.join(@corpus_dir, "index.json"), JSON.encode!(index(transcripts)) <> "\n")
    :ok
  end

  @spec index([transcript()]) :: map()
  defp index(transcripts) do
    entries =
      Enum.map(transcripts, fn t ->
        %{
          "name" => t["name"],
          "category" => t["category"],
          "file" => Path.join(t["category"], t["name"] <> ".json"),
          "swift" => t["frontends"]["swift"],
          "go" => t["frontends"]["go"],
          "go_skip_reason" => t["frontends"]["go_skip_reason"]
        }
      end)

    %{"version" => 1, "transcripts" => entries}
  end
end
