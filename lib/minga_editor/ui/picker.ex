defmodule MingaEditor.UI.Picker do
  @moduledoc """
  Generic filterable picker data structure with fuzzy/orderless matching.

  A picker holds a list of items and lets the user filter them by typing
  a query string, navigate with up/down, and select an item. The picker
  is a pure data structure with no side effects — the editor owns the
  rendering and action dispatch.

  ## Fuzzy matching

  The query is split on whitespace into segments. Each segment must match
  independently somewhere in the candidate label or description (orderless).
  Candidates are scored by match quality and sorted best-first:

  - Exact prefix match scores highest
  - Contiguous substring match scores well
  - Fuzzy character-by-character match scores lower
  - Shorter candidates score higher (tighter match)

  ## Groups

  Items may carry a `group` (see `MingaEditor.UI.Picker.Item`), which frontends draw as a section header. The filtered list always keeps the items of one group next to each other, so each group has exactly one header. With an empty query the source order is kept, so a source lists its groups in the order it wants. With a query, the group that holds the best match comes first and items within a group stay in score order; the first row is still the best match. A group without a matching item drops out with its header. A group's subgroups (`Item.subgroup`) are kept together inside it the same way. Items without a group count as one more group. Pickers without groups are unaffected.

  ## Usage

      alias MingaEditor.UI.Picker.Item

      picker = Picker.new([
        %Item{id: "pid1", label: "README.md", description: "/project/README.md"},
        %Item{id: "pid2", label: "config.exs", description: "/project/config/config.exs [+]"}
      ], title: "Switch buffer")

      picker = Picker.type_char(picker, "r")
      # filtered to items matching "r"

      picker = Picker.move_down(picker)
      %Item{id: id} = Picker.selected_item(picker)
  """

  @enforce_keys [:items, :title]
  defstruct items: [],
            candidates: [],
            query: "",
            match_query: "",
            selected: 0,
            filtered: [],
            match_count: 0,
            max_visible: 10,
            results: :bounded,
            title: "",
            empty: nil

  alias Minga.Core.SelectionWindow
  alias MingaEditor.UI.Picker.Candidate
  alias MingaEditor.UI.Picker.Empty
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Scorer

  # Keep the best matches for ordinary pickers, including large file lists.
  # Complete catalogs can opt out without increasing the visible window.
  @result_limit 200

  @typedoc "A picker item struct."
  @type item :: Item.t()

  @typedoc "Picker state and its bounded navigation results."
  @type t :: %__MODULE__{
          items: [Item.t()],
          candidates: [Candidate.t()],
          query: String.t(),
          match_query: String.t(),
          selected: non_neg_integer(),
          filtered: [Item.t()],
          match_count: non_neg_integer(),
          max_visible: pos_integer(),
          results: :bounded | :all,
          title: String.t(),
          empty: Empty.t() | nil
        }

  @type option ::
          {:title, String.t()} | {:max_visible, pos_integer()} | {:results, :bounded | :all}

  # ── Constructor ──────────────────────────────────────────────────────────────

  @doc "Creates a new picker with the given items."
  @spec new([item()], [option()]) :: t()
  def new(items, opts \\ []) when is_list(items) do
    title = Keyword.get(opts, :title, "")
    max_visible = Keyword.get(opts, :max_visible, 10)

    refilter(%__MODULE__{
      items: items,
      candidates: Candidate.from_items(items),
      title: title,
      max_visible: max_visible,
      results: Keyword.get(opts, :results, :bounded),
      filtered: items,
      query: "",
      match_query: "",
      selected: 0
    })
  end

  @doc "Replaces the item list and refilters against the current query."
  @spec replace_items(t(), [item()]) :: t()
  def replace_items(%__MODULE__{} = picker, items) when is_list(items) do
    put_candidates(picker, items, Candidate.from_items(items))
  end

  @doc """
  Installs an already-built candidate cache (and its source items) and refilters
  against the current query.

  This is the cheap half of `replace_items/2`: it skips the O(n)
  `Candidate.from_items/1` normalization (downcase, grapheme split, search-text
  join) because the caller has already done it. The async picker fetch builds the
  candidates in its background Task and hands them here, so the editor's input
  loop never pays that cost on large directories (#2628). Behavior is identical to
  `replace_items/2` given `candidates == Candidate.from_items(items)`.
  """
  @spec put_candidates(t(), [item()], [Candidate.t()]) :: t()
  def put_candidates(%__MODULE__{} = picker, items, candidates)
      when is_list(items) and is_list(candidates) do
    refilter(%{picker | items: items, candidates: candidates})
  end

  # ── Query manipulation ──────────────────────────────────────────────────────

  @doc "Appends a character to the query and refilters."
  @spec type_char(t(), String.t()) :: t()
  def type_char(%__MODULE__{query: query} = picker, char) when is_binary(char) do
    filter(picker, query <> char)
  end

  @doc "Removes the last character from the query and refilters."
  @spec backspace(t()) :: t()
  def backspace(%__MODULE__{query: ""} = picker), do: picker

  def backspace(%__MODULE__{query: query} = picker) do
    new_query = String.slice(query, 0, String.length(query) - 1)
    filter(picker, new_query)
  end

  @doc "Sets the query to an exact value and refilters."
  @spec filter(t(), String.t()) :: t()
  def filter(%__MODULE__{} = picker, query) when is_binary(query) do
    filter_with_match_query(picker, query, query)
  end

  @doc "Sets visible query text while filtering against a source-owned match query."
  @spec filter_with_match_query(t(), String.t(), String.t()) :: t()
  def filter_with_match_query(%__MODULE__{} = picker, query, match_query)
      when is_binary(query) and is_binary(match_query) do
    refilter(%{picker | query: query, match_query: match_query})
  end

  @doc "Completes the query with the selected suggestion, without activating it."
  @spec complete(t(), String.t(), item()) :: t()
  def complete(%__MODULE__{} = picker, text, %Item{} = item) when is_binary(text) do
    %{
      picker
      | query: text,
        match_query: text,
        filtered: [%{item | match_positions: []}],
        match_count: 1,
        selected: 0
    }
  end

  @doc "Offers a derived item without adding it to the searchable candidates."
  @spec offer_fallback(t(), item() | nil) :: t()
  def offer_fallback(%__MODULE__{filtered: []} = picker, %Item{} = item),
    do: %{picker | filtered: [item], selected: 0}

  def offer_fallback(%__MODULE__{} = picker, _item), do: picker

  @doc """
  Offers a source's next steps when nothing matches: the rows take the place of results, the first one selected, and the header is kept for the frontends.

  The offer lasts until the next filter or item change, which replaces it with real results.
  """
  @spec offer_empty(t(), Empty.t()) :: t()
  def offer_empty(%__MODULE__{filtered: []} = picker, %Empty{rows: rows} = empty),
    do: %{picker | filtered: rows, selected: 0, empty: Empty.header(empty)}

  def offer_empty(%__MODULE__{} = picker, %Empty{}), do: picker

  @doc "True while the picker has nothing to filter, so it takes list keys instead of text."
  @spec list_keys?(t()) :: boolean()
  def list_keys?(%__MODULE__{empty: %Empty{typing?: false}}), do: true
  def list_keys?(%__MODULE__{}), do: false

  @doc "True while the picker shows a source's next steps instead of results."
  @spec offering_next_steps?(t()) :: boolean()
  def offering_next_steps?(%__MODULE__{empty: %Empty{}}), do: true
  def offering_next_steps?(%__MODULE__{}), do: false

  # ── Navigation ──────────────────────────────────────────────────────────────

  @doc "Moves the selection down by one (wraps around)."
  @spec move_down(t()) :: t()
  def move_down(%__MODULE__{filtered: []} = picker), do: picker

  def move_down(%__MODULE__{selected: sel, filtered: filtered} = picker) do
    %{picker | selected: rem(sel + 1, length(filtered))}
  end

  @doc "Moves the selection up by one (wraps around)."
  @spec move_up(t()) :: t()
  def move_up(%__MODULE__{filtered: []} = picker), do: picker

  def move_up(%__MODULE__{selected: 0, filtered: filtered} = picker) do
    %{picker | selected: length(filtered) - 1}
  end

  def move_up(%__MODULE__{selected: sel} = picker) do
    %{picker | selected: sel - 1}
  end

  @doc """
  Moves the selection down by one page of `rows` items, clamped to the last item.

  `rows` is the number of result rows the frontend shows (`MingaEditor.State.Frontend.picker_page_rows/1`). The picker never derives it: row fit is a presentation fact the frontend owns.
  """
  @spec page_down(t(), pos_integer()) :: t()
  def page_down(%__MODULE__{filtered: []} = picker, rows) when is_integer(rows) and rows > 0,
    do: picker

  def page_down(%__MODULE__{selected: sel, filtered: filtered} = picker, rows)
      when is_integer(rows) and rows > 0 do
    last = length(filtered) - 1
    %{picker | selected: min(sel + rows, last)}
  end

  @doc "Moves the selection up by one page of `rows` items, clamped to the first item. See `page_down/2`."
  @spec page_up(t(), pos_integer()) :: t()
  def page_up(%__MODULE__{filtered: []} = picker, rows) when is_integer(rows) and rows > 0,
    do: picker

  def page_up(%__MODULE__{selected: sel} = picker, rows) when is_integer(rows) and rows > 0 do
    %{picker | selected: max(sel - rows, 0)}
  end

  @doc "Selects the filtered item at `index`; an out-of-range index leaves the picker unchanged."
  @spec select_index(t(), non_neg_integer()) :: t()
  def select_index(%__MODULE__{filtered: filtered} = picker, index) when index >= 0 do
    case Enum.fetch(filtered, index) do
      {:ok, _item} -> %{picker | selected: index}
      :error -> picker
    end
  end

  def select_index(%__MODULE__{} = picker, _index), do: picker

  @doc "Selects the filtered item with `id`; leaves the selection unchanged when no filtered item has it."
  @spec select_id(t(), term()) :: t()
  def select_id(%__MODULE__{} = picker, nil), do: picker

  def select_id(%__MODULE__{filtered: filtered} = picker, id) do
    case Enum.find_index(filtered, &(&1.id == id)) do
      nil -> picker
      index -> %{picker | selected: index}
    end
  end

  # ── Accessors ───────────────────────────────────────────────────────────────

  @doc "Returns the currently selected item, or nil if no items match."
  @spec selected_item(t()) :: item() | nil
  def selected_item(%__MODULE__{filtered: []}), do: nil

  def selected_item(%__MODULE__{filtered: filtered, selected: sel}) do
    Enum.at(filtered, sel)
  end

  @doc "Returns the selected item's id, or nil."
  @spec selected_id(t()) :: term()
  def selected_id(picker) do
    case selected_item(picker) do
      nil -> nil
      %Item{id: id} -> id
    end
  end

  @doc """
  Returns the slice of filtered items visible in the picker window,
  along with the index of the selected item within that slice.

  Returns `{visible_items, selected_offset}`.
  """
  @spec visible_items(t()) :: {[item()], non_neg_integer()}
  def visible_items(%__MODULE__{max_visible: max} = picker), do: visible_items(picker, max)

  @doc "Returns the visible slice using an explicit maximum item count."
  @spec visible_items(t(), non_neg_integer()) :: {[item()], non_neg_integer()}
  def visible_items(%__MODULE__{filtered: filtered, selected: selected}, capacity) do
    SelectionWindow.visible(filtered, selected, capacity)
  end

  @doc "Returns the number of filtered items."
  @spec count(t()) :: non_neg_integer()
  def count(%__MODULE__{filtered: filtered}), do: length(filtered)

  @doc "Returns how many candidates match, including those beyond the bounded list."
  @spec match_count(t()) :: non_neg_integer()
  def match_count(%__MODULE__{match_count: count}), do: count

  @doc "Counts matches eligible for an explicit action without sorting or allocating the full result set."
  @spec count_matching(t(), (item() -> boolean())) :: non_neg_integer()
  def count_matching(%__MODULE__{match_count: 0}, _eligible?), do: 0

  def count_matching(%__MODULE__{filtered: filtered, match_count: count} = picker, eligible?) do
    if length(filtered) == count,
      do: Enum.count(filtered, eligible?),
      else: count_unbounded_matches(picker, eligible?)
  end

  @spec count_unbounded_matches(t(), (item() -> boolean())) :: non_neg_integer()
  defp count_unbounded_matches(picker, eligible?) do
    case split_query(picker.match_query) do
      [] ->
        Enum.count(picker.items, eligible?)

      segments ->
        Enum.count(picker.candidates, fn candidate ->
          eligible?.(candidate.item) and Scorer.score_candidate(candidate, segments) > 0
        end)
    end
  end

  @doc """
  Materializes an exact ordered snapshot for an explicit bulk action. The retained picker list stays bounded, and bulk results do not need highlight positions.
  """
  @spec all_matches(t()) :: [item()]
  def all_matches(%__MODULE__{match_count: 0}), do: []

  def all_matches(%__MODULE__{results: :all, filtered: filtered}), do: filtered

  def all_matches(%__MODULE__{filtered: filtered, match_count: count} = picker) do
    if length(filtered) == count do
      filtered
    else
      case split_query(picker.match_query) do
        [] -> keep_groups_together(picker.items)
        segments -> all_scored_items(picker.candidates, segments)
      end
    end
  end

  @doc "Returns the total number of items (unfiltered)."
  @spec total(t()) :: non_neg_integer()
  def total(%__MODULE__{items: items}), do: length(items)

  # ── Fuzzy matching (public API for rendering) ────────────────────────────────

  @typedoc "0-based character indices of matched characters in a string."
  @type match_positions :: [non_neg_integer()]

  @doc """
  Returns the indices of characters in `text` that match the current query,
  for use in highlighting matched characters during rendering.

  Returns an empty list if the query is empty or doesn't match.

  ## Examples

      iex> MingaEditor.UI.Picker.match_positions("buffer-switch", "b sw")
      [0, 7, 8]

      iex> MingaEditor.UI.Picker.match_positions("README.md", "")
      []
  """
  @spec match_positions(String.t(), String.t()) :: match_positions()
  def match_positions(_text, ""), do: []

  def match_positions(text, query) when is_binary(text) and is_binary(query) do
    segments = split_query(query)

    if segments == [] do
      []
    else
      down_text = String.downcase(text)
      graphemes = String.graphemes(down_text)

      segments
      |> Enum.flat_map(fn segment ->
        fuzzy_match_positions(graphemes, String.graphemes(segment))
      end)
      |> Enum.sort()
      |> Enum.uniq()
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  # Empty query: no scoring, just present the leading slice of the (already
  # source-ordered) items, bounded so huge sources don't materialize every item.
  @spec refilter(t()) :: t()
  defp refilter(%__MODULE__{} = picker), do: filter_results(%{picker | empty: nil})

  @spec filter_results(t()) :: t()

  defp filter_results(%__MODULE__{items: items, match_query: ""} = picker) do
    unscored_results(picker, items)
  end

  defp filter_results(%__MODULE__{candidates: candidates, match_query: match_query} = picker) do
    case split_query(match_query) do
      [] ->
        unscored_results(picker, picker.items)

      segments ->
        {scored, count} = scored_results(picker, candidates, segments)

        filtered =
          scored
          |> Enum.map(&highlight_winner(&1, match_query))
          |> keep_groups_together()

        %{
          picker
          | filtered: filtered,
            match_count: count,
            selected: clamp_selection(picker.selected, length(filtered))
        }
    end
  end

  # Moves every item next to the first item of its group, keeping the groups in order of first
  # appearance and the items of a group in their current (source or score) order. Lists without any
  # group are returned unchanged.
  @spec keep_groups_together([Item.t()]) :: [Item.t()]
  defp keep_groups_together(items) do
    if Enum.any?(items, &(&1.group != nil)), do: gather_groups(items), else: items
  end

  # The same gathering runs once more inside each group, so a group's subgroups stay together too.
  @spec gather_groups([Item.t()]) :: [Item.t()]
  defp gather_groups(items) do
    items
    |> gather_by(& &1.group)
    |> Enum.flat_map(&Enum.concat(gather_by(&1, fn item -> item.subgroup end)))
  end

  # Splits items into runs by `key`, in order of each key's first appearance, keeping the order inside a run.
  @spec gather_by([Item.t()], (Item.t() -> String.t() | nil)) :: [[Item.t()]]
  defp gather_by(items, key) do
    {order, runs} =
      Enum.reduce(items, {[], %{}}, fn item, {order, runs} ->
        k = key.(item)

        case runs do
          %{^k => run} -> {order, %{runs | k => [item | run]}}
          %{} -> {[k | order], Map.put(runs, k, [item])}
        end
      end)

    order |> Enum.reverse() |> Enum.map(&Enum.reverse(Map.fetch!(runs, &1)))
  end

  # Attach match positions only to candidates retained by the picker.
  @spec highlight_winner(Candidate.t(), String.t()) :: Item.t()
  defp highlight_winner(%Candidate{item: %Item{label: label} = item}, query) do
    %{item | match_positions: match_positions(label, query)}
  end

  @spec all_scored_items([Candidate.t()], [String.t()]) :: [item()]
  defp all_scored_items(candidates, segments) do
    candidates
    |> Scorer.all_matches(segments)
    |> Enum.map(& &1.item)
    |> keep_groups_together()
  end

  @spec unscored_results(t(), [Item.t()]) :: t()
  defp unscored_results(picker, items) do
    filtered =
      case picker.results do
        :all -> items
        :bounded -> Enum.take(items, result_limit(picker))
      end
      |> Enum.map(&%{&1 | match_positions: []})
      |> keep_groups_together()

    %{
      picker
      | filtered: filtered,
        match_count: length(items),
        selected: clamp_selection(picker.selected, length(filtered))
    }
  end

  @spec scored_results(t(), [Candidate.t()], [String.t()]) ::
          {[Candidate.t()], non_neg_integer()}
  defp scored_results(%__MODULE__{results: :all}, candidates, segments) do
    scored = Scorer.all_matches(candidates, segments)
    {scored, length(scored)}
  end

  defp scored_results(picker, candidates, segments),
    do: Scorer.top_k(candidates, segments, result_limit(picker))

  @spec result_limit(t()) :: pos_integer()
  defp result_limit(%__MODULE__{max_visible: max_visible}) do
    max(@result_limit, max_visible)
  end

  # Split query into lowercase segments on whitespace, dropping empty segments.
  @spec split_query(String.t()) :: [String.t()]
  defp split_query(query) do
    query
    |> String.downcase()
    |> String.split(~r/\s+/, trim: true)
  end

  # Find the 0-based indices of matched characters for a single segment.
  @spec fuzzy_match_positions([String.t()], [String.t()]) :: [non_neg_integer()]
  defp fuzzy_match_positions(text_graphemes, segment_graphemes) do
    # Prefer contiguous match first (find substring position)
    case find_substring_positions(text_graphemes, segment_graphemes) do
      {:ok, positions} ->
        positions

      :no_match ->
        # Fall back to fuzzy match
        do_fuzzy_positions(text_graphemes, segment_graphemes, 0, [])
    end
  end

  # Find contiguous substring match positions.
  @spec find_substring_positions([String.t()], [String.t()]) ::
          {:ok, [non_neg_integer()]} | :no_match
  defp find_substring_positions(text, segment) do
    seg_len = length(segment)
    text_len = length(text)

    if seg_len > text_len do
      :no_match
    else
      result =
        Enum.find(0..(text_len - seg_len)//1, fn start ->
          Enum.slice(text, start, seg_len) == segment
        end)

      case result do
        nil -> :no_match
        start -> {:ok, Enum.to_list(start..(start + seg_len - 1)//1)}
      end
    end
  end

  @spec do_fuzzy_positions([String.t()], [String.t()], non_neg_integer(), [non_neg_integer()]) ::
          [non_neg_integer()]
  defp do_fuzzy_positions(_text, [], _idx, acc), do: Enum.reverse(acc)
  defp do_fuzzy_positions([], _seg, _idx, _acc), do: []

  defp do_fuzzy_positions([t | t_rest], [s | s_rest] = seg, idx, acc) do
    if t == s do
      do_fuzzy_positions(t_rest, s_rest, idx + 1, [idx | acc])
    else
      do_fuzzy_positions(t_rest, seg, idx + 1, acc)
    end
  end

  @spec clamp_selection(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp clamp_selection(_sel, 0), do: 0
  defp clamp_selection(sel, count), do: min(sel, count - 1)
end
