defmodule Minga.Parser.LanguageAtTest do
  @moduledoc """
  Asks the real `minga-parser` binary for the language at a position while it holds several buffers (#4486).

  The parser keeps one highlighter for every buffer. Before #4486 the injection ranges of the last highlighted buffer
  answered `query_language_at` for every buffer, and a buffer highlighted without an injection query was sent the
  previous buffer's ranges. Each test drives one parser process over a Port and waits for the answer to its own
  query, which the parser sends after it has handled every earlier command.
  """

  # async: false: every test spawns the real minga-parser OS process through Port.open/2.
  use ExUnit.Case, async: false

  alias Minga.Language.Highlight.InjectionRange
  alias Minga.Parser.Protocol

  @moduletag :parser_binary
  @moduletag timeout: 60_000

  @parser_path Path.join(:code.priv_dir(:minga), "minga-parser")
  @answer_timeout 30_000

  # The code block is the only injected region: no heading or paragraph adds an inline region.
  @fenced_markdown "\n\n```elixir\nx = 1\n```\n"
  # Blank lines lie at the offsets of the code block above, so nothing is injected there.
  @plain_markdown "# B\n" <> String.duplicate("\n", 20) <> "End.\n"
  @json ~s({"key": "value", "other": [1, 2, 3]}\n)

  setup do
    unless File.exists?(@parser_path) do
      flunk("Parser binary not found at #{@parser_path}. Run: mix native.build.support")
    end

    {offset, _} = :binary.match(@fenced_markdown, "x = 1")
    %{offset: offset}
  end

  test "a markdown buffer does not report the code block of another markdown buffer", %{
    offset: offset
  } do
    with_parser(fn port ->
      open(port, 2, "markdown", @plain_markdown)
      open(port, 1, "markdown", @fenced_markdown)

      assert {"markdown", _events} = language_at(port, 2, offset)
      assert {"elixir", _events} = language_at(port, 1, offset)
    end)
  end

  test "a buffer of another language reports its own language and is not sent the other buffer's ranges",
       %{offset: offset} do
    with_parser(fn port ->
      open(port, 1, "markdown", @fenced_markdown)
      open(port, 2, "json", @json)

      assert {"json", events} = language_at(port, 2, offset)
      assert [%InjectionRange{language: "elixir"}] = sent_ranges(events, 1)
      assert sent_ranges(events, 2) == nil
    end)
  end

  test "an edit that removes a code block's language replaces the ranges the BEAM holds", %{
    offset: offset
  } do
    with_parser(fn port ->
      open(port, 1, "markdown", @fenced_markdown)
      {start_byte, len} = :binary.match(@fenced_markdown, "elixir")

      delta = %{
        start_byte: start_byte,
        old_end_byte: start_byte + len,
        new_end_byte: start_byte,
        start_position: {2, 3},
        old_end_position: {2, 3 + len},
        new_end_position: {2, 3},
        inserted_text: ""
      }

      send_commands(port, [Protocol.encode_edit_buffer(1, 2, [delta])])

      assert {"markdown", events} = language_at(port, 1, offset)
      assert sent_ranges(events, 1) == []
    end)
  end

  test "inside an Elixir doc string the language is the innermost one, and comment toggling reads the same ranges" do
    source = """
    defmodule Cart do
      @doc \"\"\"
      Sums the `items`.

      ```elixir
      Cart.total(cart)
      ```
      \"\"\"
      def total(cart), do: cart
    end
    """

    at = fn text -> source |> :binary.match(text) |> elem(0) end

    with_parser(fn port ->
      open(port, 1, "elixir", source)

      assert {"elixir", events} = language_at(port, 1, at.("Cart.total"))
      assert {"markdown_inline", _events} = language_at(port, 1, at.("Sums"))
      assert {"markdown", _events} = language_at(port, 1, at.("```elixir"))
      assert {"elixir", _events} = language_at(port, 1, at.("def total"))

      # The ranges are innermost first, so the first one that holds a position names its innermost language.
      ranges = sent_ranges(events, 1)

      token_for = fn
        :elixir -> "# "
        :markdown -> "<!-- "
        _other -> nil
      end

      prefix_at = fn offset ->
        Minga.Editing.Comment.comment_prefix_in(
          "# ",
          InjectionRange.language_at(ranges, offset),
          token_for
        )
      end

      assert prefix_at.(at.("Cart.total")) == "# "
      assert prefix_at.(at.("```elixir")) == "<!-- "
    end)
  end

  # ── Port traffic ──

  # Kills and reaps the parser on every path, so no OS process outlives its test.
  defp with_parser(fun) do
    port = Port.open({:spawn_executable, @parser_path}, [:binary, :exit_status, {:packet, 4}])
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    on_exit(fn -> kill(os_pid) end)

    try do
      fun.(port)
    after
      stop(port)
    end
  end

  # A parser that already exited has closed its Port and has no OS pid left to kill.
  defp stop(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} ->
        kill(os_pid)
        await_exit(port)

      nil ->
        :ok
    end
  end

  defp await_exit(port) do
    receive do
      {^port, {:exit_status, _status}} -> :ok
    after
      @answer_timeout -> flunk("the parser process did not exit")
    end
  end

  defp kill(os_pid),
    do: System.cmd("kill", ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)

  defp open(port, buffer, language, source) do
    send_commands(port, [
      Protocol.encode_set_language(buffer, language),
      Protocol.encode_parse_buffer(buffer, 1, source)
    ])
  end

  # One packet per command, as the editor sends them.
  defp send_commands(port, commands), do: Enum.each(commands, &Port.command(port, &1))

  # Returns the answer and every event the parser sent before it, in order.
  defp language_at(port, buffer, offset) do
    request_id = System.unique_integer([:positive])
    send_commands(port, [Protocol.encode_query_language_at(buffer, request_id, offset)])
    await_language(port, request_id, System.monotonic_time(:millisecond) + @answer_timeout, [])
  end

  defp await_language(port, request_id, deadline, events) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        case Protocol.decode_event(data) do
          {:ok, {:language_at_response, ^request_id, name}} -> {name, Enum.reverse(events)}
          {:ok, event} -> await_language(port, request_id, deadline, [event | events])
          other -> await_language(port, request_id, deadline, [{:undecoded, other} | events])
        end

      {^port, {:exit_status, status}} ->
        flunk("the parser exited with status #{status}: #{inspect(Enum.reverse(events))}")
    after
      remaining -> flunk("the parser did not answer: #{inspect(Enum.reverse(events))}")
    end
  end

  # The ranges of the last injection_ranges event for a buffer, or nil when none was sent.
  defp sent_ranges(events, buffer) do
    Enum.reduce(events, nil, fn
      {:injection_ranges, ^buffer, ranges}, _last -> ranges
      _event, last -> last
    end)
  end
end
