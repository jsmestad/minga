defmodule MingaEditor.Commands.TextobjectMotionTest do
  @moduledoc """
  Wiring of the structural motions and the document symbol picker to the parser's on-request answers (#4477).

  The keys reach the real parser through the suite's shared storyboard parser, which `test/test_helper.exs` starts once
  before any async test, so these tests run concurrently without spawning a parser of their own.
  """

  use Minga.Test.EditorCase, async: true

  # The shared parser runs priv/minga-parser; test/test_helper.exs excludes this tag when the binary is missing.
  @moduletag :parser_binary

  # Started once by test/test_helper.exs (`Minga.Test.Storyboard.Session.shared_parser_child_spec/0`).
  @shared_parser Minga.Test.Storyboard.Parser

  @source """
  defmodule Sample do
    def first(a, b) do
      a + b
    end

    def second, do: :ok

    defmodule Inner do
      def third, do: :ok
    end
  end
  """

  # Elixir's text-object query has no `parameter.around` captures, so `]a` is checked in TypeScript.
  @typescript """
  class Foo {
    bar(a: number, b: string) {
      return a;
    }
  }
  """

  describe "structural motions" do
    test "]f and [f move to the next and previous function start without wrapping" do
      ctx = open_file("sample.ex", @source)

      send_keys_sync(ctx, "]f")
      assert buffer_cursor(ctx) == {1, 2}
      send_keys_sync(ctx, "]f")
      assert buffer_cursor(ctx) == {5, 2}
      send_keys_sync(ctx, "[f")
      assert buffer_cursor(ctx) == {1, 2}

      # Past the last function the motion stays put, with no message.
      send_keys_sync(ctx, "G]f")
      assert buffer_cursor(ctx) == {11, 0}
      assert notice_message(ctx) == nil
    end

    test "]t and [t move between modules, ]a and [a between parameters" do
      ctx = open_file("sample.ex", @source)
      send_keys_sync(ctx, "]t")
      assert buffer_cursor(ctx) == {7, 2}
      send_keys_sync(ctx, "]t")
      assert buffer_cursor(ctx) == {7, 2}
      send_keys_sync(ctx, "[t")
      assert buffer_cursor(ctx) == {0, 0}

      ctx = open_file("sample.ts", @typescript)
      send_keys_sync(ctx, "]a")
      assert buffer_cursor(ctx) == {1, 6}
      # TypeScript's `parameter.around` of a later parameter starts at the comma before it.
      send_keys_sync(ctx, "]a")
      assert buffer_cursor(ctx) == {1, 15}
      send_keys_sync(ctx, "]a")
      assert buffer_cursor(ctx) == {1, 17}
      send_keys_sync(ctx, "[a")
      assert buffer_cursor(ctx) == {1, 15}
    end

    test "a count before a structural motion moves once, as before" do
      ctx = open_file("sample.ex", @source)
      send_keys_sync(ctx, "3]f")
      assert buffer_cursor(ctx) == {1, 2}

      ctx = open_file("sample.ts", @typescript)
      send_keys_sync(ctx, "3]a")
      assert buffer_cursor(ctx) == {1, 6}
    end

    test "a motion pressed straight after typing lands on the definition just typed" do
      ctx = open_file("sample.ex", @source)

      # No wait between the edit and the motion: the request reaches the parser after the parse that has the edit.
      send_keys_sync(ctx, "3jodef zero, do: 0<Esc>k]f")

      line = ctx |> buffer_content() |> String.split("\n") |> Enum.at(4)
      assert line =~ "def zero, do: 0"
      assert buffer_cursor(ctx) == {4, byte_size(line) - byte_size(String.trim_leading(line))}
    end
  end

  describe "document symbol picker" do
    test "SPC s i opens the picker on the buffer's symbols" do
      ctx = open_file("sample.ex", @source)

      send_keys_sync(ctx, "<SPC>si")

      assert picker_open?(ctx)
      labels = Enum.map(picker_state(ctx).items, & &1.label)

      for name <- ["Sample", "first", "second", "Inner", "third"] do
        assert Enum.any?(labels, &String.ends_with?(&1, " " <> name)),
               "no #{name} in #{inspect(labels)}"
      end
    end

    test "SPC s i opens no picker and shows no notice for a buffer without symbols" do
      ctx = start_editor("plain words\n", parser_manager: @shared_parser)

      send_keys_sync(ctx, "<SPC>si")

      refute picker_open?(ctx)
      assert notice_message(ctx) == nil
    end
  end

  defp open_file(name, content) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "minga_textobject_motion_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, name)
    File.write!(path, content)

    ctx = start_editor(content, file_path: path, parser_manager: @shared_parser)

    # The buffer is registered before the first key, so a motion that answers nothing is a real miss, not a race.
    assert is_integer(Minga.Parser.Manager.buffer_id(ctx.buffer, @shared_parser))
    ctx
  end
end
