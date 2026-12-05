defmodule MingaEditor.SharedSplitCursorTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Test.HeadlessPort
  alias MingaEditor.Renderer.TextPresentations

  @content "first line\nbefore anchor\nanchor distinct\nafter anchor\nlast line"

  test "line edits in one split leave the other split on its own text and column" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "jj07l:vsplit<CR>")
    assert buffer_cursor(ctx) == {2, 7}

    send_keys_sync(ctx, "ggiinserted<CR><Esc>")
    assert buffer_cursor(ctx) == {1, 0}

    send_keys_sync(ctx, "<Space>wl")
    assert cursor_text(ctx) == {"anchor distinct", 7}

    send_keys_sync(ctx, "<Space>whggdd<Space>wl")
    assert cursor_text(ctx) == {"anchor distinct", 7}
    assert buffer_content(ctx) == @content
  end

  test "a queued focus change uses the edited text before the buffer event reaches the editor" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "jj07l:vsplit<CR>gg")

    # Queue the delete, the focus change, a replacement at the restored cursor, and a
    # switch back before the editor can receive the delete's buffer-change event.
    queue_keys(ctx, ~c"dd wlrD wh")

    assert buffer_content(ctx) == "before anchor\nanchor Distinct\nafter anchor\nlast line"

    send_keys_sync(ctx, "<Space>wl")
    assert cursor_text(ctx) == {"anchor Distinct", 7}
  end

  test "whole-line insertion preserves the parked line, unlike splitting it with Enter" do
    for {edit, inserted, expected} <- [
          {"O<Esc>", "", {"anchor distinct", 7}},
          {"kyyjP", "before anchor", {"anchor distinct", 7}},
          {"0i<CR><Esc>", "", {"", 0}}
        ] do
      ctx = start_editor(@content)
      send_keys_sync(ctx, "jj07l:vsplit<CR>#{edit}<Space>wl")

      assert buffer_content(ctx) ==
               String.replace(@content, "\nanchor distinct", "\n#{inserted}\nanchor distinct")

      assert cursor_text(ctx) == expected, "after #{edit}"
    end
  end

  test "undoing and redoing large line edits preserves a parked line with a shared UTF-8 prefix" do
    removed = String.duplicate("    é" <> String.duplicate("x", 8_192) <> "\n", 32)
    remaining = "    èanchor distinct\nafter anchor\nlast line"
    ctx = start_editor(removed <> remaining, rendering: :disabled)
    send_keys_sync(ctx, "33G06l:vsplit<CR>gg32dd<Space>wl")
    assert buffer_content(ctx) == remaining
    assert cursor_text(ctx) == {"    èanchor distinct", 7}

    send_keys_sync(ctx, "<Space>wh")
    queue_keys(ctx, ~c"u wl")
    assert buffer_content(ctx) == removed <> remaining
    assert cursor_text(ctx) == {"    èanchor distinct", 7}

    send_keys_sync(ctx, "<Space>wh<C-r><Space>wl")
    assert buffer_content(ctx) == remaining
    assert cursor_text(ctx) == {"    èanchor distinct", 7}
  end

  for {wrap?, route} <- [
        {false, :wheel},
        {true, :wheel},
        {false, :thumb_line},
        {true, :thumb_rank}
      ] do
    test "#{route} in an inactive #{if wrap?, do: "wrapped", else: "unwrapped"} split retains its view on focus" do
      wrap? = unquote(wrap?)
      route = unquote(route)

      content =
        Enum.map_join(1..120, "\n", fn line ->
          "line #{line} " <> String.duplicate("word ", 18)
        end)

      ctx = start_editor(content, width: 80, height: 24)
      assert {:ok, ^wrap?} = Minga.Buffer.set_option(ctx.buffer, :wrap, wrap?)

      state = send_keys_sync(ctx, "10G:vsplit<CR>70G")
      active = state.workspace.windows.active
      [target] = Map.keys(state.workspace.windows.map) -- [active]
      assert buffer_cursor(ctx) == {69, 0}
      sibling_anchor = displayed_anchor(ctx, active)

      scroll_inactive_split(ctx, state, target, route, wrap?)
      scrolled = displayed_anchor(ctx, target)
      assert elem(scrolled, 0) > 9
      assert buffer_cursor(ctx) == {69, 0}
      assert displayed_anchor(ctx, active) == sibling_anchor

      send_keys_sync(ctx, "<Space>wl")
      assert buffer_cursor(ctx) == {9, 0}
      assert displayed_anchor(ctx, target) == scrolled

      send_keys_sync(ctx, "l")
      assert buffer_cursor(ctx) == {9, 1}
      assert elem(displayed_anchor(ctx, target), 0) <= 9
    end
  end

  defp scroll_inactive_split(ctx, _state, target, :wheel, wrap?) do
    rows = if wrap?, do: 100, else: 40
    send(ctx.editor, {:minga_input, {:scroll_batch, target, rows, :down}})
    send_keys_sync(ctx, "")
  end

  defp scroll_inactive_split(ctx, state, target, :thumb_line, _wrap?) do
    generation = state.workspace.windows.map[target].accessibility_generation
    send_gui_action(ctx, {:scroll_to_line, target, generation, 40})
  end

  defp scroll_inactive_split(ctx, state, target, :thumb_rank, _wrap?) do
    %{text_presentation_id: presentation} = HeadlessPort.window(ctx.port, target)

    # Headless commits geometry without a native frame acknowledgement. Admit the
    # real rendered presentation as the native acknowledgement would.
    :sys.replace_state(state.render.renderer, fn renderer ->
      rendered = renderer.resident_windows[target].render_cache.text_presentation
      assert rendered.presentation_id == presentation
      leases = TextPresentations.acknowledge(renderer.text_presentations, [rendered])
      %{renderer | text_presentations: leases}
    end)

    send(ctx.editor, {:minga_input, {:text_presentation_state, target, presentation, :active}})
    send_gui_action(ctx, {:scroll_to_visual_rank, target, presentation, 100})
  end

  defp displayed_anchor(ctx, target) do
    %{geometry: %{viewport: %{top: top, visual_row_offset: offset}}} =
      HeadlessPort.window(ctx.port, target)

    {top, offset}
  end

  defp queue_keys(ctx, keys) do
    :ok = :sys.suspend(ctx.editor)

    try do
      for key <- keys, do: send(ctx.editor, {:minga_input, {:key_press, key, 0}})
    after
      :ok = :sys.resume(ctx.editor)
    end

    send_keys_sync(ctx, "")
  end

  defp cursor_text(ctx) do
    {line, col} = buffer_cursor(ctx)
    {Enum.at(String.split(buffer_content(ctx), "\n"), line), col}
  end
end
