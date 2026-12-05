defmodule Minga.Editing.Motion.Word do
  @moduledoc """
  Word and WORD cursor motion functions.

  Implements Vim's `w`/`b`/`e` (word-boundary) and `W`/`B`/`E`
  (whitespace-only boundary) motions.

  Motions fetch lines on demand through `Readable.line_at/2` without
  materializing the full document. `w` and `W` scan graphemes only as far
  as the next word start or the end of the document.
  """

  alias Minga.Editing.Motion.Helpers
  alias Minga.Core.Unicode
  alias Minga.Editing.Text.Readable

  @typedoc "A zero-indexed {line, byte_col} cursor position."
  @type position :: {non_neg_integer(), non_neg_integer()}

  @typep forward_policy :: :word | :big_word
  @typep forward_class :: :word | :punctuation | :whitespace
  @typep forward_scan :: {:found, non_neg_integer()} | {:line_end, non_neg_integer()}

  @type operator_range ::
          :no_motion
          | {:charwise, position(), position()}
          | {:linewise, non_neg_integer(), non_neg_integer()}

  defguard is_word_motion(motion)
           when motion in [
                  :word_forward,
                  :word_forward_big,
                  :word_backward,
                  :word_backward_big,
                  :word_end,
                  :word_end_big
                ]

  # ── Line-level grapheme helpers ──────────────────────────────────────────

  @spec line_graphemes(String.t()) :: {tuple(), tuple()}
  defp line_graphemes(line_text), do: Helpers.graphemes_with_byte_offsets(line_text)

  @spec byte_col_to_gidx(tuple(), non_neg_integer()) :: non_neg_integer()
  defp byte_col_to_gidx(bos, byte_col), do: Helpers.byte_offset_to_grapheme_index(bos, byte_col)

  @spec gidx_to_byte_col(tuple(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp gidx_to_byte_col(bos, gidx, lbs), do: Helpers.grapheme_index_to_byte_offset(bos, gidx, lbs)

  # Position at a grapheme index within a known line.
  @spec pos_at(non_neg_integer(), tuple(), non_neg_integer(), non_neg_integer()) :: position()
  defp pos_at(line_num, bos, gidx, lbs), do: {line_num, gidx_to_byte_col(bos, gidx, lbs)}

  # Clamp byte_col to valid grapheme index for a line with `total` graphemes.
  @spec clamped_gidx(tuple(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp clamped_gidx(bos, col, total), do: min(byte_col_to_gidx(bos, col), total - 1)

  # ── Scanning primitives (line-local, returns index up to `total`) ────────

  @spec skip_ws(tuple(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp skip_ws(_gs, idx, total) when idx >= total, do: total

  defp skip_ws(gs, idx, total) do
    if Helpers.whitespace?(elem(gs, idx)),
      do: skip_ws(gs, idx + 1, total),
      else: idx
  end

  @spec run_end(tuple(), non_neg_integer(), non_neg_integer(), :word | :punctuation) ::
          non_neg_integer()
  defp run_end(gs, idx, max, :word) do
    next = idx + 1

    if next <= max and Helpers.word_char?(elem(gs, next)),
      do: run_end(gs, next, max, :word),
      else: idx
  end

  defp run_end(gs, idx, max, :punctuation) do
    next = idx + 1

    if next <= max do
      g = elem(gs, next)

      if not Helpers.word_char?(g) and not Helpers.whitespace?(g),
        do: run_end(gs, next, max, :punctuation),
        else: idx
    else
      idx
    end
  end

  @spec backward_non_ws(tuple(), integer()) :: integer()
  defp backward_non_ws(_gs, idx) when idx < 0, do: -1

  defp backward_non_ws(gs, idx) do
    if Helpers.whitespace?(elem(gs, idx)),
      do: backward_non_ws(gs, idx - 1),
      else: idx
  end

  @spec run_start_at(tuple(), non_neg_integer()) :: non_neg_integer()
  defp run_start_at(gs, idx) do
    run_start(gs, idx, Helpers.classify_char(elem(gs, idx)))
  end

  @spec run_start(tuple(), non_neg_integer(), :word | :punctuation | :whitespace) ::
          non_neg_integer()
  defp run_start(gs, idx, :word) do
    if idx > 0 and Helpers.word_char?(elem(gs, idx - 1)),
      do: run_start(gs, idx - 1, :word),
      else: idx
  end

  defp run_start(gs, idx, :punctuation) do
    prev = idx - 1

    if prev >= 0 do
      g = elem(gs, prev)

      if not Helpers.word_char?(g) and not Helpers.whitespace?(g),
        do: run_start(gs, prev, :punctuation),
        else: idx
    else
      idx
    end
  end

  defp run_start(_gs, idx, :whitespace), do: idx

  @spec big_run_start(tuple(), non_neg_integer()) :: non_neg_integer()
  defp big_run_start(gs, idx) do
    if idx > 0 and not Helpers.whitespace?(elem(gs, idx - 1)),
      do: big_run_start(gs, idx - 1),
      else: idx
  end

  @spec big_run_end(tuple(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp big_run_end(gs, idx, max) do
    next = idx + 1

    if next <= max and not Helpers.whitespace?(elem(gs, next)),
      do: big_run_end(gs, next, max),
      else: idx
  end

  # ── Forward word starts ──────────────────────────────────────────────────

  @spec move_forward(Readable.t(), position(), forward_policy()) :: position()
  defp move_forward(buf, pos, policy) do
    case move_forward_result(buf, pos, policy) do
      {target, _status} -> target
      nil -> pos
    end
  end

  @spec move_forward_result(Readable.t(), position(), forward_policy()) ::
          {position(), :found | :line_end} | nil
  defp move_forward_result(buf, {line, col} = pos, policy) do
    case Readable.line_at(buf, line) do
      nil ->
        {pos, :line_end}

      "" ->
        scan_next_lines_result(buf, line + 1, nil, 0, policy)

      text ->
        target = min(col, byte_size(text) - 1)

        case scan_from_cursor(text, 0, target, policy) do
          {:found, next_col} -> {{line, next_col}, :found}
          {:line_end, last_col} -> scan_next_lines_result(buf, line + 1, line, last_col, policy)
        end
    end
  end

  # Walk from the start so a byte inside a grapheme still uses that whole grapheme.
  @spec scan_from_cursor(String.t(), non_neg_integer(), non_neg_integer(), forward_policy()) ::
          forward_scan()
  defp scan_from_cursor(text, col, target, policy) do
    {grapheme, rest} = String.next_grapheme(text)
    next_col = col + byte_size(grapheme)

    if next_col <= target do
      scan_from_cursor(rest, next_col, target, policy)
    else
      scan_forward_line(rest, next_col, col, policy, forward_class(grapheme, policy))
    end
  end

  @spec scan_forward_line(
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          forward_policy(),
          forward_class()
        ) :: forward_scan()
  defp scan_forward_line("", _col, last_col, _policy, _run), do: {:line_end, last_col}

  defp scan_forward_line(text, col, _last_col, policy, run) do
    {grapheme, rest} = String.next_grapheme(text)
    class = forward_class(grapheme, policy)

    if class == run or class == :whitespace do
      scan_forward_line(rest, col + byte_size(grapheme), col, policy, class)
    else
      {:found, col}
    end
  end

  @spec forward_class(String.t(), forward_policy()) :: forward_class()
  defp forward_class(grapheme, :word), do: Helpers.classify_char(grapheme)

  defp forward_class(grapheme, :big_word) do
    if Helpers.whitespace?(grapheme), do: :whitespace, else: :word
  end

  @spec scan_next_lines_result(
          Readable.t(),
          non_neg_integer(),
          non_neg_integer() | nil,
          non_neg_integer(),
          forward_policy()
        ) :: {position(), :found | :line_end} | nil
  defp scan_next_lines_result(buf, line, last_line, last_col, policy) do
    case Readable.line_at(buf, line) do
      nil when is_nil(last_line) ->
        nil

      nil ->
        {{last_line, last_col}, :line_end}

      "" ->
        scan_next_lines_result(buf, line + 1, last_line, last_col, policy)

      text ->
        case scan_forward_line(text, 0, 0, policy, :whitespace) do
          {:found, col} ->
            {{line, col}, :found}

          {:line_end, _col} when is_nil(last_line) ->
            scan_next_lines_result(buf, line + 1, nil, 0, policy)

          {:line_end, col} ->
            scan_next_lines_result(buf, line + 1, line, col, policy)
        end
    end
  end

  # ── Cross-line helpers ───────────────────────────────────────────────────

  @spec find_prev_word_start(Readable.t(), integer()) :: position()
  defp find_prev_word_start(_buf, line_num) when line_num < 0, do: {0, 0}

  defp find_prev_word_start(buf, line_num) do
    case Readable.line_at(buf, line_num) do
      nil -> {0, 0}
      line_text -> last_word_start_on_line(buf, line_num, line_text, &find_prev_word_start/2)
    end
  end

  @spec last_word_start_on_line(
          Readable.t(),
          integer(),
          String.t(),
          (Readable.t(), integer() -> position())
        ) :: position()
  defp last_word_start_on_line(buf, line_num, line_text, fallback_fn) do
    {gs, bos} = line_graphemes(line_text)
    total = tuple_size(gs)
    non_ws = if total > 0, do: backward_non_ws(gs, total - 1), else: -1

    if non_ws < 0 do
      fallback_fn.(buf, line_num - 1)
    else
      pos_at(line_num, bos, run_start_at(gs, non_ws), byte_size(line_text))
    end
  end

  @spec find_prev_big_word_start(Readable.t(), integer()) :: position()
  defp find_prev_big_word_start(_buf, line_num) when line_num < 0, do: {0, 0}

  defp find_prev_big_word_start(buf, line_num) do
    case Readable.line_at(buf, line_num) do
      nil -> {0, 0}
      line_text -> last_big_word_start_on_line(buf, line_num, line_text)
    end
  end

  @spec last_big_word_start_on_line(Readable.t(), integer(), String.t()) :: position()
  defp last_big_word_start_on_line(buf, line_num, line_text) do
    {gs, bos} = line_graphemes(line_text)
    total = tuple_size(gs)
    non_ws = if total > 0, do: backward_non_ws(gs, total - 1), else: -1

    if non_ws < 0 do
      find_prev_big_word_start(buf, line_num - 1)
    else
      pos_at(line_num, bos, big_run_start(gs, non_ws), byte_size(line_text))
    end
  end

  @spec find_word_end_from(Readable.t(), non_neg_integer(), position()) :: position()
  defp find_word_end_from(buf, line_num, fallback) do
    case Readable.line_at(buf, line_num) do
      nil -> fallback
      line_text -> word_end_on_line(buf, line_num, line_text, fallback)
    end
  end

  @spec word_end_on_line(Readable.t(), non_neg_integer(), String.t(), position()) :: position()
  defp word_end_on_line(buf, line_num, line_text, fallback) do
    {gs, bos} = line_graphemes(line_text)
    total = tuple_size(gs)
    first = skip_ws(gs, 0, total)

    if first >= total do
      find_word_end_from(buf, line_num + 1, fallback)
    else
      class = Helpers.classify_char(elem(gs, first))
      pos_at(line_num, bos, run_end(gs, first, total - 1, class), byte_size(line_text))
    end
  end

  @spec find_big_word_end_from(Readable.t(), non_neg_integer(), position()) :: position()
  defp find_big_word_end_from(buf, line_num, fallback) do
    case Readable.line_at(buf, line_num) do
      nil -> fallback
      line_text -> big_word_end_on_line(buf, line_num, line_text, fallback)
    end
  end

  @spec big_word_end_on_line(Readable.t(), non_neg_integer(), String.t(), position()) ::
          position()
  defp big_word_end_on_line(buf, line_num, line_text, fallback) do
    {gs, bos} = line_graphemes(line_text)
    total = tuple_size(gs)
    first = skip_ws(gs, 0, total)

    if first >= total do
      find_big_word_end_from(buf, line_num + 1, fallback)
    else
      pos_at(line_num, bos, big_run_end(gs, first, total - 1), byte_size(line_text))
    end
  end

  @type operator_action :: :change | :delete | :yank
  @type operator_motion ::
          :word_forward
          | :word_forward_big
          | :word_backward
          | :word_backward_big
          | :word_end
          | :word_end_big

  @spec operator_range(
          Readable.t(),
          position(),
          operator_action(),
          operator_motion(),
          pos_integer()
        ) :: operator_range()
  def operator_range(buf, origin, action, motion, count) do
    case motion do
      :word_forward -> forward_operator_range(buf, origin, action, :word, count)
      :word_forward_big -> forward_operator_range(buf, origin, action, :big_word, count)
      :word_backward -> backward_operator_range(buf, origin, :word, count)
      :word_backward_big -> backward_operator_range(buf, origin, :big_word, count)
      :word_end -> ending_operator_range(buf, origin, action, :word, count)
      :word_end_big -> ending_operator_range(buf, origin, action, :big_word, count)
    end
  end

  defp forward_operator_range(buf, origin, :change, policy, count) do
    if whitespace_at?(buf, origin) do
      repeated_forward(buf, origin, policy, count)
    else
      first = operator_word_end(buf, origin, policy)
      {_status, target} = repeated_ending(buf, first, policy, count - 1)
      charwise_range(origin, target)
    end
  end

  defp forward_operator_range(buf, origin, action, policy, count) do
    repeated_forward(buf, origin, policy, count)
    |> maybe_promote_delete_range(buf, action)
  end

  defp repeated_forward(buf, origin, policy, count) do
    {target, status} = repeat_forward(buf, origin, policy, count)

    endpoint = if status == :found, do: previous_position(buf, target), else: target
    charwise_range(origin, endpoint)
  end

  defp maybe_promote_delete_range(
         {:charwise, {first_line, first_col}, {last_line, last_col}} = range,
         buf,
         action
       ) do
    whole_lines? =
      first_line < last_line and blank_prefix?(buf, first_line, first_col) and
        blank_suffix?(buf, last_line, last_col)

    empty_line? = first_line == last_line and line_empty?(buf, first_line)

    cond do
      action == :delete and (whole_lines? or empty_line?) ->
        {:linewise, first_line, last_line}

      action == :yank and line_empty?(buf, last_line) ->
        {:linewise, first_line, last_line}

      true ->
        range
    end
  end

  defp maybe_promote_delete_range(range, _buf, _action), do: range

  defp line_empty?(buf, line), do: Readable.line_at(buf, line) == ""

  defp blank_prefix?(buf, line, col) do
    text = Readable.line_at(buf, line) || ""
    prefix = binary_part(text, 0, min(col, byte_size(text)))
    String.graphemes(prefix) |> Enum.all?(&Helpers.whitespace?/1)
  end

  defp blank_suffix?(buf, line, col) do
    text = Readable.line_at(buf, line) || ""

    suffix =
      if col < byte_size(text) do
        {grapheme, rest} = String.next_grapheme(binary_part(text, col, byte_size(text) - col))
        _ = grapheme
        rest
      else
        ""
      end

    String.graphemes(suffix) |> Enum.all?(&Helpers.whitespace?/1)
  end

  defp repeat_forward(buf, cursor, policy, 1), do: operator_forward_result(buf, cursor, policy)

  defp repeat_forward(buf, cursor, policy, count) do
    case operator_forward_result(buf, cursor, policy) do
      {target, :line_end} -> {target, :line_end}
      {target, :found} -> repeat_forward(buf, target, policy, count - 1)
    end
  end

  defp operator_forward_result(buf, {line, col} = pos, policy) do
    case Readable.line_at(buf, line) do
      nil ->
        {pos, :line_end}

      "" ->
        {pos, :line_end}

      text ->
        target = min(col, byte_size(text) - 1)

        case scan_from_cursor(text, 0, target, policy) do
          {:found, next_col} ->
            {{line, next_col}, :found}

          {:line_end, last_col} ->
            operator_forward_line_end(buf, line, text, target, last_col, policy)
        end
    end
  end

  defp operator_forward_line_end(buf, line, text, target, last_col, policy) do
    {gs, bos} = line_graphemes(text)
    g_idx = byte_col_to_gidx(bos, target)

    if nonblank_before?(gs, g_idx) do
      {{line, last_col}, :line_end}
    else
      operator_forward_next_line(buf, line + 1, policy, {line, last_col})
    end
  end

  defp operator_forward_next_line(buf, line, policy, fallback) do
    case Readable.line_at(buf, line) do
      nil ->
        {fallback, :line_end}

      "" ->
        {{line, 0}, :found}

      text ->
        case scan_forward_line(text, 0, 0, policy, :whitespace) do
          {:found, col} ->
            {{line, col}, :found}

          {:line_end, _} ->
            {{line, 0}, :found}
        end
    end
  end

  defp nonblank_before?(_gs, 0), do: false

  defp nonblank_before?(gs, g_idx) do
    Enum.any?(0..(g_idx - 1), &(not Helpers.whitespace?(elem(gs, &1))))
  end

  defp repeated_ending(_buf, target, _policy, 0), do: {:landed, target}

  defp repeated_ending(buf, target, policy, count) do
    next = if policy == :word, do: word_end(buf, target), else: word_end_big(buf, target)

    if next == target do
      {:saturated, target}
    else
      repeated_ending(buf, next, policy, count - 1)
    end
  end

  defp ending_operator_range(buf, origin, action, policy, count) do
    target = if policy == :word, do: word_end(buf, origin), else: word_end_big(buf, origin)
    {_status, target} = repeated_ending(buf, target, policy, count - 1)

    charwise_range(origin, target)
    |> maybe_promote_delete_range(buf, action)
  end

  defp backward_operator_range(buf, origin, policy, count) do
    first =
      if policy == :word, do: word_backward(buf, origin), else: word_backward_big(buf, origin)

    if first == origin do
      :no_motion
    else
      target = repeat_backward(buf, first, policy, count - 1)
      backward_range(buf, origin, target)
    end
  end

  defp repeat_backward(_buf, target, _policy, 0), do: target

  defp repeat_backward(buf, target, policy, count) do
    next =
      if policy == :word, do: word_backward(buf, target), else: word_backward_big(buf, target)

    if next == target, do: target, else: repeat_backward(buf, next, policy, count - 1)
  end

  defp backward_range(buf, origin, target) do
    last = previous_position(buf, origin)
    {first, endpoint} = sort_positions(target, last)

    if elem(origin, 1) == 0 and elem(target, 0) < elem(origin, 0) and
         elem(target, 1) <= first_nonblank_col(buf, elem(target, 0)) do
      {:linewise, elem(target, 0), elem(origin, 0) - 1}
    else
      charwise_range(first, endpoint)
    end
  end

  defp charwise_range(first, last), do: {:charwise, first, last}

  defp sort_positions(first, second) do
    if first <= second, do: {first, second}, else: {second, first}
  end

  defp previous_position(_buf, {0, 0}), do: {0, 0}

  defp previous_position(buf, {line, col}) when col > 0 do
    text = Readable.line_at(buf, line) || ""
    {line, Unicode.prev_grapheme_byte_offset(text, col)}
  end

  defp previous_position(buf, {line, 0}) do
    previous_line = max(line - 1, 0)
    text = Readable.line_at(buf, previous_line) || ""
    {previous_line, Unicode.last_grapheme_byte_offset(text)}
  end

  defp whitespace_at?(buf, {line, col}) do
    case Readable.line_at(buf, line) do
      text when is_binary(text) and col < byte_size(text) ->
        {grapheme, _rest} = String.next_grapheme(binary_part(text, col, byte_size(text) - col))
        Helpers.whitespace?(grapheme)

      _ ->
        false
    end
  end

  defp first_nonblank_col(buf, line) do
    text = Readable.line_at(buf, line) || ""
    {gs, bos} = line_graphemes(text)
    idx = skip_ws(gs, 0, tuple_size(gs))
    if idx < tuple_size(gs), do: elem(bos, idx), else: 0
  end

  # ── Public API ───────────────────────────────────────────────────────────

  # ── word_forward (w) ──────────────────────────────────────────────────────

  @doc """
  Move forward to the start of the next word (Vim's `w`).

  ## Examples

      iex> buf = Minga.Buffer.Document.new("hello world")
      iex> Minga.Editing.Motion.Word.word_forward(buf, {0, 0})
      {0, 6}
  """
  @spec word_forward(Readable.t(), position()) :: position()
  def word_forward(buf, pos), do: move_forward(buf, pos, :word)

  # ── word_backward (b) ─────────────────────────────────────────────────────

  @doc """
  Move backward to the start of the previous word (Vim's `b`).

  ## Examples

      iex> buf = Minga.Buffer.Document.new("hello world")
      iex> Minga.Editing.Motion.Word.word_backward(buf, {0, 6})
      {0, 0}
  """
  @spec word_backward(Readable.t(), position()) :: position()
  def word_backward(_buf, {0, 0}), do: {0, 0}

  def word_backward(buf, {line, col} = pos) do
    case Readable.line_at(buf, line) do
      nil -> pos
      line_text -> do_word_backward(buf, line, col, line_text)
    end
  end

  @spec do_word_backward(Readable.t(), non_neg_integer(), non_neg_integer(), String.t()) ::
          position()
  defp do_word_backward(buf, line, col, line_text) do
    {gs, bos} = line_graphemes(line_text)
    total = tuple_size(gs)
    g_idx = if total > 0, do: clamped_gidx(bos, col, total), else: 0

    if total == 0 or g_idx == 0 do
      find_prev_word_start(buf, line - 1)
    else
      backward_word_on_line(buf, line, gs, bos, g_idx, byte_size(line_text))
    end
  end

  @spec backward_word_on_line(
          Readable.t(),
          non_neg_integer(),
          tuple(),
          tuple(),
          non_neg_integer(),
          non_neg_integer()
        ) :: position()
  defp backward_word_on_line(buf, line, gs, bos, g_idx, lbs) do
    non_ws = backward_non_ws(gs, g_idx - 1)

    if non_ws < 0,
      do: find_prev_word_start(buf, line - 1),
      else: pos_at(line, bos, run_start_at(gs, non_ws), lbs)
  end

  # ── word_end (e) ──────────────────────────────────────────────────────────

  @doc """
  Move to the end of the current or next word (Vim's `e`).

  ## Examples

      iex> buf = Minga.Buffer.Document.new("hello world")
      iex> Minga.Editing.Motion.Word.word_end(buf, {0, 0})
      {0, 4}
  """
  @spec word_end(Readable.t(), position()) :: position()
  def word_end(buf, {line, col} = pos) do
    case Readable.line_at(buf, line) do
      nil -> pos
      line_text -> do_word_end(buf, line, col, pos, line_text)
    end
  end

  @spec do_word_end(
          Readable.t(),
          non_neg_integer(),
          non_neg_integer(),
          position(),
          String.t()
        ) :: position()
  defp do_word_end(buf, line, col, pos, line_text) do
    {gs, bos} = line_graphemes(line_text)
    total = tuple_size(gs)

    if total == 0 do
      find_word_end_from(buf, line + 1, pos)
    else
      start = clamped_gidx(bos, col, total) + 1
      find_end_after(buf, line, gs, bos, start, total, pos, byte_size(line_text))
    end
  end

  @spec find_end_after(
          Readable.t(),
          non_neg_integer(),
          tuple(),
          tuple(),
          non_neg_integer(),
          non_neg_integer(),
          position(),
          non_neg_integer()
        ) :: position()
  defp find_end_after(buf, line, _gs, _bos, start, total, pos, _lbs) when start >= total do
    find_word_end_from(buf, line + 1, pos)
  end

  defp find_end_after(buf, line, gs, bos, start, total, pos, lbs) do
    after_ws = skip_ws(gs, start, total)

    if after_ws >= total do
      find_word_end_from(buf, line + 1, pos)
    else
      class = Helpers.classify_char(elem(gs, after_ws))
      pos_at(line, bos, run_end(gs, after_ws, total - 1, class), lbs)
    end
  end

  @spec operator_word_end(Readable.t(), position(), forward_policy()) :: position()
  defp operator_word_end(buf, {line, col} = pos, policy) do
    case Readable.line_at(buf, line) do
      nil -> pos
      line_text -> operator_word_end_on_line(buf, line, col, pos, policy, line_text)
    end
  end

  @spec operator_word_end_on_line(
          Readable.t(),
          non_neg_integer(),
          non_neg_integer(),
          position(),
          forward_policy(),
          String.t()
        ) :: position()
  defp operator_word_end_on_line(buf, line, col, pos, policy, line_text) do
    {gs, bos} = line_graphemes(line_text)
    total = tuple_size(gs)

    cond do
      total == 0 ->
        pos

      Helpers.whitespace?(elem(gs, clamped_gidx(bos, col, total))) ->
        move_forward(buf, pos, policy)

      true ->
        g_idx = clamped_gidx(bos, col, total)
        end_idx = operator_word_end_index(gs, g_idx, total - 1, policy)
        pos_at(line, bos, end_idx, byte_size(line_text))
    end
  end

  @spec operator_word_end_index(tuple(), non_neg_integer(), non_neg_integer(), forward_policy()) ::
          non_neg_integer()
  defp operator_word_end_index(gs, g_idx, last_idx, :word) do
    run_end(gs, g_idx, last_idx, Helpers.classify_char(elem(gs, g_idx)))
  end

  defp operator_word_end_index(gs, g_idx, last_idx, :big_word),
    do: big_run_end(gs, g_idx, last_idx)

  # ── word_forward_big (W) ──────────────────────────────────────────────────

  @doc """
  Move forward to the start of the next WORD (Vim's `W`).

  ## Examples

      iex> buf = Minga.Buffer.Document.new("foo.bar baz")
      iex> Minga.Editing.Motion.Word.word_forward_big(buf, {0, 0})
      {0, 8}
  """
  @spec word_forward_big(Readable.t(), position()) :: position()
  def word_forward_big(buf, pos), do: move_forward(buf, pos, :big_word)

  # ── word_backward_big (B) ─────────────────────────────────────────────────

  @doc """
  Move backward to the start of the previous WORD (Vim's `B`).

  ## Examples

      iex> buf = Minga.Buffer.Document.new("foo.bar baz")
      iex> Minga.Editing.Motion.Word.word_backward_big(buf, {0, 8})
      {0, 0}
  """
  @spec word_backward_big(Readable.t(), position()) :: position()
  def word_backward_big(_buf, {0, 0}), do: {0, 0}

  def word_backward_big(buf, {line, col} = pos) do
    case Readable.line_at(buf, line) do
      nil -> pos
      line_text -> do_word_backward_big(buf, line, col, line_text)
    end
  end

  @spec do_word_backward_big(Readable.t(), non_neg_integer(), non_neg_integer(), String.t()) ::
          position()
  defp do_word_backward_big(buf, line, col, line_text) do
    {gs, bos} = line_graphemes(line_text)
    total = tuple_size(gs)
    g_idx = if total > 0, do: clamped_gidx(bos, col, total), else: 0

    if total == 0 or g_idx == 0 do
      find_prev_big_word_start(buf, line - 1)
    else
      backward_big_word_on_line(buf, line, gs, bos, g_idx, byte_size(line_text))
    end
  end

  @spec backward_big_word_on_line(
          Readable.t(),
          non_neg_integer(),
          tuple(),
          tuple(),
          non_neg_integer(),
          non_neg_integer()
        ) :: position()
  defp backward_big_word_on_line(buf, line, gs, bos, g_idx, lbs) do
    non_ws = backward_non_ws(gs, g_idx - 1)

    if non_ws < 0,
      do: find_prev_big_word_start(buf, line - 1),
      else: pos_at(line, bos, big_run_start(gs, non_ws), lbs)
  end

  # ── word_end_big (E) ──────────────────────────────────────────────────────

  @doc """
  Move to the end of the current or next WORD (Vim's `E`).

  ## Examples

      iex> buf = Minga.Buffer.Document.new("foo.bar baz")
      iex> Minga.Editing.Motion.Word.word_end_big(buf, {0, 0})
      {0, 6}
  """
  @spec word_end_big(Readable.t(), position()) :: position()
  def word_end_big(buf, {line, col} = pos) do
    case Readable.line_at(buf, line) do
      nil -> pos
      line_text -> do_word_end_big(buf, line, col, pos, line_text)
    end
  end

  @spec do_word_end_big(
          Readable.t(),
          non_neg_integer(),
          non_neg_integer(),
          position(),
          String.t()
        ) :: position()
  defp do_word_end_big(buf, line, col, pos, line_text) do
    {gs, bos} = line_graphemes(line_text)
    total = tuple_size(gs)

    if total == 0 do
      find_big_word_end_from(buf, line + 1, pos)
    else
      start = clamped_gidx(bos, col, total) + 1
      find_big_end_after(buf, line, gs, bos, start, total, pos, byte_size(line_text))
    end
  end

  @spec find_big_end_after(
          Readable.t(),
          non_neg_integer(),
          tuple(),
          tuple(),
          non_neg_integer(),
          non_neg_integer(),
          position(),
          non_neg_integer()
        ) :: position()
  defp find_big_end_after(buf, line, _gs, _bos, start, total, pos, _lbs) when start >= total do
    find_big_word_end_from(buf, line + 1, pos)
  end

  defp find_big_end_after(buf, line, gs, bos, start, total, pos, lbs) do
    after_ws = skip_ws(gs, start, total)

    if after_ws >= total do
      find_big_word_end_from(buf, line + 1, pos)
    else
      pos_at(line, bos, big_run_end(gs, after_ws, total - 1), lbs)
    end
  end
end
