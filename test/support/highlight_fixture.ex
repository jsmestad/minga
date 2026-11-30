defmodule Minga.Test.HighlightFixture do
  @moduledoc """
  Installs readable absolute spans in a `MingaEditor.UI.Highlight` as the parser's per-line records, for tests that build highlights without the parser.

  `Minga.Test.LineSpansEncoder` turns the spans into the line binaries of a `highlight_line_spans` result for `text`, and the highlight adopts them as the buffer's syntax published at buffer change `sequence`, the way the Editor's copy adopts a publication from the buffer. `with_semantic/5` does the same for a buffer's semantic token layer in `MingaEditor.State.LSP`.
  """

  alias Minga.Buffer.Syntax
  alias Minga.Language.Highlight.Span
  alias Minga.Test.LineSpansEncoder
  alias MingaEditor.State.LSP
  alias MingaEditor.UI.Highlight

  @doc "Stores `spans`, sorted by start byte and placed in `text`, as the parse result for buffer change `sequence`."
  @spec with_spans(Highlight.t(), [Span.t()], String.t(), non_neg_integer()) :: Highlight.t()
  def with_spans(%Highlight{} = hl, spans, text, sequence \\ 0)
      when is_list(spans) and is_binary(text) do
    put_lines(hl, LineSpansEncoder.encode(spans, text), sequence)
  end

  @doc """
  Adopts `lines`, the line binaries of one parse result, as the buffer's syntax published for buffer change `sequence`, with `deltas`, the buffer's edits since. The highlight's capture names are kept.
  """
  @spec put_lines(Highlight.t(), tuple(), non_neg_integer(), Syntax.deltas()) :: Highlight.t()
  def put_lines(%Highlight{} = hl, lines, sequence \\ 0, deltas \\ []) when is_tuple(lines) do
    names = hl |> Highlight.capture_names() |> Tuple.to_list()
    Highlight.adopt(hl, publication(names, lines, sequence), deltas)
  end

  @doc "Returns the buffer's syntax as it publishes one parse result read from buffer change `sequence`."
  @spec publication([String.t()], tuple(), non_neg_integer()) :: Syntax.t()
  def publication(names, lines, sequence) when is_list(names) and is_tuple(lines) do
    generation = make_ref()
    parse = {generation, 1, sequence}

    {:accepted, syntax} =
      generation |> Syntax.for_registration() |> Syntax.accept_names(parse, names)

    {:accepted, syntax} = Syntax.accept_result(syntax, parse, lines, sequence)
    syntax
  end

  @doc "Adopts the publication of a syntax the parser turned off, which withdraws every record whatever the edits."
  @spec withdraw(Highlight.t()) :: Highlight.t()
  def withdraw(%Highlight{} = hl) do
    syntax = Highlight.syntax(hl)
    names = hl |> Highlight.capture_names() |> Tuple.to_list()
    published = publication(names, {}, syntax.sequence)
    {:ok, cleared} = Syntax.clear_syntax(published, Syntax.parser_generation(published))
    Highlight.adopt(hl, cleared, :unavailable)
  end

  @doc """
  Installs `spans`, sorted by start byte and each on one line of `text`, as the buffer's semantic token result for buffer change 0, with capture `names`. The spans take the semantic layer, `Minga.LSP.SemanticTokens.layer/0`, and pattern 0.
  """
  @spec with_semantic(LSP.t(), pid(), tuple(), [Span.t()], String.t()) :: LSP.t()
  def with_semantic(%LSP{} = lsp, buffer, names, spans, text)
      when is_tuple(names) and is_list(spans) and is_binary(text) do
    semantic = Enum.map(spans, &%{&1 | layer: Minga.LSP.SemanticTokens.layer(), pattern_index: 0})
    LSP.accept_semantic_tokens(lsp, buffer, names, LineSpansEncoder.encode(semantic, text), 0)
  end
end
