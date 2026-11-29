defmodule MingaEditor.RenderModel.Window.RowLayout do
  @moduledoc """
  Every row each source line shows in an unwrapped window.

  A visible line shows a display group: the virtual lines above it, then its own row (or, for the first line of a
  closed fold, the fold's header), then the virtual lines below it. A line a closed fold hides shows nothing, and
  neither do the virtual lines anchored on it. Every other line has exactly one row of its own.

  The layout is built from the folds `MingaEditor.DisplayMap.closed_folds/2` merges and a sparse
  index of the visible lines that carry virtual lines, so building it and every query cost the number of folds and
  decorated lines, never the size of the document. Each query is logarithmic in those numbers.

  Ranks count rows from the top of the document. The row that carries a line's count is its own row or its fold's
  header; the rows above it in its group come first.

  Block decorations are not rows of this layout: a window that shows one is laid out by `MingaEditor.DisplayMap`.
  """

  alias Minga.Core.Decorations
  alias Minga.Core.Decorations.VirtualText
  alias MingaEditor.DisplayMap
  alias MingaEditor.FoldMap
  alias MingaEditor.RenderModel.Window.FoldSplices

  @enforce_keys [:folds, :decorated, :total_rows]
  defstruct folds: {}, decorated: {}, total_rows: 0

  # One closed fold: its first and last line, and the lines the folds before it hide.
  @typep fold_entry ::
           {first :: non_neg_integer(), last :: non_neg_integer(),
            hidden_before :: non_neg_integer()}

  # One visible line with virtual lines: the line, its index among visible lines, its rows above and below in
  # display order with their counts, and the virtual rows of the decorated lines before it.
  @typep decorated_entry ::
           {line :: non_neg_integer(), visible :: non_neg_integer(), above :: [VirtualText.t()],
            above_count :: non_neg_integer(), below :: [VirtualText.t()],
            below_count :: non_neg_integer(), extra_before :: non_neg_integer()}

  @type t :: %__MODULE__{folds: tuple(), decorated: tuple(), total_rows: non_neg_integer()}

  @typedoc "What a line shows: its own row, a fold header that also stands for `hidden` lines, or nothing."
  @type role :: :line | {:header, hidden :: pos_integer()} | :hidden

  @typedoc "The role of a line that shows rows."
  @type visible_role :: :line | {:header, hidden :: pos_integer()}

  @typedoc "A visible line's display group: the virtual lines above it, its own row, the virtual lines below it."
  @type group :: {above :: [VirtualText.t()], visible_role(), below :: [VirtualText.t()]}

  @typedoc """
  Where a row sits in its line's display group: the line's own row (or header), or the `k`th row, from 0, of the
  run above or below it.
  """
  @type group_row :: :source_head | {:above, non_neg_integer()} | {:below, non_neg_integer()}

  @typedoc "One virtual line's content: its styled segments and its priority. Never its id."
  @type virtual_content :: {[VirtualText.segment()], integer()}

  @typedoc "What a line's rows show, independent of decoration ids, so equal content gives an equal term."
  @type signature :: {[virtual_content()], visible_role(), [virtual_content()]} | :hidden

  @doc """
  Builds the layout of an unwrapped window from its fold map, its buffer's decorations, and the buffer's line
  count.

  Raises `ArgumentError` when the decorations hold a block decoration, because block rows are not part of this
  layout.
  """
  @spec new(FoldMap.t(), Decorations.t(), non_neg_integer()) :: t()
  def new(%FoldMap{}, %Decorations{block_decorations: [_ | _]}, _total_lines) do
    raise ArgumentError, "a row layout cannot hold block decorations"
  end

  def new(%FoldMap{} = fold_map, %Decorations{} = decorations, total_lines)
      when is_integer(total_lines) and total_lines >= 0 do
    folds = fold_entries(DisplayMap.closed_folds(fold_map, decorations))
    {decorated, extra} = decorated_entries(folds, decorations, total_lines)

    %__MODULE__{
      folds: folds,
      decorated: decorated,
      total_rows: visible_lines(folds, total_lines) + extra
    }
  end

  # A fold may run past the last line, or start past it, when its range is older than an edit. Only lines the
  # document has are hidden, so the count is the last line's visible index plus one.
  @spec visible_lines(tuple(), non_neg_integer()) :: non_neg_integer()
  defp visible_lines(_folds, 0), do: 0
  defp visible_lines(folds, total_lines), do: visible_index(folds, total_lines - 1) + 1

  @spec fold_entries([FoldSplices.fold()]) :: tuple()
  defp fold_entries(folds) do
    {entries, _hidden} =
      Enum.map_reduce(folds, 0, fn {first, last}, hidden ->
        {{first, last, hidden}, hidden + last - first}
      end)

    List.to_tuple(entries)
  end

  @spec decorated_entries(tuple(), Decorations.t(), non_neg_integer()) ::
          {tuple(), non_neg_integer()}
  defp decorated_entries(_folds, %Decorations{virtual_texts: []}, _total_lines), do: {{}, 0}

  defp decorated_entries(
         folds,
         %Decorations{virtual_texts: virtual_texts} = decorations,
         total_lines
       ) do
    cached = Decorations.build_vt_line_cache(decorations)

    lines =
      for %VirtualText{anchor: {line, _col}, placement: placement} <- virtual_texts,
          placement in [:above, :below],
          line < total_lines,
          uniq: true,
          do: line

    {entries, extra} =
      lines
      |> Enum.sort()
      |> Enum.reject(&(search_role(folds, &1) == :hidden))
      |> Enum.map_reduce(0, fn line, extra ->
        {above, below} = Decorations.virtual_lines_for_line(cached, line)
        above_count = length(above)
        below_count = length(below)
        entry = {line, visible_index(folds, line), above, above_count, below, below_count, extra}
        {entry, extra + above_count + below_count}
      end)

    {List.to_tuple(entries), extra}
  end

  @doc """
  The layout of a window with no closed fold and no virtual line, for callers that ask only about folds and roles.

  It does not know the document's length, so `total_rows/1` is 0 and `row_at/2` answers `nil`. Use `new/3` when
  ranks are needed.
  """
  @spec none() :: t()
  def none, do: %__MODULE__{folds: {}, decorated: {}, total_rows: 0}

  @doc "Returns true when every line has exactly one row: no fold is closed and no line has a virtual line."
  @spec uniform?(t()) :: boolean()
  def uniform?(%__MODULE__{folds: {}, decorated: {}}), do: true
  def uniform?(%__MODULE__{}), do: false

  @doc "Returns the closed folds as `{first_line, last_line}`, ascending and disjoint."
  @spec folds(t()) :: [FoldSplices.fold()]
  def folds(%__MODULE__{folds: folds}),
    do: for({first, last, _hidden} <- Tuple.to_list(folds), do: {first, last})

  @doc "Returns what `line` shows."
  @spec role(t(), non_neg_integer()) :: role()
  def role(%__MODULE__{folds: folds}, line) when is_integer(line) and line >= 0,
    do: search_role(folds, line)

  @doc "Returns the rows a visible line shows, or `:hidden` for a line a closed fold hides."
  @spec group(t(), non_neg_integer()) :: group() | :hidden
  def group(%__MODULE__{folds: folds, decorated: decorated}, line)
      when is_integer(line) and line >= 0 do
    case search_role(folds, line) do
      :hidden ->
        :hidden

      role ->
        case decorated_at(decorated, line) do
          {^line, _visible, above, _, below, _, _} -> {above, role, below}
          _ -> {[], role, []}
        end
    end
  end

  @doc """
  Returns what a line's rows show, as a term that depends only on content: each virtual line's segments and
  priority, never its id. A hidden line's signature is `:hidden`.
  """
  @spec signature(t(), non_neg_integer()) :: signature()
  def signature(layout, line) do
    case group(layout, line) do
      :hidden -> :hidden
      {above, role, below} -> {Enum.map(above, &content/1), role, Enum.map(below, &content/1)}
    end
  end

  @spec content(VirtualText.t()) :: virtual_content()
  defp content(%VirtualText{segments: segments, priority: priority}), do: {segments, priority}

  @doc "Returns the number of rows in the window's whole document."
  @spec total_rows(t()) :: non_neg_integer()
  def total_rows(%__MODULE__{total_rows: total_rows}), do: total_rows

  @doc """
  Returns the rank of the row that carries `line`'s count: the line's own row, or its closed fold's header. A line
  a closed fold hides answers with its fold's header.
  """
  @spec line_rank(t(), non_neg_integer()) :: non_neg_integer()
  def line_rank(%__MODULE__{folds: folds, decorated: decorated}, line)
      when is_integer(line) and line >= 0 do
    head = header_line(folds, line)
    visible_index(folds, head) + rows_before_head(decorated, head)
  end

  @doc """
  Returns the rank of the first row of `line`'s display group, the first of the virtual lines above it. A line a
  closed fold hides answers with its fold header's group.
  """
  @spec group_start(t(), non_neg_integer()) :: non_neg_integer()
  def group_start(%__MODULE__{folds: folds, decorated: decorated}, line)
      when is_integer(line) and line >= 0 do
    head = header_line(folds, line)
    visible_index(folds, head) + extra_before(decorated, head)
  end

  @doc """
  Returns the line whose display group holds the row at `rank`, and where in the group the row sits, or `nil` past
  the last row.
  """
  @spec row_at(t(), non_neg_integer()) :: {non_neg_integer(), group_row()} | nil
  def row_at(%__MODULE__{total_rows: total_rows}, rank)
      when is_integer(rank) and rank >= total_rows,
      do: nil

  def row_at(%__MODULE__{folds: folds, decorated: decorated}, rank)
      when is_integer(rank) and rank >= 0 do
    case search_group_start(decorated, rank, 0, tuple_size(decorated) - 1, nil) do
      nil ->
        {line_at_visible(folds, rank), :source_head}

      {line, visible, _above, above_count, _below, below_count, extra} ->
        offset = rank - visible - extra

        cond do
          offset < above_count -> {line, {:above, offset}}
          offset == above_count -> {line, :source_head}
          offset <= above_count + below_count -> {line, {:below, offset - above_count - 1}}
          true -> {line_at_visible(folds, rank - extra - above_count - below_count), :source_head}
        end
    end
  end

  # ── Folds ────────────────────────────────────────────────────────────────

  @spec search_role(tuple(), non_neg_integer()) :: role()
  defp search_role(folds, line) do
    case fold_at_or_before(folds, line) do
      {^line, last, _hidden} -> {:header, last - line}
      {_first, last, _hidden} when line <= last -> :hidden
      _ -> :line
    end
  end

  # The first line of the closed fold that holds `line`, or `line` itself.
  @spec header_line(tuple(), non_neg_integer()) :: non_neg_integer()
  defp header_line(folds, line) do
    case fold_at_or_before(folds, line) do
      {first, last, _hidden} when line <= last -> first
      _ -> line
    end
  end

  # A visible line's index among visible lines; a hidden line answers with its header's.
  # The same answer as `FoldMap.buffer_to_visible/2`.
  @spec visible_index(tuple(), non_neg_integer()) :: non_neg_integer()
  defp visible_index(folds, line) do
    case fold_at_or_before(folds, line) do
      nil -> line
      {first, last, hidden} when line <= last -> first - hidden
      {first, last, hidden} -> line - hidden - (last - first)
    end
  end

  # The line at a visible index: the inverse of `visible_index/2` on visible lines.
  @spec line_at_visible(tuple(), non_neg_integer()) :: non_neg_integer()
  defp line_at_visible(folds, visible) do
    case search_header(folds, visible, 0, tuple_size(folds) - 1, nil) do
      nil -> visible
      {first, _last, hidden} when visible == first - hidden -> first
      {first, last, hidden} -> visible + hidden + (last - first)
    end
  end

  # The last fold whose first line is at or before `line`.
  @spec fold_at_or_before(tuple(), non_neg_integer()) :: fold_entry() | nil
  defp fold_at_or_before(folds, line), do: search_fold(folds, line, 0, tuple_size(folds) - 1, nil)

  defp search_fold(_folds, _line, low, high, found) when low > high, do: found

  defp search_fold(folds, line, low, high, found) do
    middle = div(low + high, 2)

    case elem(folds, middle) do
      {first, _last, _hidden} = fold when first <= line ->
        search_fold(folds, line, middle + 1, high, fold)

      _fold ->
        search_fold(folds, line, low, middle - 1, found)
    end
  end

  # The last fold whose header's visible index is at or before `visible`.
  defp search_header(_folds, _visible, low, high, found) when low > high, do: found

  defp search_header(folds, visible, low, high, found) do
    middle = div(low + high, 2)

    case elem(folds, middle) do
      {first, _last, hidden} = fold when first - hidden <= visible ->
        search_header(folds, visible, middle + 1, high, fold)

      _fold ->
        search_header(folds, visible, low, middle - 1, found)
    end
  end

  # ── Virtual lines ────────────────────────────────────────────────────────

  # The virtual rows before the first row of a visible line's group.
  @spec extra_before(tuple(), non_neg_integer()) :: non_neg_integer()
  defp extra_before(decorated, line) do
    case decorated_at(decorated, line) do
      nil ->
        0

      {^line, _visible, _above, _, _below, _, extra} ->
        extra

      {_line, _visible, _above, above_count, _below, below_count, extra} ->
        extra + above_count + below_count
    end
  end

  # The virtual rows before the row that carries a visible line's count.
  @spec rows_before_head(tuple(), non_neg_integer()) :: non_neg_integer()
  defp rows_before_head(decorated, line) do
    case decorated_at(decorated, line) do
      {^line, _visible, _above, above_count, _below, _, extra} -> extra + above_count
      _ -> extra_before(decorated, line)
    end
  end

  # The last decorated line at or before `line`.
  @spec decorated_at(tuple(), non_neg_integer()) :: decorated_entry() | nil
  defp decorated_at(decorated, line),
    do: search_decorated(decorated, line, 0, tuple_size(decorated) - 1, nil)

  defp search_decorated(_decorated, _line, low, high, found) when low > high, do: found

  defp search_decorated(decorated, line, low, high, found) do
    middle = div(low + high, 2)

    case elem(decorated, middle) do
      {decorated_line, _, _, _, _, _, _} = entry when decorated_line <= line ->
        search_decorated(decorated, line, middle + 1, high, entry)

      _entry ->
        search_decorated(decorated, line, low, middle - 1, found)
    end
  end

  # The last decorated line whose group starts at or before `rank`.
  defp search_group_start(_decorated, _rank, low, high, found) when low > high, do: found

  defp search_group_start(decorated, rank, low, high, found) do
    middle = div(low + high, 2)

    case elem(decorated, middle) do
      {_line, visible, _, _, _, _, extra} = entry when visible + extra <= rank ->
        search_group_start(decorated, rank, middle + 1, high, entry)

      _entry ->
        search_group_start(decorated, rank, low, middle - 1, found)
    end
  end
end
