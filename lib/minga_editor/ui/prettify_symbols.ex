defmodule MingaEditor.UI.PrettifySymbols do
  @moduledoc """
  Prettify-symbols: conceal operator text and display Unicode replacements.

  Scans highlight spans for operators/punctuation that match substitution
  rules and creates `ConcealRange` decorations with replacement characters.
  The existing conceal rendering in the line renderer handles display.

  This uses tree-sitter highlight captures as a proxy for node type: a
  span captured as "operator" containing "->" is known to be an actual
  operator (not text inside a string or comment). This avoids regex
  matching against raw buffer content.

  ## Substitution rules

  Rules are defined per filetype. Each rule maps a source string to a
  Unicode replacement character and specifies which capture names match.
  Rules are only applied when the span's capture name matches and the
  span's text content exactly equals the source string.

  ## Integration

  Scheduled by the highlight handler after a parse result's line spans are stored.
  Clears previous prettify conceals (group `:prettify_symbols`) and applies
  new ones based on the spans that start on each line.
  """

  alias Minga.Buffer
  alias Minga.Config
  alias Minga.Core.Decorations
  alias Minga.Core.Face
  alias Minga.Core.Unicode
  alias MingaEditor.UI.Highlight

  @typedoc "A substitution rule: source text, replacement character, and matching captures."
  @type rule :: %{
          source: String.t(),
          replacement: String.t(),
          captures: [String.t()]
        }

  @type position :: {non_neg_integer(), non_neg_integer()}
  @type conceal :: {position(), position(), String.t()}
  @type update :: :clear | {:replace, [conceal()]}

  @doc """
  Returns the substitution rules for a filetype.

  Rules are organized by source string length (longest first) for
  greedy matching when multiple rules could apply.
  """
  @spec rules_for(atom()) :: [rule()]
  def rules_for(filetype) do
    base = common_rules()
    extra = filetype_rules(filetype)
    (extra ++ base) |> Enum.sort_by(&(&1.source |> byte_size()), :desc)
  end

  # Common operator substitutions shared across most languages.
  @spec common_rules() :: [rule()]
  defp common_rules do
    operator = ["operator", "keyword.operator"]
    punctuation = ["punctuation.delimiter", "punctuation.special"]

    [
      %{source: "->", replacement: "→", captures: operator},
      %{source: "=>", replacement: "⇒", captures: operator ++ punctuation},
      %{source: "<-", replacement: "←", captures: operator},
      %{source: "!=", replacement: "≠", captures: operator},
      %{source: "!==", replacement: "≢", captures: operator},
      %{source: "===", replacement: "≡", captures: operator},
      %{source: ">=", replacement: "≥", captures: operator},
      %{source: "<=", replacement: "≤", captures: operator},
      %{source: "&&", replacement: "∧", captures: operator},
      %{source: "||", replacement: "∨", captures: operator},
      %{source: "|>", replacement: "▷", captures: operator}
    ]
  end

  # Per-filetype overrides and additions.
  @spec filetype_rules(atom()) :: [rule()]
  defp filetype_rules(:elixir) do
    [
      %{source: "fn", replacement: "λ", captures: ["keyword"]},
      %{source: "|>", replacement: "▷", captures: ["operator"]}
    ]
  end

  defp filetype_rules(:haskell) do
    [
      %{source: "\\", replacement: "λ", captures: ["punctuation.delimiter"]},
      %{source: "::", replacement: "∷", captures: ["operator"]},
      %{source: ".", replacement: "∘", captures: ["operator"]}
    ]
  end

  defp filetype_rules(:javascript), do: arrow_fn_rules()
  defp filetype_rules(:typescript), do: arrow_fn_rules()
  defp filetype_rules(:jsx), do: arrow_fn_rules()
  defp filetype_rules(:tsx), do: arrow_fn_rules()

  defp filetype_rules(:python) do
    [
      %{source: "lambda", replacement: "λ", captures: ["keyword"]},
      %{source: "not", replacement: "¬", captures: ["keyword.operator"]}
    ]
  end

  defp filetype_rules(:rust) do
    [
      %{source: "fn", replacement: "λ", captures: ["keyword.function"]}
    ]
  end

  defp filetype_rules(_), do: []

  @spec arrow_fn_rules() :: [rule()]
  defp arrow_fn_rules do
    [
      %{source: "=>", replacement: "⇒", captures: ["punctuation.delimiter", "operator"]}
    ]
  end

  @doc "Builds the decoration update for the current buffer content and highlights."
  @spec prepare(pid(), Highlight.t(), atom()) :: update()
  def prepare(buf, %Highlight{} = hl, filetype) when is_pid(buf) and is_atom(filetype) do
    build_update(buf, hl, rules_for(filetype))
  end

  @doc "Applies a prepared prettify-symbol update atomically."
  @spec apply_update(pid(), update()) :: :ok
  def apply_update(buf, :clear) when is_pid(buf), do: clear(buf)

  def apply_update(buf, {:replace, conceals}) when is_pid(buf) and is_list(conceals) do
    Buffer.batch_decorations(buf, fn decs ->
      decs
      |> Decorations.remove_conceal_group(:prettify_symbols)
      |> add_all_conceals(conceals)
    end)
  end

  @doc "Clears the `:prettify_symbols` conceal group from a buffer."
  @spec clear(pid()) :: :ok
  def clear(buf), do: Buffer.remove_conceal_group(buf, :prettify_symbols)

  @spec build_update(pid(), Highlight.t(), [rule()]) :: update()
  defp build_update(_buf, %Highlight{}, []), do: :clear

  defp build_update(buf, %Highlight{} = hl, rules) do
    {:replace, conceals(hl, rules, Buffer.content(buf))}
  end

  @doc "Returns true if prettify-symbols is enabled in config."
  @spec enabled?() :: boolean()
  def enabled? do
    Config.get(:prettify_symbols)
  end

  @spec add_all_conceals(Decorations.t(), [{position(), position(), String.t()}]) ::
          Decorations.t()
  defp add_all_conceals(decs, conceals) do
    Enum.reduce(conceals, decs, fn {start_pos, end_pos, replacement}, acc ->
      {_id, new_decs} =
        Decorations.add_conceal(acc, start_pos, end_pos,
          replacement: replacement,
          replacement_style: %Face{name: "_", fg: 0x98BE65},
          group: :prettify_symbols,
          priority: 10
        )

      new_decs
    end)
  end

  # Walks the lines and checks every span that starts on one, in document order; the conceals come out in reverse.
  # A span whose text runs past its line has a newline in it, which no rule's source has.
  @spec conceals(Highlight.t(), [rule()], String.t()) :: [conceal()]
  defp conceals(hl, rules, content) do
    rule_index = build_rule_index(rules)

    {conceals, _next} =
      content
      |> String.split("\n")
      |> Enum.reduce({[], {0, 0}}, fn line_text, {acc, {line, line_start}} ->
        acc =
          hl
          |> Highlight.captures_starting_on_line(line, line_start, byte_size(line_text))
          |> Enum.reduce(acc, &conceal_capture(&1, rule_index, line, line_text, &2))

        {acc, {line + 1, line_start + byte_size(line_text) + 1}}
      end)

    conceals
  end

  @spec conceal_capture(
          Highlight.line_capture(),
          %{String.t() => [rule()]},
          non_neg_integer(),
          String.t(),
          [conceal()]
        ) :: [conceal()]
  defp conceal_capture({start_col, width, capture_name}, rule_index, line, line_text, acc) do
    with {:ok, matching_rules} <- Map.fetch(rule_index, capture_name),
         {:ok, text} <- text_on_line(line_text, start_col, width),
         %{} = rule <- Enum.find(matching_rules, &(&1.source == text)) do
      start_pos = {line, Unicode.grapheme_col(line_text, start_col)}
      end_pos = {line, Unicode.grapheme_col(line_text, start_col + width)}
      [{start_pos, end_pos, rule.replacement} | acc]
    else
      _no_rule -> acc
    end
  end

  # The highlight can be one edit behind the content, so a span that no longer fits its line is skipped.
  @spec text_on_line(String.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, String.t()} | :past_line
  defp text_on_line(line_text, start_col, width) when start_col + width <= byte_size(line_text),
    do: {:ok, binary_part(line_text, start_col, width)}

  defp text_on_line(_line_text, _start_col, _width), do: :past_line

  # Build a map from capture_name to list of rules that match it.
  @spec build_rule_index([rule()]) :: %{String.t() => [rule()]}
  defp build_rule_index(rules) do
    Enum.reduce(rules, %{}, fn rule, acc ->
      Enum.reduce(rule.captures, acc, fn capture, inner_acc ->
        Map.update(inner_acc, capture, [rule], &[rule | &1])
      end)
    end)
  end
end
