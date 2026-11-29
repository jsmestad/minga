defmodule Minga.Test.HighlightFixture do
  @moduledoc """
  Installs readable absolute spans in a `MingaEditor.UI.Highlight` as the parser's per-line records, for tests that build highlights without the parser.

  `Minga.Test.LineSpansEncoder` turns the spans into the line binaries of a `highlight_line_spans` result for `text`, and the highlight takes them as a parse result for buffer change `sequence`, the way a buffer's highlight takes one from the parser.
  """

  alias Minga.Language.Highlight.Span
  alias Minga.Parser.EventCorrelation
  alias Minga.Test.LineSpansEncoder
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
end
