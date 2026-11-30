defmodule MingaEditor.Commands.SyntaxMotionTest do
  @moduledoc """
  Motions that ask the parser for syntax answers (`%`, `y%`, `d%`, structural navigation) on a registered buffer (#4552).

  The keys reach the real parser through the suite's shared storyboard parser, which `test/test_helper.exs` starts once before any async test.
  """

  use Minga.Test.EditorCase, async: true

  alias MingaEditor.HighlightSync
  alias MingaEditor.State.Registers
  alias MingaEditor.UI.Highlight

  # The shared parser runs priv/minga-parser; test/test_helper.exs excludes this tag when the binary is missing.
  @moduletag :parser_binary

  # Started once by test/test_helper.exs (`Minga.Test.Storyboard.Session.shared_parser_child_spec/0`).
  @shared_parser Minga.Test.Storyboard.Parser

  @source "defmodule Sample do\n  def first(a), do: a\n  def second, do: :ok\nend\n"

  describe "on a registered Elixir buffer" do
    test "% jumps from defmodule to its matching end" do
      ctx = open_file("sample.ex", @source)

      send_keys_sync(ctx, "%")

      assert buffer_cursor(ctx) == {3, 0}
      assert colored?(ctx)
    end

    test "y% yanks through the matching end and leaves the text unchanged" do
      ctx = open_file("sample.ex", @source)

      send_keys_sync(ctx, "y%")

      assert buffer_content(ctx) == @source

      assert Registers.get(editor_state(ctx).workspace.editing.reg, "") ==
               {String.trim_trailing(@source, "\n"), :charwise}

      assert colored?(ctx)
    end

    test "d% deletes through the matching delimiter and the edited buffer stays colored" do
      ctx = open_file("sample.ex", @source)
      start_relay(ctx)

      send_keys_sync(ctx, "j^f(d%")

      assert buffer_content(ctx) ==
               "defmodule Sample do\n  def first, do: a\n  def second, do: :ok\nend\n"

      assert colored?(ctx)
      wait_until(ctx, &settled_colors?(&1, ctx.buffer), message: "the edit was never parsed")
    end

    test "]n moves from a call's name to the next sibling node, its arguments" do
      ctx = open_file("sample.ex", @source)

      send_keys_sync(ctx, "j^]n")

      assert buffer_cursor(ctx) == {1, 6}
      assert colored?(ctx)
    end
  end

  defp open_file(name, content) do
    dir =
      Path.join(System.tmp_dir!(), "minga_syntax_motion_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, name)
    File.write!(path, content)

    ctx = start_editor(content, file_path: path, parser_manager: @shared_parser)

    # The buffer is registered before the first key, so a motion that answers nothing is a real miss, not a race.
    assert is_integer(Minga.Parser.Manager.buffer_id(ctx.buffer, @shared_parser))

    wait_until(ctx, &settled_colors?(&1, ctx.buffer),
      message: "the first parse never colored the buffer"
    )

    ctx
  end

  # The motion under test runs after the first colors; nothing reparses an unedited buffer, so the colors must hold.
  defp colored?(ctx),
    do: Highlight.has_line_spans?(HighlightSync.get_highlight(editor_state(ctx), ctx.buffer))

  defp settled_colors?(state, buffer) do
    highlight = HighlightSync.get_highlight(state, buffer)
    Highlight.has_line_spans?(highlight) and Highlight.parse_settled?(highlight)
  end

  # EditorCase buffers publish edits on a private events registry, which the shared parser never hears.
  defp start_relay(ctx) do
    start_supervised!(
      {Minga.Test.Storyboard.ParserRelay, registry: ctx.events_registry, parser: @shared_parser},
      id: {:parser_relay, make_ref()}
    )
  end
end
