defmodule Minga.LSP.SemanticTokens do
  @moduledoc """
  Decodes LSP semantic tokens into highlight spans for the face system.

  LSP semantic tokens use a dense, delta-encoded format:
  each token is 5 integers `[deltaLine, deltaStart, length, tokenType, tokenModifiers]`.
  This module decodes them into absolute positions and maps them to
  tree-sitter-compatible capture names that the Face.Registry can resolve.

  ## Token type mapping

  LSP token types map to tree-sitter capture names with an `@lsp.type.` prefix,
  following the convention established by Neovim and Zed:

  - `namespace` → `@lsp.type.namespace`
  - `type` → `@lsp.type.type`
  - `variable` → `@lsp.type.variable`
  - `parameter` → `@lsp.type.parameter`
  - `property` → `@lsp.type.property`
  - `function` → `@lsp.type.function`
  - `method` → `@lsp.type.method`
  - `keyword` → `@lsp.type.keyword`
  - `comment` → `@lsp.type.comment`
  - `string` → `@lsp.type.string`
  - `number` → `@lsp.type.number`
  - `operator` → `@lsp.type.operator`

  ## Token modifier mapping

  Modifiers append to the capture name with an `@lsp.mod.` prefix:

  - `readonly` → `@lsp.mod.readonly`
  - `deprecated` → `@lsp.mod.deprecated`
  - `async` → `@lsp.mod.async`

  ## Integration with highlight sweep

  Decoded tokens become per-line records in the format of `Minga.Language.Highlight.LineSpans`, at layer 2 (above tree-sitter layer 0 and injection layer 1), with pattern index 0. The existing `(layer DESC, width ASC, pattern_index DESC)` priority ensures semantic tokens override tree-sitter when both cover the same range, which is the correct behavior (the LSP server has deeper semantic knowledge than the tree-sitter grammar).

  The conversion runs in two steps, so the text is read where it lives:

    1. `pack/2`, in the process that holds the buffer's semantic layer: gives every token's capture name an id in the layer's name table, adding new names at its end, and packs the tokens into one binary.
    2. `line_spans/4`, in the buffer's process (`Minga.Buffer.request_lines/5`): converts each token's character columns into byte columns of its line and returns the lines of records packed by `Minga.Language.Highlight.LineSpans.pack/1`.

  The client does not advertise `multilineTokenSupport`, so a token describes one line: it is clipped to the end of its line, in every encoding. A token on a line past the end of the text is dropped. A token whose end column comes before its start, which a column inside a UTF-16 surrogate pair can cause, is zero-width.
  """

  alias Minga.Language.Highlight.LineSpans
  alias Minga.LSP.PositionEncoding

  # Above every tree-sitter layer: the parser numbers an embedded language's spans by their depth,
  # up to its depth limit.
  @semantic_layer 0xFFFF
  @max_u32 0xFFFF_FFFF
  @max_capture_id 0xFFFF

  alias Minga.LSP.SemanticToken

  @typedoc "A decoded semantic token with absolute position."
  @type token :: SemanticToken.t()

  @typedoc """
  Tokens packed by `pack/2`, 14 bytes each in token order: `line:u32, start_char:u32, length:u32, capture_id:u16`. Values above the 32-bit range are clamped; positions and lengths that large already lie past any line.
  """
  @type packed :: binary()

  @doc """
  The layer of every semantic token record, #{@semantic_layer}: the highest a line record can carry, so a token takes priority over every tree-sitter span, at any depth of embedded language.
  """
  @spec layer() :: 0..0xFFFF
  def layer, do: @semantic_layer

  @doc """
  Decodes a delta-encoded semantic token array from LSP.

  The `data` list contains groups of 5 integers:
  `[deltaLine, deltaStart, length, tokenType, tokenModifiers, ...]`

  The `token_types` and `token_modifiers` lists come from the server's
  `semanticTokensProvider.legend` in its capabilities response.

  Returns a list of decoded tokens with absolute positions.

  ## Examples

      iex> types = ["namespace", "type", "variable"]
      iex> mods = ["declaration", "readonly"]
      iex> data = [0, 5, 3, 2, 0, 1, 0, 4, 1, 2]
      iex> tokens = SemanticTokens.decode(data, types, mods)
      iex> Enum.count(tokens)
      2
      iex> hd(tokens).line
      0
      iex> hd(tokens).start_char
      5
      iex> hd(tokens).type
      "variable"
  """
  @spec decode([non_neg_integer()], [String.t()], [String.t()]) :: [token()]
  def decode(data, token_types, token_modifiers)
      when is_list(data) and is_list(token_types) and is_list(token_modifiers) do
    do_decode(data, token_types, token_modifiers, 0, 0, [])
  end

  defp do_decode(
         [delta_line, delta_start, length, type_idx, mod_bits | rest],
         types,
         mods,
         prev_line,
         prev_start,
         acc
       ) do
    line = prev_line + delta_line
    start_char = if delta_line > 0, do: delta_start, else: prev_start + delta_start

    type_name = Enum.at(types, type_idx, "unknown")
    modifier_names = decode_modifiers(mod_bits, mods)

    token = %SemanticToken{
      line: line,
      start_char: start_char,
      length: length,
      type: type_name,
      modifiers: modifier_names
    }

    do_decode(rest, types, mods, line, start_char, [token | acc])
  end

  defp do_decode(_, _types, _mods, _prev_line, _prev_start, acc) do
    Enum.reverse(acc)
  end

  @doc """
  Gives each token's capture name an id in `names` and packs the tokens, in order, for `line_spans/4`.

  A token's capture name is its `composite_capture_name/2`, such as `"@lsp.type.variable+readonly"`; the face registry composes the modifiers on top of the type's colors. A name already in `names` keeps its id, and a new name is added at the end, in the order the tokens first use it. So an id names the same capture in every result a layer takes, and a line whose tokens did not change keeps the same records. Returns the extended names and the packed tokens. A token that would need an id past 65535, which the record format cannot hold, is left out.
  """
  @spec pack([token()], tuple()) :: {tuple(), packed()}
  def pack(tokens, names) when is_list(tokens) and is_tuple(names) do
    ids = names |> Tuple.to_list() |> Enum.with_index() |> Map.new()

    {chunks, {_ids, added, _next}} =
      Enum.map_reduce(tokens, {ids, [], tuple_size(names)}, &pack_token/2)

    {List.to_tuple(Tuple.to_list(names) ++ Enum.reverse(added)), IO.iodata_to_binary(chunks)}
  end

  @spec pack_token(token(), {map(), [String.t()], non_neg_integer()}) ::
          {binary(), {map(), [String.t()], non_neg_integer()}}
  defp pack_token(token, {ids, added, next} = acc) do
    name = composite_capture_name(token.type, token.modifiers)

    case ids do
      %{^name => id} -> {packed_token(token, id), acc}
      _new when next > @max_capture_id -> {<<>>, acc}
      _new -> {packed_token(token, next), {Map.put(ids, name, next), [name | added], next + 1}}
    end
  end

  @spec packed_token(token(), non_neg_integer()) :: binary()
  defp packed_token(token, id),
    do:
      <<min(token.line, @max_u32)::32, min(token.start_char, @max_u32)::32,
        min(token.length, @max_u32)::32, id::16>>

  @doc """
  Converts packed tokens into the semantic records of each of `line_count` lines, packed by `Minga.Language.Highlight.LineSpans.pack/1`.

  `line_at` reads a line's text without its line break. Columns are converted from `encoding` to bytes of the line, and clipped to it. Each token becomes one record at layer #{@semantic_layer} with pattern index 0, so it takes priority over tree-sitter spans; a line's records are in start order, and tokens that start at the same byte keep their order. Tokens arrive sorted by line, which the relative encoding guarantees.
  """
  @spec line_spans(
          packed(),
          non_neg_integer(),
          (non_neg_integer() -> String.t() | nil),
          PositionEncoding.encoding()
        ) :: binary()
  def line_spans(packed, line_count, line_at, encoding)
      when is_binary(packed) and is_integer(line_count) and line_count >= 0 and
             is_function(line_at, 1) do
    body = lines_body(packed, 0, line_count, line_at, encoding, [])
    IO.iodata_to_binary([<<line_count::32>> | body])
  end

  # One entry per line: its record count and records. `packed` holds the tokens of this line and later ones.
  @spec lines_body(
          packed(),
          non_neg_integer(),
          non_neg_integer(),
          (non_neg_integer() -> String.t() | nil),
          PositionEncoding.encoding(),
          iodata()
        ) :: iodata()
  defp lines_body(_packed, line, line_count, _line_at, _encoding, acc) when line == line_count,
    do: Enum.reverse(acc)

  defp lines_body(<<line::32, _rest::binary>> = packed, line, line_count, line_at, encoding, acc) do
    {tokens, rest} = take_line(packed, line, [])
    records = line_records(tokens, line_at.(line) || "", encoding)
    entry = [<<length(records)::32>> | records]
    lines_body(rest, line + 1, line_count, line_at, encoding, [entry | acc])
  end

  defp lines_body(packed, line, line_count, line_at, encoding, acc),
    do: lines_body(packed, line + 1, line_count, line_at, encoding, [<<0::32>> | acc])

  @spec take_line(packed(), non_neg_integer(), [tuple()]) :: {[tuple()], packed()}
  defp take_line(<<line::32, start::32, length::32, id::16, rest::binary>>, line, acc),
    do: take_line(rest, line, [{start, length, id} | acc])

  defp take_line(rest, _line, acc), do: {Enum.reverse(acc), rest}

  @spec line_records([tuple()], String.t(), PositionEncoding.encoding()) :: [binary()]
  defp line_records(tokens, text, encoding) do
    column = column_reader(text, encoding)

    tokens
    |> Enum.map(fn {start, length, id} ->
      start_col = column.(start)
      {start_col, max(column.(start + length), start_col), id}
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {start_col, end_col, id} ->
      LineSpans.line_record(start_col, end_col, id, 0, @semantic_layer)
    end)
  end

  # A character column to a byte column of the line, clipped to its end. An ASCII line, or text that is not valid
  # UTF-8, counts one column per byte; any other line is walked as `Minga.LSP.PositionEncoding` does.
  @spec column_reader(String.t(), PositionEncoding.encoding()) :: (non_neg_integer() ->
                                                                     non_neg_integer())
  defp column_reader(text, encoding) do
    size = byte_size(text)

    if encoding == :utf8 or ascii?(text) or not String.valid?(text) do
      &min(&1, size)
    else
      fn character ->
        {_line, col} =
          PositionEncoding.from_lsp(%{"line" => 0, "character" => character}, text, encoding)

        col
      end
    end
  end

  @spec ascii?(binary()) :: boolean()
  defp ascii?(<<byte, rest::binary>>) when byte < 0x80, do: ascii?(rest)
  defp ascii?(<<>>), do: true
  defp ascii?(_text), do: false

  @doc """
  Builds a composite capture name from a token type and its modifiers.

  For tokens without modifiers, returns `"@lsp.type.{type}"`.
  For tokens with modifiers, returns `"@lsp.type.{type}+{mod1}+{mod2}"`.
  The modifiers are sorted for deterministic names.

  ## Examples

      iex> SemanticTokens.composite_capture_name("variable", [])
      "@lsp.type.variable"

      iex> SemanticTokens.composite_capture_name("function", ["deprecated"])
      "@lsp.type.function+deprecated"

      iex> SemanticTokens.composite_capture_name("variable", ["readonly", "deprecated"])
      "@lsp.type.variable+deprecated+readonly"
  """
  @spec composite_capture_name(String.t(), [String.t()]) :: String.t()
  def composite_capture_name(type, []), do: "@lsp.type.#{type}"

  def composite_capture_name(type, modifiers) do
    suffix = modifiers |> Enum.sort() |> Enum.join("+")
    "@lsp.type.#{type}+#{suffix}"
  end

  @doc """
  Returns the capture name for a semantic token type.

  ## Examples

      iex> SemanticTokens.capture_name("variable")
      "@lsp.type.variable"
  """
  @spec capture_name(String.t()) :: String.t()
  def capture_name(type) when is_binary(type), do: "@lsp.type.#{type}"

  @doc """
  Returns the capture name for a semantic token modifier.

  ## Examples

      iex> SemanticTokens.modifier_capture_name("readonly")
      "@lsp.mod.readonly"
  """
  @spec modifier_capture_name(String.t()) :: String.t()
  def modifier_capture_name(mod) when is_binary(mod), do: "@lsp.mod.#{mod}"

  @doc """
  Extracts the semantic token legend from LSP server capabilities.

  Returns `{token_types, token_modifiers}` or `:not_supported` if the
  server doesn't advertise semantic tokens.
  """
  @spec extract_legend(map()) :: {[String.t()], [String.t()]} | :not_supported
  def extract_legend(capabilities) when is_map(capabilities) do
    case get_in(capabilities, ["semanticTokensProvider", "legend"]) do
      %{"tokenTypes" => types, "tokenModifiers" => mods}
      when is_list(types) and is_list(mods) ->
        {types, mods}

      _ ->
        :not_supported
    end
  end

  @doc """
  Returns the standard LSP semantic token types.

  These are the types defined in the LSP spec. Servers may extend this
  list, and the legend from the server capabilities is authoritative.
  """
  @spec standard_token_types() :: [String.t()]
  def standard_token_types do
    [
      "namespace",
      "type",
      "class",
      "enum",
      "interface",
      "struct",
      "typeParameter",
      "parameter",
      "variable",
      "property",
      "enumMember",
      "event",
      "function",
      "method",
      "macro",
      "keyword",
      "modifier",
      "comment",
      "string",
      "number",
      "regexp",
      "operator",
      "decorator"
    ]
  end

  @doc """
  Returns the standard LSP semantic token modifiers.
  """
  @spec standard_token_modifiers() :: [String.t()]
  def standard_token_modifiers do
    [
      "declaration",
      "definition",
      "readonly",
      "static",
      "deprecated",
      "abstract",
      "async",
      "modification",
      "documentation",
      "defaultLibrary"
    ]
  end

  # Decode modifier bitmask into a list of modifier names.
  @spec decode_modifiers(non_neg_integer(), [String.t()]) :: [String.t()]
  defp decode_modifiers(0, _mods), do: []

  defp decode_modifiers(_bits, []), do: []

  defp decode_modifiers(bits, [name | rest]) do
    tail = Bitwise.bsr(bits, 1)

    if Bitwise.band(bits, 1) == 1 do
      [name | decode_modifiers(tail, rest)]
    else
      decode_modifiers(tail, rest)
    end
  end
end
