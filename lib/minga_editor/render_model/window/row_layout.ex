defmodule MingaEditor.RenderModel.Window.RowLayout do
  @moduledoc """
  Every row each source line shows in an unwrapped window, in two coordinate spaces.

  A visible line shows a display group: the virtual lines above it, then its own row (or, for the first line of a
  closed fold, the fold's header), then the virtual lines below it. A line a closed fold hides shows nothing, and
  neither do the virtual lines anchored on it. Every other line has exactly one row of its own.

  The layout is built from the folds `MingaEditor.DisplayMap.closed_folds/2` merges and sparse indexes of the lines
  that carry virtual lines, so building it and every query cost the number of folds and decorated lines, never the
  size of the document. Each query is logarithmic in those numbers.

  ## Visible ranks

  A visible rank counts the rows that show from the top of the document. The row that carries a line's count is its
  own row or its fold's header; the rows above it in its group come first. Scrolling, clamping, hit-testing and the
  viewport top work in visible ranks: `total_rows/1`, `line_rank/2`, `group_start/2`, `row_at/2`, `top_rank/3` and
  `put_top_rank/4`.

  Block decorations are not rows of this layout: a window that shows one is laid out by `MingaEditor.DisplayMap`.

  ## Store indices

  A resident store holds a row for every line, hidden or not, in fold-free order: for each line, the virtual lines
  above it, its own row, the virtual lines below it (docs/GUI_PROTOCOL.md, "Resident source lines"). The first line of
  a closed fold shows the fold's header in its own row's place. A store index is a position in that store, and the
  wire names rows by store index. `store_rows/1`, `store_line_index/2`, `store_group_start/2` and `store_index/2`
  answer in it, and `visible_rank/2` converts back.

  The rows a closed fold over `first..last` hides (`hidden_ranges/1`) run from the row after the header's rows below
  it up to the first row of line `last + 1`'s group, or the end of the store. A visible rank is a store index less the
  hidden rows before it.

  ## Wire groups

  A resident store groups rows the way the wire does: the row that carries a line's count starts a group, and the
  rows after it up to the next such row belong to it. Every line has a row that carries its count, so the rows line
  `n` owns in a store are its own row (or header), the rows below it, and the rows above line `n + 1`. Line 0 also
  owns the rows above it, the leading run. `store_wire_group/2` answers that, and a line splice for `n` replaces
  exactly those rows. A fold that opens or closes changes only its first line's head, so it is a one-row splice.

  `wire_group/2` is the same grouping over visible lines only, for callers that ask what a visible row shows.

  ## The viewport top

  An unwrapped window stores its top as an index among the lines its own folds leave visible, plus a row inside that
  line's display group (`MingaEditor.Viewport`). `top_rank/3` and `put_top_rank/4` convert between that and a visible
  rank; ranks are derived for each frame and never stored.
  """

  alias Minga.Buffer.EditDelta
  alias Minga.Core.Decorations
  alias Minga.Core.Decorations.VirtualText
  alias MingaEditor.DisplayMap
  alias MingaEditor.FoldMap
  alias MingaEditor.RenderModel.Window.FoldSplices
  alias MingaEditor.Viewport

  @enforce_keys [:folds, :decorated, :total_rows, :lines, :store_decorated, :store_rows, :hidden]
  defstruct folds: {},
            decorated: {},
            total_rows: 0,
            lines: 0,
            store_decorated: {},
            store_rows: 0,
            hidden: {}

  @typedoc "Who closed a fold: the window (its header shows its first line) or a decoration (only a summary)."
  @type fold_kind :: :window | :decoration

  # One closed fold: its first and last line, the lines the folds before it hide, and who closed it.
  @typep fold_entry ::
           {first :: non_neg_integer(), last :: non_neg_integer(),
            hidden_before :: non_neg_integer(), fold_kind()}

  # One visible line with virtual lines: the line, its index among visible lines, its rows above and below in
  # display order with their counts, and the virtual rows of the decorated lines before it.
  @typep decorated_entry ::
           {line :: non_neg_integer(), visible :: non_neg_integer(), above :: [VirtualText.t()],
            above_count :: non_neg_integer(), below :: [VirtualText.t()],
            below_count :: non_neg_integer(), extra_before :: non_neg_integer()}

  # One line with virtual lines, hidden or not: the line, its rows above and below in display order with their
  # counts, and the virtual rows of the decorated lines before it.
  @typep store_decorated_entry ::
           {line :: non_neg_integer(), above :: [VirtualText.t()],
            above_count :: non_neg_integer(), below :: [VirtualText.t()],
            below_count :: non_neg_integer(), extra_before :: non_neg_integer()}

  # The store rows one closed fold hides, in fold order: the store index of the first, how many, and how many the
  # folds before it hide.
  @typep hidden_entry ::
           {start :: non_neg_integer(), count :: pos_integer(),
            hidden_before :: non_neg_integer()}

  @type t :: %__MODULE__{
          folds: tuple(),
          decorated: tuple(),
          total_rows: non_neg_integer(),
          lines: non_neg_integer(),
          store_decorated: tuple(),
          store_rows: non_neg_integer(),
          hidden: tuple()
        }

  @typedoc "A run of store rows: the store index of the first and how many, `{start_row, row_count}`."
  @type store_run :: {non_neg_integer(), pos_integer()}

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

  @typedoc """
  The row a visible line shows for itself: its own row, or the header of a closed fold it starts, by who closed the
  fold, with the number of lines the fold hides.
  """
  @type head :: :line | {:window_fold, pos_integer()} | {:decoration_fold, pos_integer()}

  @typedoc """
  The rows a visible line owns among the rows that show, in order: the leading run (the virtual lines above line 0,
  and only for line 0), the line's own row or header, the virtual lines below it, then the next visible line and the
  virtual lines above it. `next` is nil for the last visible line.
  """
  @type wire_group ::
          {leading :: [VirtualText.t()], head(), below :: [VirtualText.t()],
           next :: {non_neg_integer(), [VirtualText.t()]} | nil}

  @typedoc """
  The rows a line owns in a resident store, in order: the leading run (the virtual lines above line 0, and only for
  line 0), the line's own row or header, the virtual lines below it, then line + 1 and the virtual lines above it.
  `next` is nil for the last line. Every line, hidden or not, has one.
  """
  @type store_wire_group ::
          {leading :: [VirtualText.t()], head(), below :: [VirtualText.t()],
           next :: {non_neg_integer(), [VirtualText.t()]} | nil}

  @typedoc """
  What a line's store wire group shows, independent of decoration ids. The next line is named only when rows above
  it are part of the group, because those rows are known by it.
  """
  @type store_wire_signature ::
          {[virtual_content()], head(), [virtual_content()], non_neg_integer() | nil,
           [virtual_content()]}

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
    folds =
      fold_map
      |> DisplayMap.closed_fold_headers(decorations)
      |> within_document(total_lines)
      |> fold_entries()

    {{decorated, extra}, {store_decorated, store_extra}} =
      decorated_entries(folds, decorations, total_lines)

    store_rows = total_lines + store_extra

    %__MODULE__{
      folds: folds,
      decorated: decorated,
      total_rows: visible_lines(folds, total_lines) + extra,
      lines: total_lines,
      store_decorated: store_decorated,
      store_rows: store_rows,
      hidden: hidden_entries(folds, store_decorated, {total_lines, store_rows})
    }
  end

  # A fold may run past the last line, or start past it, when its range is older than an edit. It hides only the
  # lines the document has, so its last line is clamped to the document's, and a fold left with no hidden line is
  # dropped. Every query reads the folds from here, so none of them names a line the document does not have.
  @spec within_document([{non_neg_integer(), non_neg_integer(), fold_kind()}], non_neg_integer()) ::
          [{non_neg_integer(), non_neg_integer(), fold_kind()}]
  defp within_document(folds, total_lines) do
    for {first, last, kind} <- folds,
        last = min(last, total_lines - 1),
        first < last,
        do: {first, last, kind}
  end

  @spec visible_lines(tuple(), non_neg_integer()) :: non_neg_integer()
  defp visible_lines(_folds, 0), do: 0
  defp visible_lines(folds, total_lines), do: visible_index(folds, total_lines - 1) + 1

  @spec fold_entries([{non_neg_integer(), non_neg_integer(), fold_kind()}]) :: tuple()
  defp fold_entries(folds) do
    {entries, _hidden} =
      Enum.map_reduce(folds, 0, fn {first, last, kind}, hidden ->
        {{first, last, hidden, kind}, hidden + last - first}
      end)

    List.to_tuple(entries)
  end

  @spec decorated_entries(tuple(), Decorations.t(), non_neg_integer()) ::
          {{tuple(), non_neg_integer()}, {tuple(), non_neg_integer()}}
  defp decorated_entries(_folds, %Decorations{virtual_texts: []}, _total_lines),
    do: {{{}, 0}, {{}, 0}}

  defp decorated_entries(
         folds,
         %Decorations{virtual_texts: virtual_texts} = decorations,
         total_lines
       ) do
    lines =
      for %VirtualText{anchor: {line, _col}, placement: placement} <- virtual_texts,
          placement in [:above, :below],
          line < total_lines,
          uniq: true,
          do: line

    line_entries(folds, decorations, lines)
  end

  # Inline and end-of-line virtual text (inlay hints) adds no row, so a buffer with only those pays the one scan
  # above and never groups its virtual texts by line. Each decorated line is read once, for both indexes: the store
  # index keeps every line, and the visible index drops the lines a closed fold hides.
  @spec line_entries(tuple(), Decorations.t(), [non_neg_integer()]) ::
          {{tuple(), non_neg_integer()}, {tuple(), non_neg_integer()}}
  defp line_entries(_folds, _decorations, []), do: {{{}, 0}, {{}, 0}}

  defp line_entries(folds, decorations, lines) do
    cached = Decorations.build_vt_line_cache(decorations)

    {entries, {visible_entries, extra, store_extra}} =
      lines
      |> Enum.sort()
      |> Enum.map_reduce({[], 0, 0}, fn line, {visible_entries, extra, store_extra} ->
        {above, below} = Decorations.virtual_lines_for_line(cached, line)
        above_count = length(above)
        below_count = length(below)
        rows = above_count + below_count
        store_entry = {line, above, above_count, below, below_count, store_extra}

        case search_role(folds, line) do
          :hidden ->
            {store_entry, {visible_entries, extra, store_extra + rows}}

          _shown ->
            entry =
              {line, visible_index(folds, line), above, above_count, below, below_count, extra}

            {store_entry, {[entry | visible_entries], extra + rows, store_extra + rows}}
        end
      end)

    {{visible_entries |> Enum.reverse() |> List.to_tuple(), extra},
     {List.to_tuple(entries), store_extra}}
  end

  # Each closed fold's hidden store rows: from the row after its header's rows below, up to the first row of the
  # group of the line after the fold, or the end of the store.
  @spec hidden_entries(tuple(), tuple(), {non_neg_integer(), non_neg_integer()}) :: tuple()
  defp hidden_entries(folds, store_decorated, {lines, store_rows}) do
    {entries, _hidden} =
      folds
      |> Tuple.to_list()
      |> Enum.map_reduce(0, fn {first, last, _hidden, _kind}, hidden_before ->
        {_above, below} = store_virtual_rows(store_decorated, first)
        start = first + store_rows_before_head(store_decorated, first) + 1 + length(below)

        past =
          if last + 1 < lines,
            do: last + 1 + store_extra_before(store_decorated, last + 1),
            else: store_rows

        {{start, past - start, hidden_before}, hidden_before + past - start}
      end)

    List.to_tuple(entries)
  end

  @doc """
  The layout of a window with no closed fold and no virtual line, for callers that ask only about folds and roles.

  It does not know the document's length, so `total_rows/1` is 0 and `row_at/2` answers `nil`. Use `new/3` when
  ranks are needed.
  """
  @spec none() :: t()
  def none,
    do: %__MODULE__{
      folds: {},
      decorated: {},
      total_rows: 0,
      lines: 0,
      store_decorated: {},
      store_rows: 0,
      hidden: {}
    }

  @doc "Returns true when every line has exactly one row: no fold is closed and no line has a virtual line."
  @spec uniform?(t()) :: boolean()
  def uniform?(%__MODULE__{folds: {}, decorated: {}}), do: true
  def uniform?(%__MODULE__{}), do: false

  @doc "Returns the closed folds as `{first_line, last_line}`, ascending and disjoint."
  @spec folds(t()) :: [FoldSplices.fold()]
  def folds(%__MODULE__{folds: folds}),
    do: for({first, last, _hidden, _kind} <- Tuple.to_list(folds), do: {first, last})

  @doc "Returns the number of source lines the layout was built for."
  @spec line_count(t()) :: non_neg_integer()
  def line_count(%__MODULE__{lines: lines}), do: lines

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

  @doc "Returns the number of rows that show in the window's whole document, the visible rank past the last."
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

  # ── Wire groups ──────────────────────────────────────────────────────────

  @doc """
  Returns the rows a visible line owns among the rows that show, or `:hidden` for a line a closed fold hides.

  Building every visible line's wire group in order gives every visible row of the layout exactly once. A resident
  store groups its rows by `store_wire_group/2` instead.
  """
  @spec wire_group(t(), non_neg_integer()) :: wire_group() | :hidden
  def wire_group(%__MODULE__{folds: folds, decorated: decorated} = layout, line)
      when is_integer(line) and line >= 0 do
    case search_head(folds, line) do
      :hidden ->
        :hidden

      head ->
        {above, below} = virtual_rows(decorated, line)
        leading = if line == 0, do: above, else: []
        {leading, head, below, next_group(layout, head, line)}
    end
  end

  # The next visible line and the virtual lines above it: the line after a closed fold's last line, or the next one.
  @spec next_group(t(), head(), non_neg_integer()) :: {non_neg_integer(), [VirtualText.t()]} | nil
  defp next_group(%__MODULE__{lines: lines, decorated: decorated}, head, line) do
    next =
      case head do
        :line -> line + 1
        {_fold, hidden} -> line + hidden + 1
      end

    if next < lines, do: {next, elem(virtual_rows(decorated, next), 0)}
  end

  @spec virtual_rows(tuple(), non_neg_integer()) :: {[VirtualText.t()], [VirtualText.t()]}
  defp virtual_rows(decorated, line) do
    case decorated_at(decorated, line) do
      {^line, _visible, above, _, below, _, _} -> {above, below}
      _ -> {[], []}
    end
  end

  # ── Store indices ────────────────────────────────────────────────────────

  @doc "Returns the number of rows a resident store of the window holds: every line's rows, hidden or not."
  @spec store_rows(t()) :: non_neg_integer()
  def store_rows(%__MODULE__{store_rows: store_rows}), do: store_rows

  @doc """
  Returns the store index of `line`'s own row, after the virtual lines above it. A closed fold's first line has its
  header there, and a line the fold hides still has its own row.
  """
  @spec store_line_index(t(), non_neg_integer()) :: non_neg_integer()
  def store_line_index(%__MODULE__{store_decorated: store_decorated}, line)
      when is_integer(line) and line >= 0,
      do: line + store_rows_before_head(store_decorated, line)

  @doc "Returns the store index of the first row of `line`'s display group, the first of the virtual lines above it."
  @spec store_group_start(t(), non_neg_integer()) :: non_neg_integer()
  def store_group_start(%__MODULE__{store_decorated: store_decorated}, line)
      when is_integer(line) and line >= 0,
      do: line + store_extra_before(store_decorated, line)

  @doc "Returns the store index of the row at visible rank `rank`."
  @spec store_index(t(), non_neg_integer()) :: non_neg_integer()
  def store_index(%__MODULE__{hidden: hidden}, rank) when is_integer(rank) and rank >= 0 do
    case search_hidden_by_rank(hidden, rank, 0, tuple_size(hidden) - 1, nil) do
      nil -> rank
      {_start, count, hidden_before} -> rank + hidden_before + count
    end
  end

  @doc """
  Returns the visible rank of the row at store index `index`: the index less the hidden rows before it. A hidden row
  answers with the rank of the first row that shows after its range.
  """
  @spec visible_rank(t(), non_neg_integer()) :: non_neg_integer()
  def visible_rank(%__MODULE__{hidden: hidden}, index) when is_integer(index) and index >= 0 do
    case search_hidden_by_index(hidden, index, 0, tuple_size(hidden) - 1, nil) do
      nil -> index
      {start, count, hidden_before} when index < start + count -> start - hidden_before
      {_start, count, hidden_before} -> index - hidden_before - count
    end
  end

  @doc """
  Returns the store rows closed folds hide, as `{start_row, row_count}` ascending, with at least one row that shows
  between two of them. See "Store indices" in the module documentation.
  """
  @spec hidden_ranges(t()) :: [store_run()]
  def hidden_ranges(%__MODULE__{hidden: hidden}),
    do: for({start, count, _hidden_before} <- Tuple.to_list(hidden), do: {start, count})

  @doc """
  Returns the store rows that show at visible ranks `rank..rank + count - 1`, as runs of consecutive store indices.
  Ranks past the last row are dropped. Costs the number of runs and a search, never the rows between them.
  """
  @spec store_runs(t(), non_neg_integer(), non_neg_integer()) :: [store_run()]
  def store_runs(%__MODULE__{total_rows: total_rows, hidden: hidden} = layout, rank, count)
      when is_integer(rank) and rank >= 0 and is_integer(count) and count >= 0 do
    remaining = min(rank + count, total_rows) - rank

    if remaining > 0 do
      index = store_index(layout, rank)
      next = hidden_after(hidden, index, 0, tuple_size(hidden) - 1, tuple_size(hidden))
      collect_runs(hidden, index, remaining, next, [])
    else
      []
    end
  end

  defp collect_runs(_hidden, _index, 0, _next, acc), do: Enum.reverse(acc)

  defp collect_runs(hidden, index, remaining, next, acc) when next < tuple_size(hidden) do
    {start, count, _hidden_before} = elem(hidden, next)
    taken = min(remaining, start - index)
    collect_runs(hidden, start + count, remaining - taken, next + 1, [{index, taken} | acc])
  end

  defp collect_runs(_hidden, index, remaining, _next, acc),
    do: Enum.reverse([{index, remaining} | acc])

  @doc "Returns the line whose row shows `line`: the first line of the closed fold that hides it, or `line` itself."
  @spec shown_line(t(), non_neg_integer()) :: non_neg_integer()
  def shown_line(%__MODULE__{folds: folds}, line) when is_integer(line) and line >= 0,
    do: header_line(folds, line)

  @doc """
  Returns the closing lines of the closed window folds whose header is one of `lines`, as `%{header => closing}`.

  A window fold's header shows the word its last line closes it with (`FoldSummary.closer/2`), so composing a header
  reads that line's text. `lines` may be in any order; each costs a search of the folds.
  """
  @spec closing_lines(t(), Enumerable.t(non_neg_integer())) :: %{
          non_neg_integer() => non_neg_integer()
        }
  def closing_lines(%__MODULE__{folds: {}}, _lines), do: %{}

  def closing_lines(%__MODULE__{folds: folds}, lines) do
    for line <- lines,
        {:window_fold, hidden} <- [search_head(folds, line)],
        into: %{},
        do: {line, line + hidden}
  end

  @doc "Returns the virtual lines above and below `line` in display order, hidden or not."
  @spec virtual_lines(t(), non_neg_integer()) :: {[VirtualText.t()], [VirtualText.t()]}
  def virtual_lines(%__MODULE__{store_decorated: store_decorated}, line)
      when is_integer(line) and line >= 0,
      do: store_virtual_rows(store_decorated, line)

  @doc """
  Returns the rows `line` owns in a resident store. See "Wire groups" in the module documentation. Building every
  line's store wire group in order gives every row of the store exactly once.
  """
  @spec store_wire_group(t(), non_neg_integer()) :: store_wire_group()
  def store_wire_group(
        %__MODULE__{folds: folds, store_decorated: store_decorated, lines: lines},
        line
      )
      when is_integer(line) and line >= 0 do
    head =
      case search_head(folds, line) do
        :hidden -> :line
        head -> head
      end

    {above, below} = store_virtual_rows(store_decorated, line)
    leading = if line == 0, do: above, else: []

    next =
      if line + 1 < lines, do: {line + 1, elem(store_virtual_rows(store_decorated, line + 1), 0)}

    {leading, head, below, next}
  end

  @doc """
  Returns what a line's store wire group shows, as a term that depends only on content and on the lines its rows
  are known by. Two layouts store the same rows for a line exactly when their signatures for it are equal and the
  line, and the next line when it is named, are the same lines in both.
  """
  @spec store_wire_signature(t(), non_neg_integer()) :: store_wire_signature()
  def store_wire_signature(layout, line) do
    {leading, head, below, next} = store_wire_group(layout, line)

    {next_line, next_above} =
      case next do
        {next_line, [_ | _] = above} -> {next_line, above}
        _ -> {nil, []}
      end

    {Enum.map(leading, &content/1), head, Enum.map(below, &content/1), next_line,
     Enum.map(next_above, &content/1)}
  end

  @doc """
  Returns the lines, numbered before the frame's edits, whose store wire groups hold different rows in `new` than
  they did in `old`, ascending.

  `edit_splices` are the frame's edits, ascending and disjoint, addressed before them. A line an edit removes or
  inserts is not reported: the edit's own splice rebuilds it. Only the lines that can differ without an edit are
  compared: each fold's first line, whose head is a header or its own row, each line with virtual lines, hidden ones
  included, and the line before each line with virtual lines above it, in both layouts. So the cost follows the
  number of folds and decorated lines, never the size of the document or of a fold. A next line that an edit
  inserted is never the same line as before.
  """
  @spec store_changed_lines(t(), t(), [FoldSplices.splice()]) :: [non_neg_integer()]
  def store_changed_lines(%__MODULE__{} = old, %__MODULE__{} = new, edit_splices) do
    from_old =
      for base <- candidate_lines(old),
          current = FoldSplices.current_line(base, edit_splices),
          current != nil,
          do: {base, current}

    from_new =
      for current <- candidate_lines(new),
          base = FoldSplices.base_line(current, edit_splices),
          base != nil,
          do: {base, current}

    (from_old ++ from_new)
    |> Enum.uniq()
    |> Enum.reject(fn {base, current} ->
      store_wire_signature(old, base) == base_signature(new, current, edit_splices)
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  Returns the first lines, numbered before the frame's edits, of the closed window folds whose closing line changes
  while their header stays, ascending.

  A window fold's header shows the word its last line closes it with (`FoldSummary.closer/2`), so the header is
  painted from that line too. Its row must be replaced when `splices` replace the last line's rows, by an edit or a
  restyle, and when edits inside the fold make another line its last one while the number of lines it hides stays
  the same. A fold whose header or size changed is reported by `store_changed_lines/3` instead. A decoration fold's
  header shows no line, so it never follows one.

  `splices` are the frame's splices, ascending and disjoint and addressed before its edits; `edit_splices` are its
  edits alone. The cost follows the number of folds and splices, never the size of the document or of a fold.
  """
  @spec closer_header_lines(t(), [FoldSplices.splice()], [FoldSplices.splice()]) ::
          [non_neg_integer()]
  def closer_header_lines(%__MODULE__{}, [], _edit_splices), do: []

  def closer_header_lines(%__MODULE__{folds: folds}, splices, edit_splices) do
    window_folds = for {first, last, _hidden, :window} <- Tuple.to_list(folds), do: {first, last}
    replaced = EditDelta.inserted_line_ranges(splices)

    closed_replaced =
      window_folds |> Enum.map(&elem(&1, 1)) |> in_ranges(replaced, []) |> MapSet.new()

    header_replaced =
      window_folds |> Enum.map(&elem(&1, 0)) |> in_ranges(replaced, []) |> MapSet.new()

    for {first, last} <- window_folds,
        not MapSet.member?(header_replaced, first),
        base = FoldSplices.base_line(first, edit_splices),
        base != nil,
        MapSet.member?(closed_replaced, last) or
          FoldSplices.base_line(last, edit_splices) != base + last - first,
        do: base
  end

  # The lines, of an ascending list, that lie in one of the ascending line ranges.
  @spec in_ranges([non_neg_integer()], [EditDelta.line_range()], [non_neg_integer()]) ::
          [non_neg_integer()]
  defp in_ranges([], _ranges, acc), do: acc
  defp in_ranges(_lines, [], acc), do: acc

  defp in_ranges([line | rest] = lines, [{first, last} | more] = ranges, acc) do
    cond do
      line < first -> in_ranges(rest, ranges, acc)
      line > last -> in_ranges(lines, more, acc)
      true -> in_ranges(rest, ranges, [line | acc])
    end
  end

  # A line's signature in the layout after the edits, with the next line it names renumbered as before them.
  defp base_signature(layout, line, edit_splices) do
    case store_wire_signature(layout, line) do
      {leading, head, below, next_line, next_above} when is_integer(next_line) ->
        {leading, head, below, FoldSplices.base_line(next_line, edit_splices) || :inserted,
         next_above}

      signature ->
        signature
    end
  end

  @spec candidate_lines(t()) :: [non_neg_integer()]
  defp candidate_lines(%__MODULE__{folds: folds, store_decorated: store_decorated}) do
    headers = for {first, _last, _hidden, _kind} <- Tuple.to_list(folds), do: first

    decorated_lines =
      for {line, _above, above_count, _below, _below_count, _extra} <-
            Tuple.to_list(store_decorated),
          candidate <- [line | line_before(line, above_count)],
          do: candidate

    headers ++ decorated_lines
  end

  # The line before `line`, whose store wire group holds the rows above `line`.
  defp line_before(0, _above_count), do: []
  defp line_before(_line, 0), do: []
  defp line_before(line, _above_count), do: [line - 1]

  # ── The viewport top ─────────────────────────────────────────────────────

  @doc """
  Returns the rank of the row a stored viewport puts on top.

  The viewport's top is an index among the lines `fold_map` leaves visible, and its row anchor names a row inside
  that line's display group (`MingaEditor.Viewport.put_top_mixed/4`). A line a closed decoration fold hides resolves
  to the fold's group. A row anchor the group no longer has resolves to the nearest row it still has.
  """
  @spec top_rank(t(), Viewport.t(), FoldMap.t()) :: non_neg_integer()
  def top_rank(%__MODULE__{lines: 0}, %Viewport{}, %FoldMap{}), do: 0

  def top_rank(
        %__MODULE__{folds: folds, decorated: decorated} = layout,
        %Viewport{} = vp,
        fold_map
      ) do
    line = fold_map |> buffer_line(vp.top) |> min(layout.lines - 1)
    head = header_line(folds, line)
    {above, below} = virtual_rows(decorated, head)
    group_start(layout, head) + group_offset(vp, length(above), length(below))
  end

  @spec buffer_line(FoldMap.t(), non_neg_integer()) :: non_neg_integer()
  defp buffer_line(%FoldMap{} = fold_map, top) do
    if FoldMap.empty?(fold_map), do: top, else: FoldMap.visible_to_buffer(fold_map, top)
  end

  # The same row addresses `MingaEditor.DisplayMap` stores for a decorated top, with a group of one source row.
  defp group_offset(%Viewport{mixed_row_anchor: nil, visual_row_offset: 0}, _above, _below), do: 0
  defp group_offset(%Viewport{mixed_row_anchor: nil}, above, _below), do: above
  defp group_offset(%Viewport{mixed_row_anchor: :source_head}, above, _below), do: above

  defp group_offset(%Viewport{mixed_row_anchor: {:above, row}}, above, _below),
    do: min(row, above)

  defp group_offset(%Viewport{mixed_row_anchor: {:below, _row}}, above, 0), do: above

  defp group_offset(%Viewport{mixed_row_anchor: {:below, row}}, above, below),
    do: above + 1 + min(row, below - 1)

  @doc """
  Stores the row at `rank` as the viewport's top: the index of its group's line among the lines `fold_map` leaves
  visible, and the row's place in that group. The inverse of `top_rank/3`. A rank past the last row is clamped.
  """
  @spec put_top_rank(t(), Viewport.t(), FoldMap.t(), non_neg_integer()) :: Viewport.t()
  def put_top_rank(%__MODULE__{total_rows: 0}, %Viewport{} = vp, _fold_map, _rank),
    do: Viewport.put_top(vp, 0)

  def put_top_rank(%__MODULE__{} = layout, %Viewport{} = vp, %FoldMap{} = fold_map, rank)
      when is_integer(rank) and rank >= 0 do
    rank = min(rank, layout.total_rows - 1)
    {line, group_row} = row_at(layout, rank)

    top =
      if FoldMap.empty?(fold_map), do: line, else: FoldMap.buffer_to_visible(fold_map, line)

    put_group_row(vp, top, group_row, rank - group_start(layout, line))
  end

  defp put_group_row(vp, top, _group_row, 0), do: Viewport.put_top(vp, top)

  defp put_group_row(vp, top, group_row, offset),
    do: Viewport.put_top_mixed(vp, top, group_row, offset)

  # ── Folds ────────────────────────────────────────────────────────────────

  @spec search_role(tuple(), non_neg_integer()) :: role()
  defp search_role(folds, line) do
    case fold_at_or_before(folds, line) do
      {^line, last, _hidden, _kind} -> {:header, last - line}
      {_first, last, _hidden, _kind} when line <= last -> :hidden
      _ -> :line
    end
  end

  @spec search_head(tuple(), non_neg_integer()) :: head() | :hidden
  defp search_head(folds, line) do
    case fold_at_or_before(folds, line) do
      {^line, last, _hidden, :window} -> {:window_fold, last - line}
      {^line, last, _hidden, :decoration} -> {:decoration_fold, last - line}
      {_first, last, _hidden, _kind} when line <= last -> :hidden
      _ -> :line
    end
  end

  # The first line of the closed fold that holds `line`, or `line` itself.
  @spec header_line(tuple(), non_neg_integer()) :: non_neg_integer()
  defp header_line(folds, line) do
    case fold_at_or_before(folds, line) do
      {first, last, _hidden, _kind} when line <= last -> first
      _ -> line
    end
  end

  # A visible line's index among visible lines; a hidden line answers with its header's.
  # The same answer as `FoldMap.buffer_to_visible/2`.
  @spec visible_index(tuple(), non_neg_integer()) :: non_neg_integer()
  defp visible_index(folds, line) do
    case fold_at_or_before(folds, line) do
      nil -> line
      {first, last, hidden, _kind} when line <= last -> first - hidden
      {first, last, hidden, _kind} -> line - hidden - (last - first)
    end
  end

  # The line at a visible index: the inverse of `visible_index/2` on visible lines.
  @spec line_at_visible(tuple(), non_neg_integer()) :: non_neg_integer()
  defp line_at_visible(folds, visible) do
    case search_header(folds, visible, 0, tuple_size(folds) - 1, nil) do
      nil -> visible
      {first, _last, hidden, _kind} when visible == first - hidden -> first
      {first, last, hidden, _kind} -> visible + hidden + (last - first)
    end
  end

  # The last fold whose first line is at or before `line`.
  @spec fold_at_or_before(tuple(), non_neg_integer()) :: fold_entry() | nil
  defp fold_at_or_before(folds, line), do: search_fold(folds, line, 0, tuple_size(folds) - 1, nil)

  defp search_fold(_folds, _line, low, high, found) when low > high, do: found

  defp search_fold(folds, line, low, high, found) do
    middle = div(low + high, 2)

    case elem(folds, middle) do
      {first, _last, _hidden, _kind} = fold when first <= line ->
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
      {first, _last, hidden, _kind} = fold when first - hidden <= visible ->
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

  # ── Store rows ───────────────────────────────────────────────────────────

  @spec store_virtual_rows(tuple(), non_neg_integer()) :: {[VirtualText.t()], [VirtualText.t()]}
  defp store_virtual_rows(store_decorated, line) do
    case store_decorated_at(store_decorated, line) do
      {^line, above, _, below, _, _} -> {above, below}
      _ -> {[], []}
    end
  end

  # The virtual rows of every line before `line`, hidden or not.
  @spec store_extra_before(tuple(), non_neg_integer()) :: non_neg_integer()
  defp store_extra_before(store_decorated, line) do
    case store_decorated_at(store_decorated, line) do
      nil ->
        0

      {^line, _above, _, _below, _, extra} ->
        extra

      {_line, _above, above_count, _below, below_count, extra} ->
        extra + above_count + below_count
    end
  end

  # The virtual rows before `line`'s own row in a store.
  @spec store_rows_before_head(tuple(), non_neg_integer()) :: non_neg_integer()
  defp store_rows_before_head(store_decorated, line) do
    case store_decorated_at(store_decorated, line) do
      {^line, _above, above_count, _below, _, extra} -> extra + above_count
      _ -> store_extra_before(store_decorated, line)
    end
  end

  # The last decorated line, hidden or not, at or before `line`.
  @spec store_decorated_at(tuple(), non_neg_integer()) :: store_decorated_entry() | nil
  defp store_decorated_at(store_decorated, line),
    do: search_store_decorated(store_decorated, line, 0, tuple_size(store_decorated) - 1, nil)

  defp search_store_decorated(_decorated, _line, low, high, found) when low > high, do: found

  defp search_store_decorated(decorated, line, low, high, found) do
    middle = div(low + high, 2)

    case elem(decorated, middle) do
      {decorated_line, _, _, _, _, _} = entry when decorated_line <= line ->
        search_store_decorated(decorated, line, middle + 1, high, entry)

      _entry ->
        search_store_decorated(decorated, line, low, middle - 1, found)
    end
  end

  # The last hidden range that starts, in visible ranks, at or before `rank`. A range starts in visible ranks at
  # its store start less the rows hidden before it, which is the rank of the first row that shows after it.
  @spec search_hidden_by_rank(
          tuple(),
          non_neg_integer(),
          integer(),
          integer(),
          hidden_entry() | nil
        ) ::
          hidden_entry() | nil
  defp search_hidden_by_rank(_hidden, _rank, low, high, found) when low > high, do: found

  defp search_hidden_by_rank(hidden, rank, low, high, found) do
    middle = div(low + high, 2)

    case elem(hidden, middle) do
      {start, _count, hidden_before} = entry when start - hidden_before <= rank ->
        search_hidden_by_rank(hidden, rank, middle + 1, high, entry)

      _entry ->
        search_hidden_by_rank(hidden, rank, low, middle - 1, found)
    end
  end

  # The last hidden range that starts at or before store index `index`.
  @spec search_hidden_by_index(
          tuple(),
          non_neg_integer(),
          integer(),
          integer(),
          hidden_entry() | nil
        ) ::
          hidden_entry() | nil
  defp search_hidden_by_index(_hidden, _index, low, high, found) when low > high, do: found

  defp search_hidden_by_index(hidden, index, low, high, found) do
    middle = div(low + high, 2)

    case elem(hidden, middle) do
      {start, _count, _hidden_before} = entry when start <= index ->
        search_hidden_by_index(hidden, index, middle + 1, high, entry)

      _entry ->
        search_hidden_by_index(hidden, index, low, middle - 1, found)
    end
  end

  # The position of the first hidden range that starts after store index `index`, or the range count.
  @spec hidden_after(tuple(), non_neg_integer(), integer(), integer(), non_neg_integer()) ::
          non_neg_integer()
  defp hidden_after(_hidden, _index, low, high, found) when low > high, do: found

  defp hidden_after(hidden, index, low, high, found) do
    middle = div(low + high, 2)

    case elem(hidden, middle) do
      {start, _count, _hidden_before} when start > index ->
        hidden_after(hidden, index, low, middle - 1, middle)

      _entry ->
        hidden_after(hidden, index, middle + 1, high, found)
    end
  end
end
