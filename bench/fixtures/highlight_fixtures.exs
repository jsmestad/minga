defmodule Minga.Bench.HighlightFixtures do
  @moduledoc """
  Deterministic source fixtures and edit scripts for the highlighting benchmarks (#4472).

  The fixtures are generated, not committed: 7,000 lines of synthetic code in three languages would be noise in
  the repository, and the generator is pure, so the same commit always produces the same bytes. Each fixture's
  SHA-256 is recorded next to its gated counts in `bench/baselines/highlight_counts.json`, and the count check
  fails when a fixture's bytes change, so a generator change cannot move a baseline silently.

  Every edit runs the full highlight query. Three languages cover the three injection cases:

    * `elixir` has an injection query whose regions here are the doc strings, one Markdown layer each with an
      inline Markdown layer per paragraph (#4524). These fixtures contain no `~H` or `~LVN` sigil.
    * `markdown` has an injection query with active injections on every paragraph (`markdown_inline`) and on the
      fenced Elixir code blocks. Every edit highlights them all again, and reparses only the injected regions it
      touched (#4487).
    * `go` has no injection query.

  One more fixture, `markdown_nested_200`, is Markdown whose units also nest languages (#4524).
  The paragraph holds inline HTML (depth 2), and a fenced `markdown` block holds a paragraph with inline HTML (depth 3) and a fenced Elixir block (depth 2).
  One HTML block in the header holds a `<style>` (CSS at depth 2).
  Its anchor edits land in the top-level fenced Elixir, like the plain Markdown fixtures, so each parses one layer and keeps every nested tree.

  Every fixture repeats one unit of code, so an edit at the start, middle and end of the file meets the same
  syntax. Each unit has an anchor line, `total = ... + 42` in some form, and every edit but `paragraph` is an
  insertion on an anchor line:

    * `start`, `middle`, `end`: insert `x` before `42` in the first, middle and last unit. The literal becomes an
      identifier, so highlights change on exactly one line.
    * `multiline`: insert a copy of the anchor line and the line after it above the anchor line. Two lines are
      inserted, so the edit spans rows.
    * `open_string`: open a string before the first operand of the middle unit's anchor: `"` in Elixir and in
      Markdown's fenced Elixir, a backquote (a raw string, the only kind that crosses lines) in Go. Every unit
      has an even number of quotes and no interpolation, so every later quote could pair the other way. In Go
      the raw string runs to the end of the file, so highlights change on every line below. In Markdown every
      fenced block is its own injected tree (#4487), so the string stays inside the edited block. The Elixir
      parser recovers from the stray quote within two lines, so the Elixir edit changes two lines.
    * `paragraph` (Markdown only): insert `x` before `has` in the middle unit's paragraph. The anchor edits all
      land in fenced Elixir; this one lands in a paragraph, whose inline Markdown is one injected region.
      In `markdown_nested_200` the paragraph's inline HTML comes after the edit, so its tree is moved and kept.
    * `doc` (Elixir only): insert `x` before `Returns` in the middle unit's `@doc`. The anchor edits all land in
      code outside every doc string, and parse no injected layer; this one lands in a doc string, and parses its
      Markdown and its paragraph's inline Markdown.
    * `nested` (`markdown_nested_200` only): insert `x` before `:ok` in the Elixir fenced inside the middle unit's `markdown` fence.
      That parses the fenced Markdown and the Elixir inside it, and keeps the fenced Markdown's inline text and its HTML.

  Each unit also has one line longer than 140 columns, so a 140-column window with wrapping on wraps it.

  Generate the files with:

      MIX_ENV=test mix run bench/highlight_pipeline.exs --write-fixtures OUT_DIR

  This writes `OUT_DIR/<name>.<ext>` and `OUT_DIR/<name>.edits` for every fixture. An edits file has one edit per
  line: `name<TAB>line<TAB>column<TAB>text`, zero-based line and byte column, with `\\n`, `\\t` and `\\\\` escaped
  in the text. `bench/highlight_pipeline.exs` calls `write!/1` before every run.
  """

  @sizes [200, 800, 7_000]
  @languages [:elixir, :markdown, :go]
  @nested_size 200

  @typedoc "An insertion at a zero-based line and byte column."
  @type edit :: %{
          name: String.t(),
          line: non_neg_integer(),
          col: non_neg_integer(),
          text: String.t()
        }

  @typedoc "One generated fixture."
  @type fixture :: %{
          name: String.t(),
          language: String.t(),
          extension: String.t(),
          target_lines: pos_integer(),
          content: String.t(),
          edits: [edit()]
        }

  @doc "Every fixture, in a fixed order: each language at each size, then the nested Markdown fixture."
  @spec all() :: [fixture()]
  def all,
    do:
      for(language <- @languages, size <- @sizes, do: build(language, size)) ++
        [build(:markdown_nested, @nested_size)]

  @doc "Builds one fixture of about `target_lines` lines."
  @spec build(:elixir | :markdown | :markdown_nested | :go, pos_integer()) :: fixture()
  def build(language, target_lines) do
    header = header(language, target_lines)
    unit_lines = length(unit(language, 0))
    units = max(3, div(max(target_lines - length(header) - 1, unit_lines), unit_lines))

    {lines, anchors} =
      Enum.reduce(0..(units - 1), {Enum.reverse(header), []}, fn index, {acc, anchors} ->
        body = unit(language, index)
        anchor = length(acc) + anchor_offset(body)
        {Enum.reverse(body, acc), [anchor | anchors]}
      end)

    lines = Enum.reverse(lines, footer(language))
    anchors = Enum.reverse(anchors)
    content = Enum.join(lines, "\n") <> "\n"

    %{
      name: "#{language}_#{target_lines}",
      language: grammar(language),
      extension: extension(language),
      target_lines: target_lines,
      content: content,
      edits: edits(language, lines, anchors)
    }
  end

  @doc "Writes every fixture and its edit script under `dir` and returns the fixtures with their paths."
  @spec write!(Path.t()) :: [map()]
  def write!(dir) do
    File.mkdir_p!(dir)

    Enum.map(all(), fn fixture ->
      path = Path.join(dir, "#{fixture.name}.#{fixture.extension}")
      edits_path = Path.join(dir, "#{fixture.name}.edits")
      File.write!(path, fixture.content)
      File.write!(edits_path, encode_edits(fixture.edits))
      Map.merge(fixture, %{path: path, edits_path: edits_path, sha256: sha256(fixture.content)})
    end)
  end

  @doc "Hex SHA-256 of a fixture's content."
  @spec sha256(String.t()) :: String.t()
  def sha256(content), do: :sha256 |> :crypto.hash(content) |> Base.encode16(case: :lower)

  @doc "Applies an insertion to `content`, as the benchmarks do."
  @spec apply_edit(String.t(), edit()) :: String.t()
  def apply_edit(content, %{line: line, col: col, text: text}) do
    offset = line_offset(content, line) + col

    binary_part(content, 0, offset) <>
      text <> binary_part(content, offset, byte_size(content) - offset)
  end

  @doc "Byte offset of the start of a zero-based line."
  @spec line_offset(String.t(), non_neg_integer()) :: non_neg_integer()
  def line_offset(content, line) do
    content
    |> :binary.split("\n", [:global])
    |> Enum.take(line)
    |> Enum.reduce(0, fn text, acc -> acc + byte_size(text) + 1 end)
  end

  # ── Edits ────────────────────────────────────────────────────────────────────

  defp edits(language, lines, anchors) do
    first = hd(anchors)
    middle = Enum.at(anchors, div(length(anchors), 2))
    last = List.last(anchors)
    middle_line = Enum.at(lines, middle)

    [
      literal_edit("start", lines, first),
      literal_edit("middle", lines, middle),
      literal_edit("end", lines, last),
      %{
        name: "multiline",
        line: middle,
        col: 0,
        text: Enum.at(lines, middle) <> "\n" <> Enum.at(lines, middle + 1) <> "\n"
      },
      %{
        name: "open_string",
        line: middle,
        col: first_operand(middle_line),
        text: string_opener(language)
      }
    ] ++
      paragraph_edit(language, lines, middle) ++
      doc_edit(language, lines, middle) ++ nested_edit(language, lines, middle)
  end

  # The Elixir inside the `markdown` fence of the unit whose anchor is `anchor`: the first `y = :ok` below it.
  defp nested_edit(:markdown_nested, lines, anchor) do
    line = Enum.find(anchor..(length(lines) - 1), &(Enum.at(lines, &1) == "y = :ok"))
    [%{name: "nested", line: line, col: 4, text: "x"}]
  end

  defp nested_edit(_language, _lines, _anchor), do: []

  # The doc string of the unit whose anchor is `anchor`: the nearest line above it that holds "Returns the total".
  defp doc_edit(:elixir, lines, anchor) do
    line = Enum.find(anchor..0//-1, &String.contains?(Enum.at(lines, &1), "Returns the total"))
    {col, _len} = :binary.match(Enum.at(lines, line), "Returns")
    [%{name: "doc", line: line, col: col, text: "x"}]
  end

  defp doc_edit(_language, _lines, _anchor), do: []

  # The paragraph of the unit whose anchor is `anchor`: the nearest line above it that starts with "Paragraph ".
  defp paragraph_edit(language, lines, anchor) when language in [:markdown, :markdown_nested] do
    line = Enum.find(anchor..0//-1, &String.starts_with?(Enum.at(lines, &1), "Paragraph "))
    {col, _len} = :binary.match(Enum.at(lines, line), " has ")
    [%{name: "paragraph", line: line, col: col + 1, text: "x"}]
  end

  defp paragraph_edit(_language, _lines, _anchor), do: []

  defp literal_edit(name, lines, line) do
    {col, _len} = :binary.match(Enum.at(lines, line), "42")
    %{name: name, line: line, col: col, text: "x"}
  end

  # The first operand follows the assignment operator: `total = count`, `total := count`.
  defp string_opener(:go), do: "`"
  defp string_opener(_language), do: "\""

  defp first_operand(line) do
    {col, _len} = :binary.match(line, "count")
    col
  end

  defp encode_edits(edits) do
    Enum.map_join(edits, fn edit ->
      Enum.join([edit.name, edit.line, edit.col, escape(edit.text)], "\t") <> "\n"
    end)
  end

  defp escape(text) do
    text
    |> String.replace("\\", "\\\\")
    |> String.replace("\n", "\\n")
    |> String.replace("\t", "\\t")
  end

  # ── Languages ────────────────────────────────────────────────────────────────

  # The grammar a fixture is highlighted with.
  defp grammar(:markdown_nested), do: "markdown"
  defp grammar(language), do: Atom.to_string(language)

  defp extension(:elixir), do: "ex"
  defp extension(:markdown), do: "md"
  defp extension(:markdown_nested), do: "md"
  defp extension(:go), do: "go"

  # Index of the anchor line inside one unit.
  defp anchor_offset(body), do: Enum.find_index(body, &String.contains?(&1, "+ 42"))

  @filler "and enough plain words after it to run past the right edge of a 140 column window, so a window with wrapping on has a continuation row to lay out here"

  defp header(:elixir, size) do
    [
      "defmodule Minga.Bench.Fixture.Generated#{size} do",
      "  @moduledoc \"\"\"",
      "  Generated benchmark fixture. Every function has the same shape.",
      "  \"\"\"",
      ""
    ]
  end

  defp header(:markdown, size) do
    [
      "# Generated benchmark fixture #{size}",
      "",
      "Every section has the same shape: a paragraph, a list, a fenced Elixir block and a quote.",
      ""
    ]
  end

  # One HTML block, in the header: Markdown's HTML blocks are one combined layer.
  # That layer's bounds run from the first block to the last, so blocks in every unit would put every edit inside them.
  defp header(:markdown_nested, size),
    do:
      header(:markdown, size) ++
        ["<div>", "<style>", "p { color: red; }", "</style>", "</div>", ""]

  defp header(:go, _size) do
    [
      "// Package fixture is a generated benchmark fixture. Every function has the same shape.",
      "package fixture",
      "",
      "import (",
      "\t\"errors\"",
      "\t\"fmt\"",
      ")",
      ""
    ]
  end

  defp footer(:elixir), do: ["end"]
  defp footer(:markdown), do: ["The end of the generated fixture."]
  defp footer(:markdown_nested), do: footer(:markdown)
  defp footer(:go), do: ["// End of the generated fixture."]

  defp unit(:elixir, i) do
    [
      "  @doc \"\"\"",
      "  Returns the total for item #{i} and its label.",
      "  \"\"\"",
      "  @spec total_#{i}(map(), integer()) :: {:ok, integer(), String.t()} | {:error, atom()}",
      "  def total_#{i}(%{count: count} = state, offset) when is_integer(offset) do",
      "    total = count + offset + 42",
      "    label = \"item \" <> Integer.to_string(count) <> \" in group #{i}\"",
      "    # Group #{i} keeps this comment long #{@filler}.",
      "    result =",
      "      state",
      "      |> Map.put(:label, label)",
      "      |> Map.update(:seen, [total], &[total | &1])",
      "",
      "    case result do",
      "      %{seen: [_ | _]} -> {:ok, total, label}",
      "      _ -> {:error, :empty}",
      "    end",
      "  end",
      ""
    ]
  end

  defp unit(:markdown, i) do
    [
      "## Section #{i}",
      "",
      "Paragraph #{i} has *emphasis*, `inline code`, a [link](https://example.com/section/#{i}) #{@filler}.",
      "",
      "- first item #{i}",
      "- second item with **bold** text",
      "",
      "```elixir",
      "def section_#{i}(count) do",
      "  total = count + 42",
      "  {:ok, \"section #{i}: \" <> Integer.to_string(total)}",
      "end",
      "```",
      "",
      "> A quoted remark for section #{i}.",
      ""
    ]
  end

  defp unit(:markdown_nested, i) do
    [
      "## Section #{i}",
      "",
      "Paragraph #{i} has <b>inline</b> HTML, *emphasis* and `inline code` #{@filler}.",
      "",
      "```elixir",
      "def section_#{i}(count) do",
      "  total = count + 42",
      "  {:ok, \"section #{i}: \" <> Integer.to_string(total)}",
      "end",
      "```",
      "",
      "````markdown",
      "Inner *text* with <i>tag</i>.",
      "",
      "```elixir",
      "y = :ok",
      "```",
      "````",
      ""
    ]
  end

  defp unit(:go, i) do
    [
      "// Total#{i} returns the total for item #{i} and its label. This comment is long #{@filler}.",
      "func Total#{i}(state map[string]int, offset int) (int, string, error) {",
      "\tcount := state[\"count\"]",
      "\ttotal := count + offset + 42",
      "\tlabel := fmt.Sprintf(\"item %d of %d in group #{i}\", count, offset)",
      "\tif total < 0 {",
      "\t\treturn 0, label, errors.New(\"negative total\")",
      "\t}",
      "\tfor step := 0; step < offset; step++ {",
      "\t\ttotal += step",
      "\t}",
      "\treturn total, label, nil",
      "}",
      ""
    ]
  end
end
