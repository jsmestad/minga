defmodule MingaEditor.WindowTest do
  use ExUnit.Case, async: true

  alias MingaEditor.UI.Popup.Active, as: PopupActive
  alias Minga.Popup.Rule, as: PopupRule
  alias MingaEditor.Viewport
  alias MingaEditor.Window
  alias MingaEditor.Window.RenderCache

  defp make_window do
    Window.new(1, spawn(fn -> :ok end), 24, 80)
  end

  describe "editor ownership" do
    test "window carries only bounded editor render observations" do
      window = make_window()

      assert %RenderCache{
               viewport_top: 0,
               viewport_left: 0,
               cursor_line: 0,
               cursor_col: 0,
               buffer_version: 0
             } = window.render_cache

      refute Map.has_key?(window.render_cache, :fully_dirty?)
      refute Map.has_key?(window.render_cache, :retained_rows)
      refute Map.has_key?(window.render_cache, :resident_build)
      refute Map.has_key?(window.render_cache, :line_identity)
    end

    test "window source neither aliases nor calls renderer cache APIs" do
      source = File.read!("lib/minga_editor/window.ex")

      refute source =~ "MingaEditor.Renderer.WindowCache"
      refute source =~ "Renderer.WindowCache"
      refute source =~ "retained_rows"
      refute source =~ "resident_build"
      refute source =~ "snapshot_after_render"
    end

    test "synchronous observations update only viewport and bounded metadata" do
      window = %{make_window() | cursor: {7, 11}}
      viewport = window.viewport |> Viewport.put_top(5) |> Map.put(:left, 3)
      observed = Window.observe_render(window, viewport, 42)

      assert observed.viewport == viewport
      assert observed.render_cache == RenderCache.new(5, 3, 7, 11, 42)
      assert observed.content == window.content
      assert observed.fold_map == window.fold_map
    end
  end

  describe "viewport and input metadata" do
    test "resize clamps dimensions and preserves editor-owned cache type" do
      resized = Window.resize(make_window(), 0, 0)

      assert resized.viewport.rows == 1
      assert resized.viewport.cols == 1
      assert %RenderCache{} = resized.render_cache
    end

    test "scrolling and authoritative scroll markers remain editor-owned" do
      window = make_window() |> Window.scroll_viewport(5, 100) |> Window.mark_scroll_echo()
      marked = Window.mark_authoritative_scroll(window)

      assert window.viewport.top == 5
      assert window.scroll_echo_anchor == {5, 0, 0}
      assert Window.authoritative_scroll_seq(marked) == 1
      assert %RenderCache{} = marked.render_cache
    end

    test "popup? reflects popup metadata" do
      window = make_window()
      refute Window.popup?(window)

      popup_window = %{window | popup_meta: PopupActive.new(PopupRule.new("*test*"), 1)}
      assert Window.popup?(popup_window)
    end
  end

  describe "apply_edit/3" do
    alias Minga.Buffer.EditDelta
    alias Minga.Editing.Fold.Range, as: FoldRange
    alias MingaEditor.FoldMap

    defp folded_window do
      make_window()
      |> Window.set_fold_ranges([FoldRange.new!(2, 4), FoldRange.new!(10, 20)])
      |> Window.fold_at(10)
    end

    defp spans(ranges), do: Enum.map(ranges, &{&1.start_line, &1.end_line})

    test "showing a different buffer neither hides its rows nor offers the old fold ranges" do
      %{content: {:buffer, original}} = window = folded_window()
      assert Window.show_buffer(window, original) === window

      replacement = spawn(fn -> :ok end)
      switched = Window.show_buffer(window, replacement)
      refute Window.has_folds?(switched)
      assert Window.toggle_fold(switched, 10) === switched
    end

    test "a closed fold stays closed when a line is added above it and the parser reports the moved range" do
      window =
        Window.apply_edit(folded_window(), EditDelta.insertion(0, {0, 0}, "", {1, 0}), :reveal)

      assert spans(FoldMap.folds(window.fold_map)) == [{11, 21}]
      assert spans(window.fold_ranges) == [{3, 5}, {11, 21}]

      reparsed = Window.set_fold_ranges(window, [FoldRange.new!(3, 5), FoldRange.new!(11, 21)])
      assert spans(FoldMap.folds(reparsed.fold_map)) == [{11, 21}]
    end

    test "the available ranges move before the parser answers, so a fold toggled in between lands on the right lines" do
      window =
        folded_window()
        |> Window.apply_edit(EditDelta.insertion(0, {0, 0}, "", {1, 0}), :move)
        |> Window.fold_at(3)

      assert spans(FoldMap.folds(window.fold_map)) == [{3, 5}, {11, 21}]
    end

    test "a line opened below a closed fold's summary line opens the fold where the writer types and grows it elsewhere" do
      opened = EditDelta.insertion(0, {10, 8}, "", {11, 0})

      typing = Window.apply_edit(folded_window(), opened, :reveal)
      assert FoldMap.folds(typing.fold_map) == []
      assert spans(typing.fold_ranges) == [{2, 4}, {10, 21}]

      other = Window.apply_edit(folded_window(), opened, :move)
      assert spans(FoldMap.folds(other.fold_map)) == [{10, 21}]
      assert spans(other.fold_ranges) == [{2, 4}, {10, 21}]
    end

    test "an edit below every fold returns the same window" do
      window = folded_window()

      assert Window.apply_edit(window, EditDelta.insertion(0, {30, 0}, "", {31, 0}), :reveal) ===
               window
    end

    test "an edit that stays on one line returns the same window" do
      window = folded_window()

      for delta <- [
            EditDelta.insertion(0, {15, 2}, "", {15, 3}),
            EditDelta.deletion(0, 0, {10, 0}, {10, 2}),
            EditDelta.replacement(0, 0, {20, 0}, {20, 4}, "", {20, 2})
          ] do
        assert Window.apply_edit(window, delta, :reveal) === window
      end
    end

    test "lines replaced by the same number of lines still remove a fold whose first line they replaced" do
      replaced = EditDelta.replacement(0, 0, {9, 0}, {11, 4}, "", {11, 2})
      window = Window.apply_edit(folded_window(), replaced, :move)

      assert FoldMap.folds(window.fold_map) == []
      assert spans(window.fold_ranges) == [{2, 4}]
    end

    test "parser ranges computed before a change the folds followed are ignored, and the next parse reconciles" do
      # Two lines are added above the closed fold while the parse of the first one is still running.
      window =
        folded_window()
        |> Window.apply_buffer_change(EditDelta.insertion(0, {0, 0}, "", {1, 0}), 1, :move)
        |> Window.apply_buffer_change(EditDelta.insertion(0, {0, 0}, "", {1, 0}), 2, :move)

      assert spans(FoldMap.folds(window.fold_map)) == [{12, 22}]

      stale = Window.set_fold_ranges(window, [FoldRange.new!(3, 5), FoldRange.new!(11, 21)], 1)
      assert stale === window

      current = Window.set_fold_ranges(window, [FoldRange.new!(4, 6), FoldRange.new!(12, 22)], 2)
      assert spans(FoldMap.folds(current.fold_map)) == [{12, 22}]
      assert spans(current.fold_ranges) == [{4, 6}, {12, 22}]
    end

    test "a change the parser's ranges already cover is not applied again" do
      window = Window.set_fold_ranges(folded_window(), [FoldRange.new!(11, 21)], 4)

      late =
        Window.apply_buffer_change(window, EditDelta.insertion(0, {0, 0}, "", {1, 0}), 4, :move)

      assert late === window
    end

    test "a bulk change moves nothing, and parser ranges older than it are ignored" do
      window = Window.apply_buffer_change(folded_window(), nil, 3, :move)

      assert spans(FoldMap.folds(window.fold_map)) == [{10, 20}]
      assert Window.set_fold_ranges(window, [FoldRange.new!(30, 40)], 2) === window

      assert spans(Window.set_fold_ranges(window, [FoldRange.new!(30, 40)], 3).fold_ranges) == [
               {30, 40}
             ]
    end

    test "a window that shows another buffer takes that buffer's ranges from its first sequence" do
      window =
        folded_window()
        |> Window.apply_buffer_change(nil, 90, :move)
        |> Window.show_buffer(spawn(fn -> :ok end))
        |> Window.set_fold_ranges([FoldRange.new!(1, 3)], 0)

      assert spans(window.fold_ranges) == [{1, 3}]
    end

    test "a window with no folds is returned as it is" do
      window = make_window()

      assert Window.apply_edit(window, EditDelta.insertion(0, {0, 0}, "", {1, 0}), :reveal) ===
               window
    end
  end

  describe "a fold change and the viewport" do
    alias Minga.Editing.Fold.Range, as: FoldRange
    alias MingaEditor.FoldMap

    @fold_ranges [{2, 4}, {10, 20}, {30, 40}]

    # A window whose top shows `line`, with the given folds closed.
    defp scrolled_to(line, closed \\ []) do
      window =
        make_window()
        |> Window.set_fold_ranges(
          Enum.map(@fold_ranges, fn {first, last} -> FoldRange.new!(first, last) end)
        )

      window = Enum.reduce(closed, window, &Window.fold_at(&2, &1))
      top = FoldMap.buffer_to_visible(window.fold_map, line)
      %{window | viewport: Viewport.put_top(window.viewport, top)}
    end

    defp top_line(window), do: FoldMap.visible_to_buffer(window.fold_map, window.viewport.top)

    defp change(window, {:set_fold_ranges, ranges}),
      do:
        Window.set_fold_ranges(
          window,
          Enum.map(ranges, fn {first, last} -> FoldRange.new!(first, last) end)
        )

    defp change(window, {operation, line}), do: apply(Window, operation, [window, line])
    defp change(window, operation), do: apply(Window, operation, [window])

    changes = [
      {"closing a fold above the top", [], {:fold_at, 10}},
      {"toggling a fold closed above the top", [], {:toggle_fold, 2}},
      {"closing a nest of folds above the top", [], {:fold_recursive_at, 10}},
      {"closing every fold", [], :fold_all},
      {"opening a fold above the top", [2, 10], {:unfold_at, 10}},
      {"toggling a fold open above the top", [2, 10], {:toggle_fold, 2}},
      {"opening a nest of folds above the top", [2, 10], {:unfold_recursive_at, 10}},
      {"opening every fold", [2, 10, 30], :unfold_all},
      {"a parse that drops a closed fold above the top", [2, 10],
       {:set_fold_ranges, [{2, 4}, {30, 40}]}},
      {"closing a fold below the top", [], {:fold_at, 30}}
    ]

    for {name, closed, operation} <- changes do
      test "#{name} keeps the same line on top" do
        window = scrolled_to(25, unquote(closed))
        changed = change(window, unquote(Macro.escape(operation)))

        assert changed.fold_map != window.fold_map
        assert top_line(changed) == 25
      end

      test "#{name} keeps the row inside the top line" do
        operation = unquote(Macro.escape(operation))

        wrapped = scrolled_to(25, unquote(closed))

        wrapped = %{
          wrapped
          | viewport: Viewport.put_top_visual(wrapped.viewport, wrapped.viewport.top, 2, 4)
        }

        assert change(wrapped, operation).viewport.visual_row_offset == 2

        decorated = scrolled_to(25, unquote(closed))
        top = decorated.viewport.top

        decorated = %{
          decorated
          | viewport: Viewport.put_top_mixed(decorated.viewport, top, {:above, 1}, 1)
        }

        changed = change(decorated, operation).viewport
        assert {changed.mixed_row_anchor, changed.visual_row_offset} == {{:above, 1}, 1}
      end
    end

    # The scroll sequence a frontend sees after the frame that follows `window`, settled first on `before`.
    defp scroll_seq_after(before, window) do
      alias MingaEditor.Renderer.WindowCache

      settle = fn cache, settled ->
        WindowCache.settle_scroll_seq(
          cache,
          Viewport.scroll_anchor(settled.viewport),
          settled.scroll_echo_anchor,
          Window.authoritative_scroll_seq(settled)
        )
      end

      %WindowCache{} |> settle.(before) |> settle.(window) |> WindowCache.scroll_seq()
    end

    for {name, closed, operation} <- changes do
      test "#{name} does not advance the scroll sequence, so a frontend keeps its scroll gesture" do
        window = scrolled_to(25, unquote(closed))
        changed = change(window, unquote(Macro.escape(operation)))

        assert scroll_seq_after(window, changed) == scroll_seq_after(window, window)
      end
    end

    test "a fold that closes over the top line advances the scroll sequence" do
      window = scrolled_to(15)
      changed = Window.fold_at(window, 10)

      assert scroll_seq_after(window, changed) == scroll_seq_after(window, window) + 1
    end

    test "a later jump still advances the scroll sequence after a fold change above the top" do
      window = scrolled_to(25)
      changed = Window.fold_at(window, 10)
      jumped = %{changed | viewport: Viewport.put_top(changed.viewport, 3)}

      assert scroll_seq_after(changed, jumped) == scroll_seq_after(changed, changed) + 1
    end

    test "a top line that a closing fold hides becomes the fold's first line" do
      window = scrolled_to(15)
      window = %{window | viewport: Viewport.put_top_visual(window.viewport, 15, 2, 4)}
      window = Window.fold_at(window, 10)

      assert top_line(window) == 10
      assert window.viewport.visual_row_offset == 0
    end

    test "a fold change that changes nothing returns the same window" do
      window = scrolled_to(25, [10])

      assert Window.unfold_at(window, 2) === window
      assert Window.fold_at(window, 10) === window
      assert Window.fold_at(window, 25) === window
    end

    test "the stored cursor of a window leaves a line that a closing fold hides" do
      window = %{scrolled_to(0) | cursor: {15, 3}} |> Window.fold_at(10)

      assert window.cursor == {10, 3}
    end

    test "the stored cursor outside the fold stays, and the view does not follow it" do
      window = %{scrolled_to(25) | cursor: {0, 0}} |> Window.fold_at(10)

      assert window.cursor == {0, 0}
      assert top_line(window) == 25
    end
  end
end
