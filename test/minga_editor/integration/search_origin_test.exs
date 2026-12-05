defmodule MingaEditor.Integration.SearchOriginTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer

  @tag :tmp_dir
  test "failed confirmation and cancellation restore the active pane's origin; a match commits",
       %{
         tmp_dir: dir
       } do
    path = Path.join(dir, "search.txt")
    File.write!(path, "éclair\nmatching prefix")
    ctx = start_editor("first\nlast", width: 120, height: 40)
    send_keys_sync(ctx, "G0")
    origin_pane = active_window_id(ctx)
    send_keys_sync(ctx, "<Space>wv<Space>wl")
    search_pane = active_window_id(ctx)
    refute search_pane == origin_pane
    send_keys_sync(ctx, ":e #{path}<CR>")
    search_buffer = active_window_buffer(ctx)
    assert active_window_id(ctx) == search_pane
    refute search_buffer == ctx.buffer

    for {query, finish, expected_cursor} <- [
          {"/matchingZ", "<CR>", {0, 2}},
          {"/matchingZ", "<Esc>", {0, 2}},
          {"/matching", "<CR>", {1, 0}}
        ] do
      send_keys_sync(ctx, "gg0l" <> query)
      focus(ctx, search_pane)
      assert editor_mode(ctx) == :search
      assert Buffer.cursor(search_buffer) == {1, 0}
      send_keys_sync(ctx, finish)
      assert Buffer.cursor(search_buffer) == expected_cursor
      assert editor_mode(ctx) == :normal
      assert active_window_buffer(ctx) == search_buffer
      assert active_window_id(ctx) == search_pane
      assert Buffer.cursor(ctx.buffer) == {1, 0}
    end

    send_keys_sync(ctx, "dd")
    assert Buffer.content(search_buffer) == "éclair"
    assert buffer_content(ctx) == "first\nlast"
  end

  for ownership <- [:same_buffer, :different_buffer] do
    @tag :tmp_dir
    test "switching panes during search cancels its preview (#{ownership})", %{tmp_dir: dir} do
      content = "éclair\nmatching prefix\nother"
      ctx = start_editor(content, width: 120, height: 40)
      send_keys_sync(ctx, "G02l")
      destination = active_window_id(ctx)
      send_keys_sync(ctx, "<Space>wv<Space>wl")
      source = active_window_id(ctx)
      refute destination == source

      if unquote(ownership) == :different_buffer do
        path = Path.join(dir, "search.txt")
        File.write!(path, content)
        send_keys_sync(ctx, ":e #{path}<CR>")
      end

      source_buffer = active_window_buffer(ctx)
      send_keys_sync(ctx, "gg0l/matchingZ")
      assert editor_mode(ctx) == :search
      assert Buffer.cursor(source_buffer) == {1, 0}

      focus(ctx, destination)
      assert active_window_id(ctx) == destination
      assert active_window_buffer(ctx) == ctx.buffer
      assert editor_mode(ctx) == :normal
      assert buffer_cursor(ctx) == {2, 2}

      if unquote(ownership) == :different_buffer do
        assert Buffer.cursor(source_buffer) == {0, 2}
      end

      send_keys_sync(ctx, "<CR>x")
      assert buffer_content(ctx) == "éclair\nmatching prefix\noter"

      focus(ctx, source)
      assert active_window_id(ctx) == source
      assert active_window_buffer(ctx) == source_buffer
      assert Buffer.cursor(source_buffer) == {0, 2}

      send_keys_sync(ctx, "i")
      focus(ctx, destination)
      assert editor_mode(ctx) == :insert
      send_keys_sync(ctx, "<Esc>")
    end
  end

  defp focus(ctx, id) do
    pane = editor_state(ctx).workspace.windows.map[id]
    send_gui_action(ctx, {:focus_window, id, pane.accessibility_generation})
  end
end
