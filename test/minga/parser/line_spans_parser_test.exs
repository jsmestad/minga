defmodule Minga.Parser.LineSpansParserTest do
  @moduledoc """
  The real `minga-parser` binary sends every highlight result as one `highlight_line_spans` message (#4475).

  This is where the parser's line counting meets `Minga.Buffer.Document`'s. Each result is checked against expectations that do not come from the parser: the records must be exactly what `Minga.Test.LineSpansEncoder` builds from the spans they describe, which follows the record rule independently, and known tokens (the module keyword, a comment, a heredoc over several lines, an injected fenced block) must be captured where they are, after a cold parse and after an edit. The Zig tests compare the frame with the highlighter's spans in memory for every vendored grammar.
  """

  # async: false: every test spawns the real minga-parser OS process through Port.open/2.
  use ExUnit.Case, async: false

  alias Minga.Buffer.Document
  alias Minga.Language.Highlight.LineSpans
  alias Minga.Parser.Protocol
  alias Minga.Test.LineSpansEncoder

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

  test "an Elixir buffer's line records follow the record rule and capture its tokens, cold and after an edit" do
    with_parser(fn port ->
      assert {names, lines} = parse(port, 1, "elixir", @elixir)
      spans = expanded_spans(lines, @elixir)
      assert Enum.any?(spans, &multi_line?(&1, @elixir))
      assert {"keyword.function", "defmodule"} in captures(spans, names, @elixir)
      assert {"comment", "# a comment"} in captures(spans, names, @elixir)

      {edited, delta} = replace(@elixir, "A heredoc", "One\nheredoc")
      assert {_names, edited_lines} = edit(port, 1, 2, delta)
      assert tuple_size(edited_lines) == tuple_size(lines) + 1
      edited_spans = expanded_spans(edited_lines, edited)
      assert {"comment", "# a comment"} in captures(edited_spans, names, edited)

      assert Enum.any?(
               edited_spans,
               &(multi_line?(&1, edited) and span_text(&1, edited) =~ "One\nheredoc")
             )
    end)
  end

  test "a Markdown buffer's fenced block is captured on an injected layer, cold and after an edit" do
    with_parser(fn port ->
      assert {names, lines} = parse(port, 1, "markdown", @markdown)
      spans = expanded_spans(lines, @markdown)
      injected = Enum.filter(spans, &(&1.layer > 0))
      assert Enum.any?(injected, &(span_text(&1, @markdown) == "defmodule"))
      assert Enum.any?(captures(spans, names, @markdown), &match?({_name, "Fenced"}, &1))

      {edited, delta} = replace(@markdown, ":ok", ":done")
      assert {_names, edited_lines} = edit(port, 1, 2, delta)
      edited_spans = expanded_spans(edited_lines, edited)
      assert Enum.any?(edited_spans, &(&1.layer > 0 and span_text(&1, edited) == ":done"))
    end)
  end

  test "HTML in a Markdown paragraph is captured on layer 2, inside the inline layer 1, cold and after an edit" do
    text = "Intro with <b>bold</b> HTML.\n\nMore *text*.\n"

    with_parser(fn port ->
      assert {names, lines} = parse(port, 1, "markdown", text)
      spans = expanded_spans(lines, text)
      assert {"tag", "b", 2} in layered_captures(spans, names, text)
      assert {"markup.italic", "*text*", 1} in layered_captures(spans, names, text)

      {edited, delta} = replace(text, "More", "Much more")
      assert {_names, edited_lines} = edit(port, 1, 2, delta)
      edited_spans = expanded_spans(edited_lines, edited)
      assert {"tag", "b", 2} in layered_captures(edited_spans, names, edited)
    end)
  end

  test "the parser counts lines as Document does" do
    with_parser(fn port ->
      for {text, buffer} <- Enum.with_index(["", "a", "a\n", "\n\n", "a\r\nb", "a\r\nb\r\n"], 10) do
        assert {_names, lines} = parse(port, buffer, "elixir", text)
        assert tuple_size(lines) == Document.line_count(Document.new(text)), inspect(text)
        _spans = expanded_spans(lines, text)
      end
    end)
  end

  # The spans the records describe. Re-encoding them by the record rule must give the parser's records back.
  defp expanded_spans(lines, text) do
    assert {:ok, spans} = LineSpans.expand(lines, text)
    assert LineSpansEncoder.encode(spans, text) == lines
    spans
  end

  defp layered_captures(spans, names, text) do
    names = List.to_tuple(names)
    for span <- spans, do: {elem(names, span.capture_id), span_text(span, text), span.layer}
  end

  defp captures(spans, names, text) do
    names = List.to_tuple(names)
    for span <- spans, do: {elem(names, span.capture_id), span_text(span, text)}
  end

  defp span_text(span, text),
    do: binary_part(text, span.start_byte, span.end_byte - span.start_byte)

  # ── Port traffic ──

  defp multi_line?(span, text), do: span_text(span, text) =~ "\n"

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

  # The capture names and the one line spans message of a parse, up to its parse_complete.
  defp await_parse(port, buffer, version) do
    deadline = System.monotonic_time(:millisecond) + @answer_timeout
    collect_parse(port, buffer, version, deadline, {nil, []})
  end

  defp collect_parse(port, buffer, version, deadline, {names, results} = acc) do
    case next_event(port, deadline) do
      {:highlight_names, ^buffer, names} ->
        collect_parse(port, buffer, version, deadline, {names, results})

      {:highlight_line_spans, ^buffer, ^version, lines} ->
        collect_parse(port, buffer, version, deadline, {names, [lines | results]})

      {:parse_complete, ^buffer, ^version} ->
        assert [lines] = results
        {names, lines}

      _other ->
        collect_parse(port, buffer, version, deadline, acc)
    end
  end

  defp next_event(port, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        assert {:ok, event} = Protocol.decode_event(data)
        event

      {^port, {:exit_status, status}} ->
        flunk("the parser exited with status #{status}")
    after
      remaining -> flunk("the parser did not finish the parse")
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
