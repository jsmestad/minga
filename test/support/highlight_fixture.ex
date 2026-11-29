defmodule Minga.Test.HighlightFixture do
  @moduledoc """
  Installs readable absolute spans in a `MingaEditor.UI.Highlight` as the parser's per-line records, for tests that build highlights without the parser.

  `Minga.Test.LineSpansEncoder` turns the spans into the line binaries of a `highlight_line_spans` result for `text`, and the highlight takes them as a parse result for buffer change `sequence`, the way a buffer's highlight takes one from the parser. `with_semantic/5` does the same for a buffer's semantic token layer in `MingaEditor.State.LSP`.
  """

  alias Minga.Language.Highlight.Span
  alias Minga.Parser.EventCorrelation
  alias Minga.Test.LineSpansEncoder
  alias MingaEditor.State.LSP
  alias MingaEditor.UI.Highlight

  @doc "Stores `spans`, sorted by start byte and placed in `text`, as the parse result for buffer change `sequence`."
  @spec with_spans(Highlight.t(), [Span.t()], String.t(), non_neg_integer()) :: Highlight.t()
  def with_spans(%Highlight{} = hl, spans, text, sequence \\ 0)
      when is_list(spans) and is_binary(text) do
    Highlight.put_line_spans(
      hl,
      EventCorrelation.new(make_ref(), 1, sequence),
      LineSpansEncoder.encode(spans, text)
    )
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
