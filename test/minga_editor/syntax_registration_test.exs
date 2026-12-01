defmodule MingaEditor.SyntaxRegistrationTest do
  @moduledoc """
  When the Editor registers a buffer with the parser, and that every registration ends colored (#4552).

  A buffer is registered on file events only: opening it, changing its file type, reloading its queries. Every registration installs a fresh highlight and the parser manager reparses the buffer to fill it. Activation, a frontend connecting and motions never register a buffer that already has a highlight.

  The parser is the suite's shared storyboard parser, which `test/test_helper.exs` starts once before any async test.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer.Syntax
  alias Minga.Core.Decorations
  alias Minga.Test.HeadlessPort
  alias Minga.Session.BufferEntry
  alias Minga.Session.Pane
  alias Minga.Session.Snapshot
  alias MingaEditor.GenerationSupervisor
  alias MingaEditor.Handlers.SessionRestore
  alias MingaEditor.HighlightSync
  alias MingaEditor.UI.Highlight

  # The shared parser runs priv/minga-parser; test/test_helper.exs excludes this tag when the binary is missing.
  @moduletag :parser_binary

  # Started once by test/test_helper.exs (`Minga.Test.Storyboard.Session.shared_parser_child_spec/0`).
  @shared_parser Minga.Test.Storyboard.Parser

  @source "defmodule Sample do\n  def first(a), do: a\nend\n"

  describe "a file event registers the buffer again and it ends colored" do
    test "a second setup of the open buffer" do
      ctx = open_file("sample.ex", @source)

      send(ctx.editor, :setup_highlight)

      await_colors(ctx)
    end

    test ":reload-highlights" do
      ctx = open_file("sample.ex", @source)

      send_ex_sync(ctx, "reload-highlights")

      await_colors(ctx)
    end

    test ":setf text leaves the buffer plain and unregistered, and :setf elixir colors it again" do
      ctx = open_file("sample.ex", @source)

      send_ex_sync(ctx, "setf text")

      refute Highlight.has_line_spans?(highlight(ctx))
      assert Minga.Parser.Manager.buffer_id(ctx.buffer, @shared_parser) == nil

      send_ex_sync(ctx, "setf elixir")

      assert is_integer(Minga.Parser.Manager.buffer_id(ctx.buffer, @shared_parser))
      await_colors(ctx)
    end
  end

  describe "a file type with no grammar" do
    test ":setf text drops the buffer's fold ranges and its tree-sitter conceals" do
      ctx = open_file("sample.ex", @source)

      wait_until(ctx, &(fold_ranges(&1, ctx.buffer) != []),
        message: "the parse never reported folds"
      )

      # No bundled query conceals, so the buffer takes them from a newer parse of the same text, as the parser sends it.
      {generation, version, sequence} = Syntax.parse(Minga.Buffer.syntax(ctx.buffer))
      parse = {generation, version + 1, sequence}
      lines = List.to_tuple(List.duplicate("", Minga.Buffer.line_count(ctx.buffer)))
      :ok = Minga.Buffer.deliver_syntax(ctx.buffer, {:result, parse, {:line_spans, lines}})

      :ok =
        Minga.Buffer.deliver_syntax(
          ctx.buffer,
          {:result, parse, {:conceals, [%{start_byte: 0, end_byte: 9, replacement: ""}]}}
        )

      assert Decorations.has_conceal_ranges?(Minga.Buffer.decorations(ctx.buffer))

      send_ex_sync(ctx, "setf text")

      # The parser tells the buffer it is unregistered; the buffer takes its conceals off.
      unconcealed? = fn _state ->
        not Decorations.has_conceal_ranges?(Minga.Buffer.decorations(ctx.buffer))
      end

      wait_until(ctx, unconcealed?, message: "the buffer kept its tree-sitter conceals")

      assert fold_ranges(editor_state(ctx), ctx.buffer) == []
    end
  end

  describe "fold ranges come from the buffer" do
    test "a new split shows the buffer's fold ranges at once, without waiting for a parse" do
      ctx = open_file("sample.ex", @source)

      state =
        wait_until(ctx, &(fold_ranges(&1, ctx.buffer) != []),
          message: "the parse never reported folds"
        )

      ranges = fold_ranges(state, ctx.buffer)

      send_ex_sync(ctx, "vsplit")
      state = editor_state(ctx)

      showing =
        for {_id, %MingaEditor.Window{content: {:buffer, buffer}} = window} <-
              state.workspace.windows.map,
            buffer == ctx.buffer,
            do: HighlightSync.fold_ranges(state, window)

      assert showing == [ranges, ranges]
    end

    test ":reload-highlights reparses the same text and keeps a closed fold closed" do
      ctx = open_file("sample.ex", @source)

      wait_until(ctx, &(fold_ranges(&1, ctx.buffer) != []),
        message: "the parse never reported folds"
      )

      send_keys_sync(ctx, "gg")
      send_keys_sync(ctx, "zc")
      [closed] = closed_folds(ctx)

      send_ex_sync(ctx, "reload-highlights")
      await_colors(ctx)

      wait_until(ctx, fn state -> closed_folds(state) == [closed] end,
        message: "the reparse did not close the fold again"
      )
    end

    test "a file type change never shows a fold range of the old language" do
      ctx = open_file("sample.ex", @source)

      wait_until(ctx, &(fold_ranges(&1, ctx.buffer) != []),
        message: "the parse never reported folds"
      )

      old_generation = Syntax.parser_generation(Minga.Buffer.syntax(ctx.buffer))

      send_ex_sync(ctx, "setf ruby")
      copy = Highlight.syntax(highlight(ctx))

      # The copy is empty until the new registration's first parse publishes; any ranges it has are that parse's.
      refute Syntax.parser_generation(copy) == old_generation
    end
  end

  describe "tree-sitter conceals" do
    test "conceals the buffer places draw a frame, and show at the characters they name" do
      ctx = open_file("sample.ex", @source)

      # A newer parse of the same text, as the parser sends it; no bundled query conceals. Its line spans draw a frame
      # first, which this waits out, so the next frame is the conceals' own.
      {generation, version, sequence} = Syntax.parse(Minga.Buffer.syntax(ctx.buffer))
      parse = {generation, version + 1, sequence}
      lines = List.to_tuple(List.duplicate("", Minga.Buffer.line_count(ctx.buffer)))
      ref = HeadlessPort.prepare_await(ctx.port)
      :ok = Minga.Buffer.deliver_syntax(ctx.buffer, {:result, parse, {:line_spans, lines}})
      {:ok, _frame} = HeadlessPort.collect_frame(ref, 5_000)

      # "first" on line 1, away from the cursor, shows as "F".
      first = byte_size("defmodule Sample do\n  def ")
      conceal = %{start_byte: first, end_byte: first + byte_size("first"), replacement: "F"}
      ref = HeadlessPort.prepare_await(ctx.port)
      :ok = Minga.Buffer.deliver_syntax(ctx.buffer, {:result, parse, {:conceals, [conceal]}})
      assert {:ok, _frame} = HeadlessPort.collect_frame(ref, 5_000)

      # A frame for a decoration change alone does not recompose the retained rows yet, before or after #4568, so
      # the next input's frame is the one that shows the conceal.
      send_key_sync(ctx, 0)
      rows = Enum.map(0..(ctx.height - 1), &screen_row(ctx, &1))
      assert Enum.any?(rows, &(&1 =~ "def F(a)")), Enum.join(rows, "\n")
    end
  end

  describe "registrations counted at the parser manager" do
    test "an open registers once; a frontend connecting again, a queued ensure or a motion registers nothing" do
      manager = start_counting_manager()
      ctx = open_file("sample.ex", @source, parser_manager: manager)

      assert registrations(ctx, manager) == 1

      send(ctx.editor, {:minga_input, {:ready, ctx.width, ctx.height}})

      # A GUI Editor defers activation and connection to this message; two queued ones register nothing more.
      send(ctx.editor, {:ensure_highlight, ctx.buffer})
      send(ctx.editor, {:ensure_highlight, ctx.buffer})
      send_keys_sync(ctx, "%")
      send_keys_sync(ctx, "y%")

      assert registrations(ctx, manager) == 1
      assert Highlight.has_line_spans?(highlight(ctx))
    end
  end

  describe "a buffer whose language has no grammar" do
    test "% and ]n do nothing and log nothing new" do
      ctx = open_file("notes.txt", "(a)\n  b\n")
      messages = message_store_entries(ctx)

      send_keys_sync(ctx, "%")
      assert buffer_cursor(ctx) == {0, 0}
      send_keys_sync(ctx, "]n")
      assert buffer_cursor(ctx) == {0, 0}

      assert message_store_entries(ctx) == messages
      assert notice_message(ctx) == nil
      assert Minga.Parser.Manager.buffer_id(ctx.buffer, @shared_parser) == nil
    end
  end

  describe "an Editor that crashes and restarts" do
    test "colors its shown buffer again without user action" do
      ctx = open_file("sample.ex", @source)
      old_editor = ctx.editor
      ref = Process.monitor(old_editor)

      Process.exit(old_editor, :kill)
      assert_receive {:DOWN, ^ref, :process, ^old_editor, :killed}

      editor = await_restarted_editor(ctx.generation, old_editor)
      restarted = %{ctx | editor: editor}

      # The frontend replays its ready event to the restarted Editor, as `MingaEditor.Frontend.Manager` does.
      send(editor, {:minga_input, {:ready, ctx.width, ctx.height}})

      await_colors(restarted)

      wait_until(restarted, &(fold_ranges(&1, ctx.buffer) != []),
        message: "the restarted Editor never got the buffer's fold ranges back"
      )
    end
  end

  describe "a GUI Editor that crashes and restores a split" do
    test "colors both shown buffers again, registering each once" do
      manager = start_counting_manager()

      # A non-headless backend defers every ensure, as a GUI Editor does; it renders through no Renderer.Server here.
      ctx =
        open_file("first.ex", @source,
          parser_manager: manager,
          backend: :tui,
          rendering: :disabled
        )

      second_path = Path.join(Path.dirname(Minga.Buffer.file_path(ctx.buffer)), "second.ex")
      File.write!(second_path, "defmodule Second do\n  def second, do: :ok\nend\n")

      old_editor = ctx.editor
      ref = Process.monitor(old_editor)
      Process.exit(old_editor, :kill)
      assert_receive {:DOWN, ^ref, :process, ^old_editor, :killed}

      editor = await_restarted_editor(ctx.generation, old_editor)
      restarted = %{ctx | editor: editor}
      before = registrations(restarted, manager)

      send(editor, {:minga_input, {:ready, ctx.width, ctx.height}})

      # The recovered session rebuilds the split the Editor had, as `MingaEditor.Session.Recovery` does on the
      # Editor process. Its two buffers' ensures are deferred and queued together.
      :sys.replace_state(
        editor,
        &SessionRestore.apply_session_snapshot(&1, split_session(ctx, second_path))
      )

      state =
        wait_until(restarted, &shown_buffers_colored?/1,
          message: "a shown buffer never ended colored"
        )

      assert [_, _] = shown = shown_buffers(state)
      on_exit(fn -> Enum.each(shown -- [ctx.buffer], &stop_buffer/1) end)

      # One registration for each shown buffer: the first at ready, the second when the restore shows it.
      assert registrations(restarted, manager) - before == 2
    end
  end

  defp split_session(ctx, second_path) do
    first_path = Minga.Buffer.file_path(ctx.buffer)

    %Snapshot{
      version: 1,
      buffers: [%BufferEntry{file: first_path}, %BufferEntry{file: second_path}],
      active_file: first_path,
      layout:
        {:split, :vertical, {:pane, %Pane{file: first_path}}, {:pane, %Pane{file: second_path}},
         40},
      active_pane: 0
    }
  end

  defp shown_buffers(state) do
    state.workspace.windows.map
    |> Enum.flat_map(fn
      {_id, %MingaEditor.Window{content: {:buffer, buffer}}} -> [buffer]
      _other -> []
    end)
    |> Enum.uniq()
  end

  defp shown_buffers_colored?(state) do
    case shown_buffers(state) do
      [_, _] = shown -> Enum.all?(shown, &settled_colors?(state, &1))
      _other -> false
    end
  end

  defp settled_colors?(state, buffer) do
    highlight = HighlightSync.get_highlight(state, buffer)
    Highlight.has_line_spans?(highlight) and Highlight.parse_settled?(highlight)
  end

  defp fold_ranges(state, buffer), do: HighlightSync.parser_fold_ranges(state, buffer)

  defp closed_folds(%{editor: _} = ctx), do: closed_folds(editor_state(ctx))

  defp closed_folds(state) do
    window = MingaEditor.State.Windows.active_struct(state.workspace.windows)
    Enum.map(MingaEditor.FoldMap.folds(window.fold_map), &{&1.start_line, &1.end_line})
  end

  defp stop_buffer(pid) do
    GenServer.stop(pid, :normal)
  catch
    :exit, _reason -> :ok
  end

  defp open_file(name, content, opts \\ []) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "minga_syntax_registration_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, name)
    File.write!(path, content)

    manager = Keyword.get(opts, :parser_manager, @shared_parser)

    editor_opts =
      [file_path: path, parser_manager: manager] ++ Keyword.take(opts, [:backend, :rendering])

    ctx = start_editor(content, editor_opts)

    if Path.extname(name) == ".ex", do: await_colors(ctx)
    ctx
  end

  defp highlight(ctx), do: HighlightSync.get_highlight(editor_state(ctx), ctx.buffer)

  defp await_colors(ctx) do
    wait_until(
      ctx,
      fn state ->
        highlight = HighlightSync.get_highlight(state, ctx.buffer)
        Highlight.has_line_spans?(highlight) and Highlight.parse_settled?(highlight)
      end,
      message: "the buffer never ended colored"
    )
  end

  # A parser worker in front of the shared pool's one worker that counts registrations. Calls are forwarded with the
  # caller's `from`, so the shared worker answers the caller directly, and every other message is forwarded unchanged.
  defp start_counting_manager do
    [shared] = Minga.Parser.Pool.worker_pids(@shared_parser)
    test = self()

    pid =
      spawn_link(fn ->
        send(test, {:counting_manager_ready, self()})
        count_registrations(shared, 0)
      end)

    assert_receive {:counting_manager_ready, ^pid}
    pid
  end

  defp count_registrations(shared, count) do
    receive do
      {:"$gen_call", from, :registrations} ->
        GenServer.reply(from, count)
        count_registrations(shared, count)

      {:"$gen_call", _from, {:register_buffer_correlated, _buffer, _config, _label}} = call ->
        send(shared, call)
        count_registrations(shared, count + 1)

      message ->
        send(shared, message)
        count_registrations(shared, count)
    end
  end

  # The Editor's calls reach the counter before the Editor answers the barrier.
  defp registrations(ctx, manager) do
    _ = editor_state(ctx)
    GenServer.call(manager, :registrations)
  end

  defp await_restarted_editor(generation, old_editor) do
    case GenerationSupervisor.editor_owner(generation) do
      {:ok, editor} when editor != old_editor ->
        editor

      _restarting ->
        receive do
        after
          10 -> await_restarted_editor(generation, old_editor)
        end
    end
  end
end
