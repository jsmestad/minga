defmodule MingaEditor.UI.Highlight.SemanticLayer do
  @moduledoc """
  One buffer's semantic token highlights from its language server: a `Minga.Language.Highlight.LineSpans` store beside the parser's, with the capture names its records index (#4475).

  `MingaEditor.State.LSP` keeps one per buffer, and the renderer attaches it to the buffer's highlight (`MingaEditor.UI.Highlight.with_semantic/2`), which paints both stores and reports the lines either changed.

  ## Names

  A record's `capture_id` indexes this layer's `names`, never the parser's. The names only grow: `Minga.LSP.SemanticTokens.pack/2` keeps every name's id and adds new names at the end. So a new result leaves the parser's names, and the palette that resolves them, alone, and a line whose tokens did not change keeps its bytes.

  ## Sequence

  Like the parser's store, the layer describes the text at one buffer change sequence. `install/4` takes a result converted from the text at `sequence`: for the text the layer describes it is compared line by line, so only lines whose tokens changed are stamped; for later text it is taken whole and the layer adopts its sequence, so buffer changes up to it that arrive afterwards are skipped. `apply_buffer_change/3` carries the records through each later edit with `Minga.Language.Highlight.LineSpans.edit/2`, so tokens stay on their characters while new ones are on their way. `result` counts installed results, which a render cache compares; following an edit leaves it alone.
  """

  alias Minga.Buffer.ChangeLog
  alias Minga.Buffer.EditDelta
  alias Minga.Language.Highlight.LineSpans

  @enforce_keys [:names, :store, :sequence, :identity, :result]
  defstruct @enforce_keys

  @typedoc """
  The layer's capture names, its line store, the buffer change sequence the store describes, an identity made when the store was created, and the number of results installed. A projection for painting (`following/3`) that cannot place the records has no identity.
  """
  @type t :: %__MODULE__{
          names: tuple(),
          store: LineSpans.t(),
          sequence: ChangeLog.sequence(),
          identity: reference() | nil,
          result: pos_integer()
        }

  @typedoc "Returns the edits between two change sequences, `(from, to]` in edit order, or `:unavailable`."
  @type edits :: (ChangeLog.sequence(), ChangeLog.sequence() ->
                    {:ok, [EditDelta.t()]} | :unavailable)

  @doc """
  Installs one result: `names` and the lines of records converted from the text at buffer change `sequence`.

  With no layer yet, the result is a new layer with every line stamped. A result for the text the layer describes replaces it line by line (`Minga.Language.Highlight.LineSpans.replace/2`), stamping only lines whose records changed. Any other result is taken whole with every line stamped, and the layer adopts its sequence. `names` must extend the layer's names, as `Minga.LSP.SemanticTokens.pack/2` makes them.
  """
  @spec install(t() | nil, tuple(), LineSpans.lines(), ChangeLog.sequence()) :: t()
  def install(nil, names, lines, sequence)
      when is_tuple(names) and is_tuple(lines) and is_integer(sequence),
      do: %__MODULE__{
        names: names,
        store: LineSpans.reset(LineSpans.new(0), lines),
        sequence: sequence,
        identity: make_ref(),
        result: 1
      }

  def install(%__MODULE__{sequence: sequence} = layer, names, lines, sequence)
      when is_tuple(names) and is_tuple(lines),
      do: installed(layer, names, LineSpans.replace(layer.store, lines), sequence)

  def install(%__MODULE__{} = layer, names, lines, sequence)
      when is_tuple(names) and is_tuple(lines) and is_integer(sequence),
      do: installed(layer, names, LineSpans.reset(layer.store, lines), sequence)

  @spec installed(t(), tuple(), LineSpans.t(), ChangeLog.sequence()) :: t()
  defp installed(layer, names, store, sequence),
    do: %{layer | names: names, store: store, sequence: sequence, result: layer.result + 1}

  @doc """
  Carries the records through one buffer change, numbered `sequence`, as `MingaEditor.UI.Highlight.apply_buffer_change/3` does for the parser's.

  A change the layer already reflects is skipped. A change with no delta cannot say which line moved where, so it drops every record until the next result, and the layer takes a new identity so every line is repainted. Otherwise `Minga.Language.Highlight.LineSpans.edit/2` follows the edit: a line break typed or joined is followed exactly, and a token on an edited line keeps its columns, so the tokens after the edit on that line are off by the edit's width until the next result, as the parser's records are.
  """
  @spec apply_buffer_change(t(), EditDelta.t() | nil, ChangeLog.sequence()) :: t()
  def apply_buffer_change(%__MODULE__{sequence: seen} = layer, _delta, sequence)
      when sequence <= seen,
      do: layer

  # The emptied store has no line for the text's lines, so a new identity makes a renderer repaint every line.
  def apply_buffer_change(%__MODULE__{} = layer, nil, sequence),
    do: %{
      layer
      | store: LineSpans.reset(layer.store, {}),
        sequence: sequence,
        identity: make_ref()
    }

  def apply_buffer_change(%__MODULE__{} = layer, %EditDelta{} = delta, sequence),
    do: %{layer | store: LineSpans.edit(layer.store, delta), sequence: sequence}

  @doc """
  Returns the layer a frame of the text at buffer change `sequence` paints from, without changing this one, as `MingaEditor.UI.Highlight.following/3` does for the parser's store.

  A layer behind `sequence` follows the edits `edits` returns. When they are unavailable, or the layer is ahead, the result has no records and no identity. The result keeps the layer's own sequence, so `matches?/2` still says it has not followed the edits.
  """
  @spec following(t(), ChangeLog.sequence(), edits()) :: t()
  def following(%__MODULE__{sequence: sequence} = layer, sequence, _edits), do: layer

  def following(%__MODULE__{sequence: from} = layer, sequence, edits) when sequence > from do
    case edits.(from, sequence) do
      {:ok, deltas} -> %{layer | store: Enum.reduce(deltas, layer.store, &LineSpans.edit(&2, &1))}
      :unavailable -> without_records(layer)
    end
  end

  def following(%__MODULE__{} = layer, _sequence, _edits), do: without_records(layer)

  @spec without_records(t()) :: t()
  defp without_records(layer), do: %{layer | store: LineSpans.new(0), identity: nil}

  @doc "Returns whether the layer describes the text at buffer change `sequence`."
  @spec matches?(t(), ChangeLog.sequence()) :: boolean()
  def matches?(%__MODULE__{sequence: sequence}, sequence), do: true
  def matches?(%__MODULE__{}, _sequence), do: false

  @doc "Returns whether any line has a record."
  @spec any_records?(t()) :: boolean()
  def any_records?(%__MODULE__{store: store}), do: LineSpans.any_records?(store)
end
