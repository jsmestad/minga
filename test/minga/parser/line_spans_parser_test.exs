defmodule Minga.Parser.LineSpansParserTest do
  @moduledoc """
  The real `minga-parser` binary sends every highlight twice: as `highlight_spans` and, right after, as `highlight_line_spans` (#4475).

  This is where the parser's line counting meets `Minga.Buffer.Document`'s, and where the two messages of one parse are compared byte for byte after decoding: expanding the line records with the parsed text must give exactly the absolute spans, after a cold parse and after an edit.
  """

  # async: false: every test spawns the real minga-parser OS process through Port.open/2.
  use ExUnit.Case, async: false

  alias Minga.Buffer.Document
  alias Minga.Language.Highlight.LineSpans
  alias Minga.Parser.Protocol

  @moduletag :parser_binary
  @moduletag timeout: 60_000

  @parser_path Path.join(:code.priv_dir(:minga), "minga-parser")
  @answer_timeout 30_000

  @elixir ~S'''
  defmodule Demo do
    @moduledoc """
    A heredoc that spans
    several lines.
    """

    def run(x) do
      # a comment
      "a string #{x}"
    end
  end
  '''

  @markdown "# Title\n\nSome *text*.\n\n```elixir\ndefmodule Fenced do\n  def go, do: :ok\nend\n```\n\nEnd.\n"

  setup do
    unless File.exists?(@parser_path) do
      flunk("Parser binary not found at #{@parser_path}. Run: mix native.build.support")
    end

    :ok
  end

  test "an Elixir buffer's line spans expand to its spans, cold and after an edit that adds a line" do
    with_parser(fn port ->
      assert {spans, lines} = parse(port, 1, "elixir", @elixir)
      assert Enum.any?(spans, &multi_line?(&1, @elixir))
      assert LineSpans.expand(lines, @elixir) == {:ok, spans}

      {edited, delta} = replace(@elixir, "A heredoc", "One\nheredoc")
      assert {edited_spans, edited_lines} = edit(port, 1, 2, delta)
      assert tuple_size(edited_lines) == tuple_size(lines) + 1
      assert LineSpans.expand(edited_lines, edited) == {:ok, edited_spans}
    end)
  end

  test "a Markdown buffer with a fenced block expands to its spans, injected layers included" do
    with_parser(fn port ->
      assert {spans, lines} = parse(port, 1, "markdown", @markdown)
      assert Enum.any?(spans, &(&1.layer > 0))
      assert LineSpans.expand(lines, @markdown) == {:ok, spans}

      {edited, delta} = replace(@markdown, ":ok", ":done")
      assert {edited_spans, edited_lines} = edit(port, 1, 2, delta)
      assert LineSpans.expand(edited_lines, edited) == {:ok, edited_spans}
    end)
  end

  test "the parser counts lines as Document does" do
    with_parser(fn port ->
      for {text, buffer} <- Enum.with_index(["", "a", "a\n", "\n\n", "a\r\nb", "a\r\nb\r\n"], 10) do
        assert {spans, lines} = parse(port, buffer, "elixir", text)
        assert tuple_size(lines) == Document.line_count(Document.new(text)), inspect(text)
        assert LineSpans.expand(lines, text) == {:ok, spans}, inspect(text)
      end
    end)
  end

  # ── Port traffic ──

  defp multi_line?(span, text),
    do: binary_part(text, span.start_byte, span.end_byte - span.start_byte) =~ "\n"

  # The text with the first `old` replaced by `new`, and the edit delta the editor sends for it.
  defp replace(text, old, new) do
    {start, len} = :binary.match(text, old)
    before = binary_part(text, 0, start)
    edited = before <> new <> binary_part(text, start + len, byte_size(text) - start - len)

    delta = %{
      start_byte: start,
      old_end_byte: start + len,
      new_end_byte: start + byte_size(new),
      start_position: point(before),
      old_end_position: point(before <> old),
      new_end_position: point(before <> new),
      inserted_text: new
    }

    {edited, delta}
  end

  defp point(prefix) do
    [last | earlier] = prefix |> :binary.split("\n", [:global]) |> Enum.reverse()
    {length(earlier), byte_size(last)}
  end

  defp parse(port, buffer, language, text) do
    send_commands(port, [
      Protocol.encode_set_language(buffer, language),
      Protocol.encode_parse_buffer(buffer, 1, text)
    ])

    await_parse(port, buffer, 1)
  end

  defp edit(port, buffer, version, delta) do
    send_commands(port, [Protocol.encode_edit_buffer(buffer, version, [delta])])
    await_parse(port, buffer, version)
  end

  # One packet per command, as the editor sends them.
  defp send_commands(port, commands), do: Enum.each(commands, &Port.command(port, &1))

  # The spans and line spans of one parse, checked to arrive back to back, then everything up to its parse_complete.
  defp await_parse(port, buffer, version) do
    deadline = System.monotonic_time(:millisecond) + @answer_timeout
    {:highlight_spans, ^buffer, ^version, spans} = next_event(port, deadline, :highlight_spans)
    assert {:highlight_line_spans, ^buffer, ^version, lines} = next_event(port, deadline, :any)
    {:parse_complete, ^buffer, ^version} = next_event(port, deadline, :parse_complete)
    {spans, lines}
  end

  # The next decoded event, or with a kind the next event of that kind.
  defp next_event(port, deadline, kind) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        assert {:ok, event} = Protocol.decode_event(data)
        if kind in [:any, elem(event, 0)], do: event, else: next_event(port, deadline, kind)

      {^port, {:exit_status, status}} ->
        flunk("the parser exited with status #{status}")
    after
      remaining -> flunk("the parser sent no #{kind} event")
    end
  end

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
end
