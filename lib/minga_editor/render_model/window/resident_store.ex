defmodule MingaEditor.RenderModel.Window.ResidentStore do
  @moduledoc """
  Persistent indexed resident-row sequence.

  Rows are held in an implicit chunk treap weighted by visual rows and source
  lines. Rank split/concatenation copies only the search paths and at-most-64-row
  boundary chunks; source positions in untouched payloads are projected on read.
  Digest updates walk removed chunk tuples directly and hash inserted rows
  independently of boundary copies.

  ## Groups

  Each entry says how many source lines it stands for (`source_lines`). An entry with one or more lines starts a
  group; the entries after it with zero lines belong to that group. A wrapped line is a group of one line: its
  first row carries 1 and each continuation carries 0. A row that stands for several lines, such as the header of
  a closed fold, carries their count, and the lines after its first have no rows of their own.

  Rows before the first row with a count, such as virtual lines above line 0, form a leading run. The run belongs to
  line 0's group, so that group begins at rank 0 (docs/GUI_PROTOCOL.md, "Resident source lines").

  The store keeps two promises about groups:

  - every row reports the first source line of its group;
  - every source line in a group resolves to the group's first row.

  The row that carries a line's count (`count_row_rank/2`) is the group's first row for every line except line 0
  when a leading run is present.
  """

  alias Minga.RenderModel.Window.ContentDigest
  alias MingaEditor.RenderModel.Window.VisualRow
  alias MingaEditor.RenderModel.Window.SourceOffsetMap

  @chunk_size 64
  # Marks a row whose group starts in an earlier chunk.
  @earlier_chunk 0xFFFFFFFF
  # One entry stands for fewer lines than this, so a full chunk's line total stays below the 32-bit marker.
  @max_source_lines div(@earlier_chunk, @chunk_size)

  @type entry :: %{
          required(:id) => term(),
          required(:content_hash) => non_neg_integer(),
          required(:payload) => term(),
          required(:source_lines) => non_neg_integer()
        }
  @type node_ref :: reference()

  @typedoc """
  One chunk's line index, as packed integers: the line count of the chunk's last group start (0 when it has none),
  then the running line total before each row and after the last, then each row's group line relative to the
  chunk. Opaque outside this module.
  """
  @type line_index :: binary()
  @typep chunk :: {tuple(), line_index()}
  @type tree ::
          nil
          | {:chunk, node_ref(), non_neg_integer(), pos_integer(), non_neg_integer(), tree(),
             chunk(), tree(), non_neg_integer()}
  @type rank_node :: term()

  @typedoc """
  What a lookup needs from one node: the left subtree with its row and line counts, the node's own line index, the
  right subtree, and the line count of the last group start in the left subtree.
  """
  @type rank_header ::
          {rank_node() | nil, non_neg_integer(), non_neg_integer(), line_index(),
           rank_node() | nil, non_neg_integer()}
  @type work :: %{
          rows_visited: non_neg_integer(),
          rows_copied: non_neg_integer(),
          rows_emitted: non_neg_integer(),
          chunks_touched: non_neg_integer()
        }
  @type t :: %__MODULE__{
          root: tree(),
          size: non_neg_integer(),
          digest: ContentDigest.t(),
          work: work()
        }

  defstruct root: nil,
            size: 0,
            digest: 0,
            work: %{rows_visited: 0, rows_copied: 0, rows_emitted: 0, chunks_touched: 0}

  @spec new() :: t()
  def new, do: %__MODULE__{digest: ContentDigest.empty()}

  @doc "Builds an entry that stands for `source_lines` source lines: one unless given, and fewer than #{@max_source_lines}."
  @spec entry(term(), non_neg_integer(), term(), non_neg_integer()) :: entry()
  def entry(id, content_hash, payload, source_lines \\ 1)
      when is_integer(source_lines) and source_lines >= 0 and source_lines < @max_source_lines,
      do: %{id: id, content_hash: content_hash, payload: payload, source_lines: source_lines}

  @spec from_entries([entry()]) :: t()
  def from_entries(entries) do
    root =
      entries
      |> Enum.chunk_every(@chunk_size)
      |> Enum.with_index()
      |> Enum.reduce(nil, fn {chunk, ordinal}, tree -> merge(tree, chunk_node(chunk, ordinal)) end)

    %__MODULE__{
      root: root,
      size: length(entries),
      digest: add_entries_digest(entries, ContentDigest.empty()),
      work: %{
        rows_visited: length(entries),
        rows_copied: length(entries),
        rows_emitted: length(entries),
        chunks_touched: chunk_count(root)
      }
    }
  end

  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{size: size}), do: size

  @spec line_count(t()) :: non_neg_integer()
  def line_count(%__MODULE__{root: root}), do: tree_lines(root)

  @doc """
  Returns the visual rank of the first row of the group that holds a source line, or the row count for the
  exclusive EOF boundary. Line 0's group begins at rank 0, before any leading run.
  """
  @spec visual_rank(t(), non_neg_integer()) :: non_neg_integer() | nil
  def visual_rank(%__MODULE__{root: root, size: size}, line) when line >= 0 do
    case tree_lines(root) do
      ^line -> size
      _count when line == 0 -> 0
      count when line < count -> select_start(root, line, &local_rank_header/1)
      _ -> nil
    end
  end

  @doc """
  Returns the rank of the row that carries a source line's count: the line's own row, or the row that stands for it
  and the lines after it, such as a closed fold's header. Zero-line rows are never returned, including rows before
  the first line's row. Returns nil at and past the last source line.
  """
  @spec count_row_rank(t(), non_neg_integer()) :: non_neg_integer() | nil
  def count_row_rank(%__MODULE__{root: root}, line) when is_integer(line) and line >= 0 do
    if line < tree_lines(root), do: select_start(root, line, &local_rank_header/1)
  end

  @doc """
  Returns the first rank and row count of the group a source line starts. A line with no rows of its own has no
  extent. Line 0's group begins at rank 0 and includes any leading run.
  """
  @spec line_extent(t(), non_neg_integer()) :: {non_neg_integer(), pos_integer()} | nil
  def line_extent(%__MODULE__{root: root, size: size}, line) when line >= 0 do
    lines = tree_lines(root)

    with {:ok, _node, _offset, first, ^line, next_line} <- select_local_group(root, line, lines),
         last when is_integer(last) <-
           rank_of_line(root, next_line, {size, lines}, &local_rank_header/1) do
      first = group_first(line, first)
      {first, last - first}
    else
      _ -> nil
    end
  end

  # Line 0's group takes the rows of a leading run, so it begins at rank 0 whatever rank carries its count.
  defp group_first(0, _first), do: 0
  defp group_first(_line, first), do: first

  @doc """
  Returns the ranks `first..last-1` of the group that holds a source line, from a local or published tree of
  `size` rows and `lines` source lines.
  """
  @spec group_ranks(
          rank_node() | nil,
          non_neg_integer(),
          {non_neg_integer(), non_neg_integer()},
          (rank_node() -> {:ok, rank_header()} | :error)
        ) :: {non_neg_integer(), non_neg_integer()} | nil
  def group_ranks(root, line, {size, lines}, header) do
    with {:ok, _node, _offset, first, group_line, next_line} <- select_group(root, line, header),
         last when is_integer(last) <- rank_of_line(root, next_line, {size, lines}, header) do
      {group_first(group_line, first), last}
    else
      _ -> nil
    end
  end

  defp rank_of_line(_root, lines, {size, lines}, _header), do: size
  defp rank_of_line(root, line, _totals, header), do: select_start(root, line, header)

  @spec anchor_at(t(), non_neg_integer()) :: {non_neg_integer(), non_neg_integer()} | nil
  def anchor_at(%__MODULE__{root: root, size: size}, rank) when rank >= 0 and rank < size,
    do: locate_anchor(root, rank, &local_rank_header/1)

  def anchor_at(_, _), do: nil

  @doc """
  Reads the payload of the row that carries a source line's count, the row of the line itself. A line with no rows
  of its own has none.
  """
  @spec source_row(t(), non_neg_integer()) :: {:ok, VisualRow.t()} | :error
  def source_row(%__MODULE__{root: root}, line) when line >= 0 do
    case select_local_group(root, line, tree_lines(root)) do
      {:ok, {:chunk, _, _, _, _, _, {entries, _}, _, _}, offset, _rank, ^line, _next_line} ->
        {:ok, project_payload(elem(entries, offset).payload, line)}

      _ ->
        :error
    end
  end

  defp select_local_group(root, line, lines) when line < lines,
    do: select_group(root, line, &local_rank_header/1)

  defp select_local_group(_root, _line, _lines), do: nil

  @doc "Projects a source byte to its absolute visual rank and display column."
  @spec source_position(t(), non_neg_integer(), non_neg_integer(), :start | :end) ::
          {non_neg_integer(), non_neg_integer()} | nil
  def source_position(store, line, byte, affinity) do
    with {first, count} <- line_extent(store, line),
         {:ok, %VisualRow{} = start} <- payload_at(store, first) do
      project_source_position(store, start, first, first + count - 1, byte, affinity)
    else
      _ -> nil
    end
  end

  defp project_source_position(
         store,
         %VisualRow{source_offset_map: %{spans: [{:source, 0, _, 0, _}]}},
         first,
         last,
         byte,
         affinity
       ) do
    rank = endpoint_rank(store, first, last, byte, affinity, :source_end_byte)
    {:ok, entry} = payload_at(store, rank)
    {rank, VisualRow.plain_source_display_col(entry, byte)}
  end

  defp project_source_position(store, start, first, last, byte, affinity) do
    composed =
      SourceOffsetMap.source_to_composed_utf16(
        start.source_offset_map,
        byte,
        affinity
      )

    rank = endpoint_rank(store, first, last, composed, affinity, :composed_end_utf16)
    {:ok, entry} = payload_at(store, rank)
    {rank, VisualRow.display_col_at_composed(entry, composed)}
  end

  defp endpoint_rank(_store, first, last, _, _, _) when first >= last, do: last

  defp endpoint_rank(store, first, last, target, affinity, boundary) do
    mid = div(first + last, 2)
    {:ok, %{payload: entry}} = entry_at(store, mid)
    last_offset = Map.fetch!(entry, boundary)

    if target < last_offset or (affinity == :end and target == last_offset),
      do: endpoint_rank(store, first, mid, target, affinity, boundary),
      else: endpoint_rank(store, mid + 1, last, target, affinity, boundary)
  end

  @spec empty?(t()) :: boolean()
  def empty?(store), do: size(store) == 0
  @spec digest(t()) :: ContentDigest.t()
  def digest(%__MODULE__{digest: digest}), do: digest
  @spec work(t()) :: work()
  def work(%__MODULE__{work: work}), do: work

  @doc "Materializes all entries. Reserved for hydration/debug/oracle paths."
  @spec entries(t()) :: [entry()]
  def entries(%__MODULE__{root: root}), do: tree_entries(root, [])

  @doc "Materializes all projected payloads. Reserved for explicit full hydration."
  @spec payloads(t()) :: [term()]
  def payloads(store), do: payload_range(store, 0, store.size)

  @spec entry_at(t(), non_neg_integer()) :: {:ok, entry()} | :error
  def entry_at(%__MODULE__{root: root, size: size}, index) when index >= 0 and index < size,
    do: lookup(root, index)

  def entry_at(_, _), do: :error

  @spec payload_at(t(), non_neg_integer()) :: {:ok, term()} | :error
  def payload_at(store, index) do
    case locate_rank(store.root, index, &local_rank_header/1) do
      {:ok, {:chunk, _, _, _, _, _, {entries, _}, _, _}, offset, line} ->
        {:ok, project_payload(elem(entries, offset).payload, line)}

      :error ->
        :error
    end
  end

  @doc "Returns the immutable root used by renderer-owned interaction indexes."
  @spec interaction_root(t()) :: tree()
  def interaction_root(%__MODULE__{root: root}), do: root

  @doc "Returns one immutable node projection for renderer-owned interaction indexes."
  @spec interaction_node(tree()) ::
          {:ok,
           {node_ref(), non_neg_integer(), non_neg_integer(), tree(), non_neg_integer(),
            non_neg_integer(), line_index(), tuple(), tree(), non_neg_integer()}}
          | :error
  def interaction_node({:chunk, ref, _, size, lines, left, {entries, index}, right, _}) do
    {:ok,
     {ref, size, lines, left, tree_size(left), tree_lines(left), index, entries, right,
      tree_tail(left)}}
  end

  def interaction_node(nil), do: :error

  @doc "Locates a visual rank and the first source line of its group in a local or published tree."
  @spec locate_rank(rank_node() | nil, non_neg_integer(), (rank_node() ->
                                                             {:ok, rank_header()} | :error)) ::
          {:ok, rank_node(), non_neg_integer(), non_neg_integer()} | :error
  def locate_rank(root, index, header) do
    case locate(root, index, header) do
      {:ok, node, offset, line, _next_line} -> {:ok, node, offset, line}
      :error -> :error
    end
  end

  # Also returns the line the next group starts on: the running line total after this row.
  defp locate(root, index, header) when index >= 0, do: locate(root, index, header, 0, 0)
  defp locate(_root, _index, _header), do: :error

  # `lines` is the line total before this subtree. `tail` is the line count of the last group start before it.
  defp locate(nil, _index, _header, _lines, _tail), do: :error

  defp locate(root, index, header, lines, tail) do
    case header.(root) do
      {:ok, {left, left_size, _, _, _, _}} when index < left_size ->
        locate(left, index, header, lines, tail)

      {:ok, {_, left_size, 0, line_index, right, _}} ->
        locate_from_chunk(root, right, header, line_index, index - left_size, lines, tail)

      {:ok, {_, left_size, left_lines, line_index, right, left_tail}} ->
        base = lines + left_lines
        locate_from_chunk(root, right, header, line_index, index - left_size, base, left_tail)

      :error ->
        :error
    end
  end

  defp locate_from_chunk(root, right, header, line_index, offset, base, tail) do
    width = index_width(line_index)
    own_size = index_size(line_index, width)

    if offset < own_size do
      line = group_line(line_index, width, 2 + own_size + offset, base, tail)
      {:ok, root, offset, line, base + running_lines(line_index, width, offset + 1)}
    else
      case running_lines(line_index, width, own_size) do
        0 -> locate(right, offset - own_size, header, base, tail)
        own -> locate(right, offset - own_size, header, base + own, index_tail(line_index, width))
      end
    end
  end

  # A row whose group starts in an earlier chunk sits `tail` lines before the chunk's first line. A store whose
  # first rows have no group start reports line 0 for them. In a narrow index 0xFF can only be the marker, because
  # the chunk stands for fewer than 255 lines.
  defp group_line(line_index, width, position, base, tail) do
    case index_at(line_index, width, position) do
      0xFF when width == 1 -> max(base - tail, 0)
      @earlier_chunk -> max(base - tail, 0)
      relative -> base + relative
    end
  end

  @doc "Selects the first row of the group that holds a source line, using only chunk headers."
  @spec select_start(rank_node() | nil, non_neg_integer(), (rank_node() ->
                                                              {:ok, rank_header()} | :error)) ::
          non_neg_integer() | nil
  def select_start(root, line, header), do: select_start(root, line, header, 0, :rank)

  defp select_group(root, line, header), do: select_start(root, line, header, 0, line)

  defp select_start(nil, _line, _header, _rank, _result), do: nil

  defp select_start(root, line, header, rank, result) do
    case header.(root) do
      {:ok, {left, _, left_lines, _, _, _}} when line < left_lines ->
        select_start(left, line, header, rank, result)

      {:ok, {_, left_size, left_lines, line_index, right, _}} ->
        width = index_width(line_index)
        own_size = index_size(line_index, width)
        own_lines = running_lines(line_index, width, own_size)
        line = line - left_lines
        rank = rank + left_size

        if line < own_lines do
          index = {line_index, width}
          offset = select_chunk_start(index, line, 0, own_size)
          selected_start(result, root, index, offset, rank + offset, line)
        else
          select_start(right, line - own_lines, header, rank + own_size, result)
        end

      :error ->
        nil
    end
  end

  # The rank-only callers need neither the row's location nor the group's source boundaries.
  defp selected_start(:rank, _node, _index, _offset, rank, _line), do: rank

  defp selected_start(requested_line, node, {line_index, width}, offset, rank, line) do
    chunk_line = requested_line - line
    first = chunk_line + running_lines(line_index, width, offset)
    next = chunk_line + running_lines(line_index, width, offset + 1)
    {:ok, node, offset, rank, first, next}
  end

  # The running total is 0 before the first row and exceeds `line` after the last, so the search ends on the one
  # row whose total steps over `line`: the start of the group that holds it.
  defp select_chunk_start(_index, _line, first, last) when last - first <= 1, do: first

  defp select_chunk_start({line_index, width} = index, line, first, last) do
    mid = div(first + last, 2)

    if running_lines(line_index, width, mid) > line,
      do: select_chunk_start(index, line, first, mid),
      else: select_chunk_start(index, line, mid, last)
  end

  @doc """
  Projects a visual rank into its group's first source line and its offset within the group, using headers only.

  Offsets count from the group's first rank. Line 0's group begins at rank 0, so a row of a leading run and every
  row after it up to line 1 answer `{0, rank}`.
  """
  @spec locate_anchor(rank_node() | nil, non_neg_integer(), (rank_node() ->
                                                               {:ok, rank_header()} | :error)) ::
          {non_neg_integer(), non_neg_integer()} | nil
  def locate_anchor(root, rank, header) do
    with {:ok, _, _, line} <- locate_rank(root, rank, header),
         start when is_integer(start) <- group_start(root, line, header) do
      {line, rank - start}
    else
      _ -> nil
    end
  end

  defp group_start(_root, 0, _header), do: 0
  defp group_start(root, line, header), do: select_start(root, line, header)

  @doc "Applies resident positional projection to one stored payload."
  @spec project_payload(term(), non_neg_integer()) :: term()
  def project_payload(%VisualRow{} = payload, line), do: VisualRow.reposition(payload, line)

  def project_payload(payload, _line), do: payload

  @spec payload_range(t(), non_neg_integer(), non_neg_integer()) :: [term()]
  def payload_range(%__MODULE__{} = store, start, count) do
    with {:ok, _, _, line, next_line} <- locate(store.root, start, &local_rank_header/1),
         [first | rest] <- range_entries(store.root, start, count, []) do
      {rest, _lines} = Enum.map_reduce(rest, {line, next_line}, &project_in_order/2)
      [project_payload(first.payload, line) | rest]
    else
      _ ->
        []
    end
  end

  # Carries the current group's first line and the line the next group starts on.
  defp project_in_order(%{source_lines: 0, payload: payload}, {group_line, _next_line} = lines),
    do: {project_payload(payload, group_line), lines}

  defp project_in_order(%{source_lines: count, payload: payload}, {_group_line, line}),
    do: {project_payload(payload, line), {line, line + count}}

  @doc "Persistent rank splice. Only boundary/search chunks are copied."
  @spec replace_range(t(), non_neg_integer(), non_neg_integer(), [entry()]) :: t()
  def replace_range(%__MODULE__{} = store, start, delete_count, inserted) do
    start = min(start, store.size)
    delete_count = min(delete_count, store.size - start)
    work = empty_work()
    {left, tail, work} = split_counted(store.root, start, work)
    {removed, right, work} = split_counted(tail, delete_count, work)
    {digest, removed_chunks} = remove_tree_digest(removed, {store.digest, 0})
    digest = add_entries_digest(inserted, digest)

    {inserted_tree, work} =
      inserted
      |> Enum.chunk_every(@chunk_size)
      |> Enum.with_index()
      |> Enum.reduce({nil, work}, fn {chunk, ordinal}, {tree, acc} ->
        {new_chunk, acc} = chunk_node_counted(chunk, {start, ordinal, store.size}, acc)
        merge_counted(tree, new_chunk, acc)
      end)

    inserted_count = tree_size(inserted_tree)
    {joined, work} = merge_counted(left, inserted_tree, work)
    {root, work} = merge_counted(joined, right, work)

    work = %{
      work
      | rows_visited: delete_count + inserted_count,
        rows_emitted: inserted_count,
        chunks_touched: work.chunks_touched + removed_chunks
    }

    %{
      store
      | root: root,
        size: tree_size(root),
        digest: digest,
        work: work
    }
  end

  @spec replace_at(t(), non_neg_integer(), entry()) :: t()
  def replace_at(store, index, item),
    do: if(index < store.size, do: replace_range(store, index, 1, [item]), else: store)

  @spec insert_at(t(), non_neg_integer(), entry()) :: t()
  def insert_at(store, index, item), do: replace_range(store, index, 0, [item])
  @spec delete_at(t(), non_neg_integer()) :: t()
  def delete_at(store, index),
    do: if(index < store.size, do: replace_range(store, index, 1, []), else: store)

  @spec rebuild(t(), MapSet.t(non_neg_integer()), (non_neg_integer() -> entry())) :: t()
  def rebuild(store, dirty, fun) do
    dirty
    |> Enum.sort()
    |> Enum.reduce(store, fn index, acc -> replace_at(acc, index, fun.(index)) end)
  end

  defp chunk_node([], _salt), do: nil

  defp chunk_node(entries, salt) do
    chunk = {List.to_tuple(entries), line_index(entries)}
    node(:erlang.phash2({salt, hd(entries).id}), nil, chunk, nil)
  end

  # Integers are one byte wide while the chunk stands for fewer than 255 lines, which holds for every chunk of
  # one-line rows and continuations, and four bytes wide otherwise. The first byte says which.
  @spec line_index([entry()]) :: line_index()
  defp line_index(entries) do
    {total, tail, running, groups, leading} =
      Enum.reduce(entries, {0, 0, [], [], 0}, &index_entry/2)

    width = if total < 0xFF, do: 1, else: 4
    earlier = List.duplicate(earlier_chunk(width), leading)
    values = [tail | Enum.reverse(running, [total | earlier ++ Enum.reverse(groups)])]

    case width do
      1 -> :erlang.list_to_binary([1 | values])
      4 -> for value <- values, into: <<4>>, do: <<value::32>>
    end
  end

  # `leading` counts the zero-line entries before the chunk's first group start: their group is in an earlier chunk.
  defp index_entry(%{source_lines: 0}, {0, 0, running, [], leading}),
    do: {0, 0, [0 | running], [], leading + 1}

  defp index_entry(%{source_lines: 0}, {total, tail, running, [start | _] = groups, leading}),
    do: {total, tail, [total | running], [start | groups], leading}

  defp index_entry(%{source_lines: count}, {total, _tail, running, groups, leading}),
    do: {total + count, count, [total | running], [total | groups], leading}

  defp earlier_chunk(1), do: 0xFF
  defp earlier_chunk(4), do: @earlier_chunk

  defp index_width(line_index), do: :binary.at(line_index, 0)

  # A line index of `n` rows holds the width byte and then 1 + (n + 1) + n integers.
  defp index_size(line_index, 1), do: div(byte_size(line_index) - 3, 2)
  defp index_size(line_index, 4), do: div(byte_size(line_index) - 9, 8)

  defp index_tail(line_index, width), do: index_at(line_index, width, 0)
  defp running_lines(line_index, width, row), do: index_at(line_index, width, 1 + row)

  defp index_at(line_index, 1, position), do: :binary.at(line_index, 1 + position)

  defp index_at(line_index, 4, position),
    do: :binary.decode_unsigned(binary_part(line_index, 1 + 4 * position, 4))

  defp chunk_node_counted([], _salt, work), do: {nil, work}

  defp chunk_node_counted(entries, salt, work) do
    work = %{
      work
      | rows_copied: work.rows_copied + length(entries),
        chunks_touched: work.chunks_touched + 1
    }

    {chunk_node(entries, salt), work}
  end

  defp node(priority, left, {entries, line_index} = chunk, right) do
    own_size = tuple_size(entries)
    width = index_width(line_index)
    own_lines = running_lines(line_index, width, own_size)
    lines = tree_lines(left) + own_lines + tree_lines(right)

    {:chunk, make_ref(), priority, tree_size(left) + own_size + tree_size(right), lines, left,
     chunk, right, subtree_tail(left, own_lines, {line_index, width}, right)}
  end

  # The line count of the last group start in a subtree, taken from the rightmost part that has one.
  defp subtree_tail(left, own_lines, {line_index, width}, right) do
    cond do
      tree_lines(right) > 0 -> tree_tail(right)
      own_lines > 0 -> index_tail(line_index, width)
      true -> tree_tail(left)
    end
  end

  defp merge(nil, right), do: right
  defp merge(left, nil), do: left

  defp merge(
         {:chunk, _, lp, _, _, ll, le, lr, _} = left,
         {:chunk, _, rp, _, _, rl, re, rr, _} = right
       ) do
    if lp <= rp, do: node(lp, ll, le, merge(lr, right)), else: node(rp, merge(left, rl), re, rr)
  end

  # Counted variants are used by persistent mutations. Each compared/rebuilt
  # treap node is one touched chunk; each boundary/insert chunk records the
  # exact number of rows copied into its new tuple.
  defp merge_counted(nil, right, work), do: {right, work}
  defp merge_counted(left, nil, work), do: {left, work}

  defp merge_counted(
         {:chunk, _, lp, _, _, ll, le, lr, _} = left,
         {:chunk, _, rp, _, _, rl, re, rr, _} = right,
         work
       ) do
    work = touch_chunk(work)

    if lp <= rp do
      {merged, work} = merge_counted(lr, right, work)
      {node(lp, ll, le, merged), work}
    else
      {merged, work} = merge_counted(left, rl, work)
      {node(rp, merged, re, rr), work}
    end
  end

  defp split_counted(nil, _rank, work), do: {nil, nil, work}
  defp split_counted(tree, rank, work) when rank <= 0, do: {nil, tree, work}

  defp split_counted(tree, rank, work) do
    if rank >= tree_size(tree) do
      {tree, nil, work}
    else
      do_split_counted(tree, rank, work)
    end
  end

  defp do_split_counted(
         {:chunk, _, priority, _, _, left, {entries, _} = chunk, right, _},
         rank,
         work
       ) do
    split_counted_chunk(
      priority,
      left,
      chunk,
      right,
      rank,
      tree_size(left),
      tuple_size(entries),
      touch_chunk(work)
    )
  end

  defp split_counted_chunk(priority, left, chunk, right, rank, left_size, _own, work)
       when rank < left_size do
    {a, b, work} = split_counted(left, rank, work)
    {a, node(priority, b, chunk, right), work}
  end

  defp split_counted_chunk(priority, left, chunk, right, rank, left_size, own, work)
       when rank > left_size + own do
    {a, b, work} = split_counted(right, rank - left_size - own, work)
    {node(priority, left, chunk, a), b, work}
  end

  defp split_counted_chunk(priority, left, {entries, _}, right, rank, left_size, _own, work) do
    within = rank - left_size
    {before, after_entries} = Enum.split(Tuple.to_list(entries), within)
    {before_chunk, work} = chunk_node_counted(before, {priority, :left, within}, work)
    {after_chunk, work} = chunk_node_counted(after_entries, {priority, :right, within}, work)
    {left_tree, work} = merge_counted(left, before_chunk, work)
    {right_tree, work} = merge_counted(after_chunk, right, work)
    {left_tree, right_tree, work}
  end

  defp lookup(root, index) do
    case locate_rank(root, index, &local_rank_header/1) do
      {:ok, {:chunk, _, _, _, _, _, {entries, _}, _, _}, offset, _line} ->
        {:ok, elem(entries, offset)}

      _ ->
        :error
    end
  end

  defp range_entries(_, _, count, acc) when count <= 0, do: acc
  defp range_entries(nil, _, _, acc), do: acc

  defp range_entries({:chunk, _, _, _, _, left, {entries, _}, right, _}, start, count, acc) do
    left_size = tree_size(left)
    own_size = tuple_size(entries)
    last = start + count
    right_start = left_size + own_size
    acc = range_entries(right, max(start - right_start, 0), last - max(start, right_start), acc)

    acc =
      prepend_entries(entries, max(start - left_size, 0), min(last - left_size, own_size), acc)

    range_entries(left, start, min(last, left_size) - start, acc)
  end

  defp prepend_entries(_, first, last, acc) when first >= last, do: acc

  defp prepend_entries(entries, first, last, acc),
    do: prepend_entries(entries, first, last - 1, [elem(entries, last - 1) | acc])

  defp tree_entries(tree, acc), do: range_entries(tree, 0, tree_size(tree), acc)

  defp remove_tree_digest(nil, acc), do: acc

  defp remove_tree_digest({:chunk, _, _, _, _, left, {entries, _}, right, _}, acc) do
    {digest, chunks} = remove_tree_digest(left, acc)
    digest = remove_chunk_digest(entries, tuple_size(entries), digest)
    remove_tree_digest(right, {digest, chunks + 1})
  end

  defp remove_chunk_digest(_entries, 0, digest), do: digest

  defp remove_chunk_digest(entries, remaining, digest) do
    index = remaining - 1
    %{id: id, content_hash: hash} = elem(entries, index)
    remove_chunk_digest(entries, index, ContentDigest.remove(digest, id, hash))
  end

  defp empty_work,
    do: %{rows_visited: 0, rows_copied: 0, rows_emitted: 0, chunks_touched: 0}

  defp touch_chunk(work), do: %{work | chunks_touched: work.chunks_touched + 1}

  defp tree_size(nil), do: 0
  defp tree_size({:chunk, _, _, size, _, _, _, _, _}), do: size

  defp tree_lines(nil), do: 0
  defp tree_lines({:chunk, _, _, _, lines, _, _, _, _}), do: lines

  defp tree_tail(nil), do: 0
  defp tree_tail({:chunk, _, _, _, _, _, _, _, tail}), do: tail

  defp chunk_count(nil), do: 0

  defp chunk_count({:chunk, _, _, _, _, left, _, right, _}),
    do: 1 + chunk_count(left) + chunk_count(right)

  defp local_rank_header({:chunk, _, _, _, _, left, {_, line_index}, right, _}),
    do: {:ok, {left, tree_size(left), tree_lines(left), line_index, right, tree_tail(left)}}

  defp add_entries_digest(entries, digest) do
    Enum.reduce(entries, digest, fn item, acc ->
      ContentDigest.add(acc, item.id, item.content_hash)
    end)
  end
end
