defmodule Minga.Project.FileTree do
  @moduledoc """
  Pure data structure for a navigable filesystem tree.

  Holds the root path, a set of expanded directories, a cursor position,
  and a show_hidden toggle.

  Each directory's children are cached in `listings` as they were last read
  from disk. Expanding, collapsing, and toggling hidden files lay the visible
  rows out again from those listings without touching the filesystem, the way
  other editors keep their explorers responsive on large trees. A directory
  whose listing is missing, or was marked stale because it was expanded again,
  is reported by `load_requests/1`; the caller reads exactly those directories,
  usually off its own process, and merges them back with `merge_scan/2`.

  A filtered tree keeps the old behaviour: its flat match list is rebuilt by a
  walk or from the project file cache.

  No GenServer; the editor owns this struct in its state.
  """

  alias Minga.Core.FileIdentity
  alias Minga.Project.FileTree.GitStatus

  # Reserve one u16 row slot for the inline naming field outside the listing.
  @max_sidebar_rows 65_534
  # The wire format uses u8 for depth and guide count. The walker emits one guide per depth level.
  @max_sidebar_depth 255
  # Both frontends accept 64 MiB frames. Reserve most of that for the rest of the editor.
  @max_sidebar_bytes 16 * 1024 * 1024

  @typedoc """
  A single visible entry in the tree.

  The `guides` field is a list of booleans, one per ancestor depth level
  (index 0 = depth 0, index 1 = depth 1, etc.). `true` means the ancestor
  at that depth has more siblings below this entry (draw `│`), `false`
  means it was the last child (draw blank). The renderer uses this plus
  `last_child?` to pick `├──` vs `└──` at the entry's own depth.
  """
  @type entry :: %{
          optional(:identity) => FileIdentity.t() | nil,
          path: String.t(),
          name: String.t(),
          dir?: boolean(),
          depth: non_neg_integer(),
          last_child?: boolean(),
          guides: [boolean()]
        }

  @typedoc """
  One child of a listed directory, stat'ed once when its directory was read.

  Fields: name, absolute path, whether it is a directory (following symlinks),
  whether it is itself a symlink (shown, never descended), and its identity.
  """
  @type child :: {String.t(), String.t(), boolean(), boolean(), FileIdentity.t() | nil}

  @typedoc """
  One directory's children as last read, sorted directories first and unfiltered.

  `read_at` is a monotonic timestamp, so a merge keeps the newest read of each directory.
  """
  @type listing :: %{read_at: integer(), children: [child()]}

  @type t :: %__MODULE__{
          root: String.t(),
          expanded: MapSet.t(String.t()),
          cursor: non_neg_integer(),
          show_hidden: boolean(),
          width: pos_integer(),
          git_status: GitStatus.status_map(),
          entries: [entry()] | nil,
          filter: String.t() | nil,
          cached_files: [String.t()] | nil,
          listings: %{String.t() => listing()},
          stale: MapSet.t(String.t())
        }

  @enforce_keys [:root]
  defstruct root: nil,
            expanded: MapSet.new(),
            cursor: 0,
            show_hidden: false,
            width: 30,
            git_status: %{},
            entries: nil,
            filter: nil,
            cached_files: nil,
            listings: %{},
            stale: MapSet.new()

  # ── Construction ──────────────────────────────────────────────────────────

  @doc "Creates a new file tree rooted at the given directory path."
  @spec new(String.t(), keyword()) :: t()
  def new(root, opts \\ []) do
    width = Keyword.get(opts, :width, 30)

    %__MODULE__{
      root: Path.expand(root),
      expanded: MapSet.new([Path.expand(root)]),
      width: width
    }
  end

  # ── Navigation ────────────────────────────────────────────────────────────

  @doc "Moves the cursor up by one entry."
  @spec move_up(t()) :: t()
  def move_up(%__MODULE__{cursor: cursor} = tree) do
    %{tree | cursor: max(cursor - 1, 0)}
  end

  @doc "Moves the cursor down by one entry, clamped to the last visible entry."
  @spec move_down(t()) :: t()
  def move_down(%__MODULE__{} = tree) do
    tree = ensure_entries(tree)
    max_idx = max(Enum.count(tree.entries) - 1, 0)
    %{tree | cursor: min(tree.cursor + 1, max_idx)}
  end

  @doc "Selects the visible entry at the given index, clamped to the current visible range."
  @spec select(t(), integer()) :: t()
  def select(%__MODULE__{} = tree, index) when is_integer(index) do
    tree = ensure_entries(tree)
    max_idx = max(Enum.count(tree.entries) - 1, 0)
    %{tree | cursor: index |> max(0) |> min(max_idx)}
  end

  @doc "Selects an exact resident path, without clamping or consulting the filesystem."
  @spec select_path(t(), String.t()) :: {:ok, t()} | :error
  def select_path(%__MODULE__{entries: entries} = tree, path) when is_list(entries) do
    case Enum.find_index(entries, &(&1.path == path)) do
      nil -> :error
      index -> {:ok, %{tree | cursor: index}}
    end
  end

  def select_path(%__MODULE__{}, _path), do: :error

  # ── Expand / Collapse ─────────────────────────────────────────────────────

  @doc """
  Toggles expand/collapse for the entry at the cursor.

  If the cursor is on a directory, toggles its expanded state.
  If on a file, this is a no-op.
  """
  @spec toggle_expand(t()) :: t()
  def toggle_expand(%__MODULE__{} = tree) do
    cached = ensure_entries(tree)

    case Enum.at(cached.entries, cached.cursor) do
      %{dir?: true, path: path} ->
        if MapSet.member?(cached.expanded, path) do
          relayout(%{cached | expanded: MapSet.delete(cached.expanded, path)})
        else
          open_directory(cached, path)
        end

      _ ->
        cached
    end
  end

  @doc "Collapses all directories, keeping only the root expanded. Resets cursor to 0."
  @spec collapse_all(t()) :: t()
  def collapse_all(%__MODULE__{} = tree) do
    relayout(%{tree | expanded: MapSet.new([tree.root]), cursor: 0})
  end

  @doc "Collapses the directory at cursor, or if on a file/collapsed dir, collapses the parent."
  @spec collapse(t()) :: t()
  def collapse(%__MODULE__{} = tree) do
    cached = ensure_entries(tree)

    case Enum.at(cached.entries, cached.cursor) do
      %{dir?: true, path: path} when path != cached.root ->
        if MapSet.member?(cached.expanded, path) do
          # Collapse this directory
          relayout(%{cached | expanded: MapSet.delete(cached.expanded, path)})
        else
          # Already collapsed; jump to parent
          select_path_or_keep(cached, Path.dirname(path))
        end

      %{path: path} when path != cached.root ->
        # File entry; jump to parent directory
        select_path_or_keep(cached, Path.dirname(path))

      _ ->
        cached
    end
  end

  @doc "Expands the directory at cursor. No-op on files or already-expanded dirs."
  @spec expand(t()) :: t()
  def expand(%__MODULE__{} = tree) do
    cached = ensure_entries(tree)

    case Enum.at(cached.entries, cached.cursor) do
      %{dir?: true, path: path} ->
        expand_or_enter(cached, path)

      _ ->
        cached
    end
  end

  @doc "Marks a directory path as expanded and lays the rows out again."
  @spec expand_path(t(), String.t()) :: t()
  def expand_path(%__MODULE__{} = tree, path) when is_binary(path) do
    open_directory(tree, Path.expand(path))
  end

  @spec expand_or_enter(t(), String.t()) :: t()
  defp expand_or_enter(tree, path) do
    if MapSet.member?(tree.expanded, path) do
      # Already expanded; move cursor to first child.
      # Entries are already cached and valid (no structural change).
      child_idx = tree.cursor + 1

      if child_idx < Enum.count(tree.entries), do: %{tree | cursor: child_idx}, else: tree
    else
      open_directory(tree, path)
    end
  end

  # A directory that opens again shows its cached children at once. Its listing
  # is marked stale because collapsed directories are not watched, so the caller
  # re-reads it in the background.
  @spec open_directory(t(), String.t()) :: t()
  defp open_directory(tree, path) do
    if MapSet.member?(tree.expanded, path) do
      tree
    else
      relayout(%{
        tree
        | expanded: MapSet.put(tree.expanded, path),
          stale: MapSet.put(tree.stale, path)
      })
    end
  end

  # ── Visibility toggle ────────────────────────────────────────────────────

  @doc "Toggles visibility of hidden files (dotfiles)."
  @spec toggle_hidden(t()) :: t()
  def toggle_hidden(%__MODULE__{} = tree) do
    relayout(%{tree | show_hidden: not tree.show_hidden})
  end

  # ── Queries ───────────────────────────────────────────────────────────────

  @doc """
  Returns the entry at the current cursor position, or nil if empty.

  This reads from the cached entries if available. For performance-sensitive
  callers that will call this repeatedly, call `ensure_entries/1` first to
  populate the cache; subsequent calls on the same struct will use it.
  """
  @spec selected_entry(t()) :: entry() | nil
  def selected_entry(%__MODULE__{} = tree) do
    Enum.at(visible_entries(tree), tree.cursor)
  end

  @doc """
  Returns the flat list of currently visible entries.

  Returns cached entries if available. Otherwise walks the directory tree
  starting from root, descending into expanded directories. Results are
  sorted: directories first, then files, both alphabetically. Hidden
  files are excluded unless `show_hidden` is true.

  Note: this returns only the list, not the updated struct. If the cache
  was empty, the computed entries are not stored back in the struct.
  Callers that need repeated access should call `ensure_entries/1` first
  to populate the cache, then read `.entries` or call this function on
  the returned struct.
  """
  @spec visible_entries(t()) :: [entry()]
  def visible_entries(%__MODULE__{} = tree) do
    ensure_entries(tree).entries
  end

  @doc """
  Returns the tree with entries guaranteed to be populated.

  If entries are already cached, returns the tree unchanged. Otherwise an
  unfiltered tree reads its missing listings synchronously and lays them out,
  and a filtered tree computes its match list. Use this when you need to read
  entries multiple times from the same tree without redundant filesystem walks.
  """
  @spec ensure_entries(t()) :: t()
  def ensure_entries(%__MODULE__{entries: entries} = tree) when is_list(entries), do: tree

  def ensure_entries(%__MODULE__{} = tree) do
    if active_filter?(tree),
      do: %{tree | entries: fresh_entries(tree)},
      else: walk_span(tree, &load_listings/1)
  end

  # ── Directory listings ───────────────────────────────────────────────────

  @doc "Whether a substring filter currently narrows the tree to a flat match list."
  @spec filtered?(t()) :: boolean()
  def filtered?(%__MODULE__{} = tree), do: active_filter?(tree)

  @doc """
  Whether the visible rows are laid out from resident listings.

  True for an unfiltered tree whose root has been read. Directories below the
  root may still be waiting for their listings; see `load_requests/1`.
  """
  @spec resident?(t()) :: boolean()
  def resident?(%__MODULE__{entries: entries, root: root, listings: listings} = tree)
      when is_list(entries),
      do: not active_filter?(tree) and Map.has_key?(listings, root)

  def resident?(%__MODULE__{}), do: false

  @doc """
  Returns the visible, expanded directories whose listings must be read.

  A directory is requested when its listing is missing or marked stale. Only
  directories the user can see are requested: an expanded directory under a
  collapsed or hidden parent waits until it becomes visible. A filtered tree
  requests nothing; its rows come from a walk or the project file cache.
  """
  @spec load_requests(t()) :: [String.t()]
  def load_requests(%__MODULE__{} = tree) do
    if active_filter?(tree) do
      []
    else
      tree.root |> listing_requests(tree, listing_context(tree), []) |> Enum.reverse()
    end
  end

  @doc """
  Reads every requested listing synchronously and lays out the rows.

  Reading a directory can reveal expanded directories below it, so this repeats
  until nothing visible is missing or stale.
  """
  @spec load_listings(t()) :: t()
  def load_listings(%__MODULE__{} = tree) do
    case load_requests(tree) do
      [] -> relayout(tree)
      dirs -> dirs |> Enum.reduce(tree, &put_listing(&2, &1, read_listing(&1))) |> load_listings()
    end
  end

  @doc """
  Like `load_listings/1`, but fails when the root itself cannot be read.

  The root is read before the walk span starts, so the span covers only the
  directories below it.
  """
  @spec load_checked(t()) :: {:ok, t()} | {:error, File.posix()}
  def load_checked(%__MODULE__{root: root} = tree) do
    needs_root? =
      not active_filter?(tree) and
        (not Map.has_key?(tree.listings, root) or MapSet.member?(tree.stale, root))

    if needs_root? do
      with {:ok, names} <- File.ls(root) do
        tree = put_listing(tree, root, listing_from_names(root, names))
        {:ok, walk_span(tree, &load_listings/1)}
      end
    else
      {:ok, walk_span(tree, &load_listings/1)}
    end
  end

  @doc "Marks one directory's listing stale, so the next load reads it again if it is visible."
  @spec mark_stale(t(), String.t()) :: t()
  def mark_stale(%__MODULE__{} = tree, dir) when is_binary(dir) do
    %{tree | stale: MapSet.put(tree.stale, Path.expand(dir))}
  end

  @doc "Marks every cached listing stale, so the next load reads each visible directory again."
  @spec mark_all_stale(t()) :: t()
  def mark_all_stale(%__MODULE__{listings: listings} = tree) do
    %{tree | stale: listings |> Map.keys() |> MapSet.new() |> MapSet.put(tree.root)}
  end

  @doc """
  Carries the stale marks of an older pending scan into a newer one.

  Used when two scan requests coalesce, so a directory the older request
  wanted to read is still read by the request that replaces it.
  """
  @spec carry_stale(t(), t()) :: t()
  def carry_stale(%__MODULE__{} = newer, %__MODULE__{} = older) do
    %{newer | stale: MapSet.union(newer.stale, older.stale)}
  end

  @doc """
  Merges the listings a scan read into the live tree.

  The live tree keeps its expanded set, display options, and selected path,
  because the user may have changed them while the scan ran. For each directory
  the newer read wins. Git status comes from the scan.
  """
  @spec merge_scan(t(), t()) :: t()
  def merge_scan(%__MODULE__{root: root} = live, %__MODULE__{root: root} = scanned) do
    {listings, stale} =
      Enum.reduce(scanned.listings, {live.listings, live.stale}, fn
        {dir, listing}, {listings, stale} = acc ->
          case Map.fetch(listings, dir) do
            {:ok, %{read_at: read_at}} when read_at >= listing.read_at -> acc
            _older_or_missing -> {Map.put(listings, dir, listing), MapSet.delete(stale, dir)}
          end
      end)

    selected = selected_path(live)

    %{
      live
      | listings: listings,
        stale: stale,
        git_status: scanned.git_status
    }
    |> relayout()
    |> select_path_or_keep(selected)
  end

  @doc """
  Reconciles an authorized scan against the live tree.

  Mergeable listings preserve the live topology and apply a pending selection if it is now visible. A filtered or row-only result replaces the tree and keeps the live selection if it still exists, otherwise retaining the scan's cursor.
  """
  @spec reconcile_scan(t(), t(), String.t() | nil) :: t()
  def reconcile_scan(%__MODULE__{} = live, %__MODULE__{} = scanned, selection_path) do
    if active_filter?(live) or not resident?(scanned) do
      select_path_or_keep(scanned, selected_path(live))
    else
      live
      |> merge_scan(scanned)
      |> select_path_or_keep(selection_path)
    end
  end

  @doc "Whether the complete resident rows exceed the sidebar's supported size."
  @spec sidebar_overflow?(t()) :: boolean()
  def sidebar_overflow?(%__MODULE__{entries: entries}) when is_list(entries),
    do: sidebar_overflow?(entries, @max_sidebar_rows, @max_sidebar_bytes)

  def sidebar_overflow?(%__MODULE__{}), do: false

  @spec sidebar_overflow?([entry()], non_neg_integer(), integer()) :: boolean()
  defp sidebar_overflow?(_entries, _rows, bytes) when bytes < 0, do: true
  defp sidebar_overflow?([], _rows, _bytes), do: false
  defp sidebar_overflow?([_ | _], 0, _bytes), do: true

  defp sidebar_overflow?([%{depth: depth} | _], _rows, _bytes) when depth > @max_sidebar_depth,
    do: true

  defp sidebar_overflow?([entry | rest], rows, bytes) do
    # Absolute path appears twice; relative path is no longer than the absolute path.
    # The remaining fixed, icon, and editing fields fit within this per-row allowance.
    size = 320 + 3 * byte_size(entry.path) + byte_size(entry.name) + entry.depth
    sidebar_overflow?(rest, rows - 1, bytes - size)
  end

  @spec fresh_entries(t(), [String.t()] | nil) :: [entry()]
  defp fresh_entries(tree, root_names \\ nil) do
    case cache_filter_entries(tree) do
      entries when is_list(entries) -> entries
      :no_cache -> walk_entries(tree, root_names)
    end
  end

  @spec walk_entries(t(), [String.t()] | nil) :: [entry()]
  defp walk_entries(%__MODULE__{} = tree, root_names) do
    # Span only the actual filesystem walk (the memoized path above returns
    # early), so `[:minga, :file_tree, :walk]` records real walk cost — its
    # entry count and duration — for spotting large-repo overages (#2367).
    Minga.Telemetry.span_with_stop_metadata(
      [:minga, :file_tree, :walk],
      %{root: tree.root},
      fn ->
        entries = filtered_walk_entries(tree, root_names)
        {entries, %{entry_count: length(entries)}}
      end
    )
  end

  # Spans a listing load with the same event as the filtered walk.
  @spec walk_span(t(), (t() -> t())) :: t()
  defp walk_span(%__MODULE__{} = tree, load) do
    Minga.Telemetry.span_with_stop_metadata(
      [:minga, :file_tree, :walk],
      %{root: tree.root},
      fn ->
        loaded = load.(tree)
        {loaded, %{entry_count: length(loaded.entries || [])}}
      end
    )
  end

  @doc """
  Attaches a cached flat list of project-relative file paths to the tree.

  When set and a filter is active, `ensure_entries/1` builds the flat list of
  matching entries from this cache in memory instead of walking the filesystem.
  Pass `nil` to drop the cache and fall back to the filesystem walk.
  """
  @spec put_cached_files(t(), [String.t()] | nil) :: t()
  def put_cached_files(%__MODULE__{} = tree, cached_files)
      when is_list(cached_files) or is_nil(cached_files) do
    invalidate_entries(%{tree | cached_files: cached_files})
  end

  # Builds flat filtered entries from the cached relative-path list. Returns
  # `:no_cache` when there is no cache or no active filter, so the caller falls
  # back to the filesystem walk (lazy, non-filtered browsing keeps walking).
  @spec cache_filter_entries(t()) :: [entry()] | :no_cache
  defp cache_filter_entries(%__MODULE__{cached_files: nil}), do: :no_cache

  defp cache_filter_entries(%__MODULE__{cached_files: files} = tree) when is_list(files) do
    if active_filter?(tree), do: build_cache_entries(files, tree), else: :no_cache
  end

  @spec build_cache_entries([String.t()], t()) :: [entry()]
  defp build_cache_entries(files, %__MODULE__{filter: filter, root: root} = tree) do
    needle = String.downcase(filter)

    files
    |> Enum.filter(&cache_path_matches?(&1, needle))
    |> maybe_filter_hidden_paths(tree.show_hidden)
    |> Enum.sort()
    |> cache_entries(root)
  end

  @spec cache_entries([String.t()], String.t()) :: [entry()]
  defp cache_entries([], _root), do: []

  defp cache_entries([path | rest], root) do
    [cache_entry(path, root, rest == []) | cache_entries(rest, root)]
  end

  @spec cache_path_matches?(String.t(), String.t()) :: boolean()
  defp cache_path_matches?(rel_path, needle) do
    rel_path |> String.downcase() |> String.contains?(needle)
  end

  @spec maybe_filter_hidden_paths([String.t()], boolean()) :: [String.t()]
  defp maybe_filter_hidden_paths(paths, true), do: paths

  defp maybe_filter_hidden_paths(paths, false) do
    Enum.reject(paths, fn rel_path ->
      rel_path |> Path.split() |> Enum.any?(&String.starts_with?(&1, "."))
    end)
  end

  # Filtered cache matches are presented flat (depth 0, no tree guides): the
  # filtered tree is a flat match list, not a nested expanded view (#2377).
  @spec cache_entry(String.t(), String.t(), boolean()) :: entry()
  defp cache_entry(rel_path, root, is_last) do
    %{
      path: Path.join(root, rel_path),
      name: Path.basename(rel_path),
      dir?: false,
      depth: 0,
      last_child?: is_last,
      guides: []
    }
  end

  @doc """
  Computes the filtered visible entries by walking the filesystem.

  Used by the async no-cache filter fallback (#2377 AC4): it runs the same walk
  `ensure_entries/1` would, but returns just the entry list so the walk can run
  off-process and the result be applied (or dropped if stale) later.
  """
  @spec filtered_walk_entries(t()) :: [entry()]
  def filtered_walk_entries(%__MODULE__{} = tree) do
    filtered_walk_entries(tree, nil)
  end

  @doc "Replaces the cached visible entries with a precomputed list (clamps the cursor)."
  @spec put_entries(t(), [entry()]) :: t()
  def put_entries(%__MODULE__{} = tree, entries) when is_list(entries) do
    max_idx = max(length(entries) - 1, 0)
    %{tree | entries: entries, cursor: min(tree.cursor, max_idx)}
  end

  @doc "Invalidates the visible entries without changing the cursor or cached file paths."
  @spec invalidate_entries(t()) :: t()
  def invalidate_entries(%__MODULE__{} = tree), do: %{tree | entries: nil}

  @doc "Rereads every visible directory, rebuilds the visible entries, and clamps the cursor."
  @spec refresh(t()) :: t()
  def refresh(%__MODULE__{} = tree) do
    if active_filter?(tree),
      do: put_entries(tree, fresh_entries(tree)),
      else: tree |> mark_all_stale() |> walk_span(&load_listings/1)
  end

  @doc """
  Refreshes the tree and clamps its cursor, returning a root listing error unchanged.

  Requires a readable root even when the active filter can use cached paths.
  """
  @spec refresh_checked(t()) :: {:ok, t()} | {:error, File.posix()}
  def refresh_checked(%__MODULE__{} = tree) do
    if active_filter?(tree) do
      with {:ok, root_names} <- File.ls(tree.root) do
        {:ok, put_entries(tree, fresh_entries(tree, root_names))}
      end
    else
      tree |> mark_all_stale() |> load_checked()
    end
  end

  @doc "Re-roots the tree while preserving display options."
  @spec reroot(t(), String.t()) :: t()
  def reroot(%__MODULE__{} = tree, root) when is_binary(root) do
    %__MODULE__{
      root: Path.expand(root),
      expanded: MapSet.new([Path.expand(root)]),
      cursor: 0,
      show_hidden: tree.show_hidden,
      width: tree.width,
      git_status: %{},
      filter: tree.filter
    }
  end

  @doc "Starts filtering without invalidating the currently visible unfiltered entries."
  @spec begin_filter(t()) :: t()
  def begin_filter(%__MODULE__{} = tree), do: %{tree | filter: ""}

  @doc "Sets the active substring filter and resets selection to the first match."
  @spec set_filter(t(), String.t()) :: t()
  def set_filter(%__MODULE__{} = tree, filter) when is_binary(filter) do
    invalidate_entries(%{tree | filter: filter, cursor: 0})
  end

  @doc "Clears the active substring filter and resets selection to the first visible entry."
  @spec clear_filter(t()) :: t()
  def clear_filter(%__MODULE__{} = tree) do
    invalidate_entries(%{tree | filter: nil, cursor: 0})
  end

  @doc "Replaces the cached git status map for the tree."
  @spec replace_git_status(t(), GitStatus.status_map()) :: t()
  def replace_git_status(%__MODULE__{} = tree, git_status) when is_map(git_status) do
    %{tree | git_status: git_status}
  end

  @doc """
  Highlights the given file path in the tree by expanding its parent
  directories and moving the cursor to it.
  """
  @spec reveal(t(), String.t()) :: t()
  def reveal(%__MODULE__{} = tree, file_path) do
    file_path = Path.expand(file_path)

    case select_path(tree, file_path) do
      {:ok, selected} ->
        selected

      :error ->
        tree
        |> prepare_reveal(file_path)
        |> load_listings()
        |> ensure_entries()
        |> select_path_or_keep(file_path)
    end
  end

  @doc "Expands the ancestors of a file without scanning or selecting it."
  @spec prepare_reveal(t(), String.t()) :: t()
  def prepare_reveal(%__MODULE__{} = tree, file_path) do
    file_path
    |> Path.expand()
    |> path_ancestors(tree.root)
    |> Enum.reduce(tree, fn dir, acc ->
      if MapSet.member?(acc.expanded, dir),
        do: acc,
        else: %{acc | expanded: MapSet.put(acc.expanded, dir), stale: MapSet.put(acc.stale, dir)}
    end)
    |> relayout()
  end

  # ── Private ───────────────────────────────────────────────────────────────

  @typep listing_context :: %{show_hidden: boolean(), excludes: MapSet.t(String.t())}

  @spec listing_context(t()) :: listing_context()
  defp listing_context(%__MODULE__{show_hidden: show_hidden}) do
    %{show_hidden: show_hidden, excludes: MapSet.new(Minga.Config.get(:file_find_excludes))}
  end

  # Lays the rows out again from resident listings. A filtered tree, or one whose
  # root has not been read, has no layout yet and is invalidated instead.
  @spec relayout(t()) :: t()
  defp relayout(%__MODULE__{} = tree) do
    if not active_filter?(tree) and Map.has_key?(tree.listings, tree.root),
      do: put_entries(tree, layout_entries(tree)),
      else: invalidate_entries(tree)
  end

  @spec layout_entries(t()) :: [entry()]
  defp layout_entries(%__MODULE__{} = tree) do
    tree.root
    |> layout_dir(0, [], tree, listing_context(tree), [])
    |> Enum.reverse()
  end

  @spec layout_dir(String.t(), non_neg_integer(), [boolean()], t(), listing_context(), [entry()]) ::
          [entry()]
  defp layout_dir(dir, depth, guides, tree, context, entries) do
    case Map.fetch(tree.listings, dir) do
      {:ok, %{children: children}} ->
        children
        |> visible_children(context)
        |> layout_siblings(depth, guides, tree, context, entries)

      :error ->
        entries
    end
  end

  @spec layout_siblings([child()], non_neg_integer(), [boolean()], t(), listing_context(), [
          entry()
        ]) :: [entry()]
  defp layout_siblings([], _depth, _guides, _tree, _context, entries), do: entries

  defp layout_siblings([child | rest], depth, guides, tree, context, entries) do
    {_name, full, _dir?, _symlink?, _identity} = child
    last? = rest == []

    entries = [row(child, depth, guides, last?) | entries]

    entries =
      if descend?(child, tree),
        do: layout_dir(full, depth + 1, guides ++ [not last?], tree, context, entries),
        else: entries

    layout_siblings(rest, depth, guides, tree, context, entries)
  end

  @spec listing_requests(String.t(), t(), listing_context(), [String.t()]) :: [String.t()]
  defp listing_requests(dir, tree, context, requests) do
    case Map.fetch(tree.listings, dir) do
      {:ok, %{children: children}} ->
        requests = if MapSet.member?(tree.stale, dir), do: [dir | requests], else: requests

        children
        |> visible_children(context)
        |> Enum.reduce(requests, &child_requests(&1, tree, context, &2))

      :error ->
        [dir | requests]
    end
  end

  @spec child_requests(child(), t(), listing_context(), [String.t()]) :: [String.t()]
  defp child_requests({_name, full, _dir?, _symlink?, _identity} = child, tree, context, requests) do
    if descend?(child, tree),
      do: listing_requests(full, tree, context, requests),
      else: requests
  end

  # Expanded real directories are descended. Symlinks are shown but never followed.
  @spec descend?(child(), t()) :: boolean()
  defp descend?({_name, full, dir?, symlink?, _identity}, tree),
    do: dir? and not symlink? and MapSet.member?(tree.expanded, full)

  @spec visible_children([child()], listing_context()) :: [child()]
  defp visible_children(children, context) do
    Enum.filter(children, fn {name, _full, _dir?, _symlink?, _identity} ->
      visible_name?(name, context)
    end)
  end

  @spec visible_name?(String.t(), listing_context() | walk_context()) :: boolean()
  defp visible_name?(name, %{excludes: excludes, show_hidden: show_hidden}) do
    not MapSet.member?(excludes, name) and (show_hidden or not String.starts_with?(name, "."))
  end

  @spec put_listing(t(), String.t(), [child()]) :: t()
  defp put_listing(%__MODULE__{} = tree, dir, children) do
    listing = %{read_at: System.monotonic_time(), children: children}

    %{
      tree
      | listings: Map.put(tree.listings, dir, listing),
        stale: MapSet.delete(tree.stale, dir)
    }
  end

  # An unreadable directory lists no children, as the walk always did.
  @spec read_listing(String.t()) :: [child()]
  defp read_listing(dir) do
    case File.ls(dir) do
      {:ok, names} -> listing_from_names(dir, names)
      {:error, _reason} -> []
    end
  end

  @spec listing_from_names(String.t(), [String.t()]) :: [child()]
  defp listing_from_names(dir, names) do
    names
    |> Enum.map(&stat_child(dir, &1))
    |> sort_children()
  end

  @spec sort_children([child()]) :: [child()]
  defp sort_children(children) do
    Enum.sort_by(children, fn {name, _full, dir?, _symlink?, _identity} ->
      {if(dir?, do: 0, else: 1), String.downcase(name)}
    end)
  end

  @spec selected_path(t()) :: String.t() | nil
  defp selected_path(%__MODULE__{entries: entries, cursor: cursor}) when is_list(entries) do
    case Enum.at(entries, cursor) do
      %{path: path} -> path
      nil -> nil
    end
  end

  defp selected_path(%__MODULE__{}), do: nil

  @typep walk_context :: %{
           root: String.t(),
           expanded: MapSet.t(String.t()),
           show_hidden: boolean(),
           excludes: MapSet.t(String.t()),
           needle: String.t() | nil
         }

  @spec filtered_walk_entries(t(), [String.t()] | nil) :: [entry()]
  defp filtered_walk_entries(tree, nil) do
    case File.ls(tree.root) do
      {:ok, names} -> filtered_walk_entries(tree, names)
      {:error, _reason} -> []
    end
  end

  defp filtered_walk_entries(tree, root_names) do
    context = %{
      root: tree.root,
      expanded: tree.expanded,
      show_hidden: tree.show_hidden,
      excludes: MapSet.new(Minga.Config.get(:file_find_excludes)),
      needle: if(active_filter?(tree), do: String.downcase(tree.filter))
    }

    root_names
    |> walk_listed(tree.root, 0, context, [], [])
    |> Enum.reverse()
  end

  # A child after a single stat pass: its name, absolute path, whether it is a
  # directory (following symlinks, so a symlink-to-dir counts), and whether it
  # is itself a symlink (so the walk shows it but never descends into it).
  @typep stat_child :: child()

  @spec walk(String.t(), non_neg_integer(), walk_context(), [boolean()], [entry()]) :: [entry()]
  defp walk(dir_path, depth, context, guides, entries) do
    case File.ls(dir_path) do
      {:ok, names} -> walk_listed(names, dir_path, depth, context, guides, entries)
      {:error, _reason} -> entries
    end
  end

  @spec walk_listed(
          [String.t()],
          String.t(),
          non_neg_integer(),
          walk_context(),
          [boolean()],
          [entry()]
        ) :: [entry()]
  defp walk_listed(names, dir_path, depth, context, guides, entries) do
    children =
      for name <- names, visible_name?(name, context) do
        stat_child(dir_path, name)
      end

    children
    |> sort_children()
    |> walk_siblings(depth, context, guides, entries)
  end

  @spec walk_siblings([stat_child()], non_neg_integer(), walk_context(), [boolean()], [entry()]) ::
          [entry()]
  defp walk_siblings([], _depth, _context, _guides, entries), do: entries

  defp walk_siblings([child | rest], depth, context, guides, entries) do
    entries = walk_entry(child, depth, context, guides, rest == [], entries)
    walk_siblings(rest, depth, context, guides, entries)
  end

  # Stats a child exactly once (plus a single follow-stat only for symlinks),
  # replacing the previous `File.dir?` (sort) + `File.dir?` (walk_entry) +
  # `File.lstat` (descend guard) per child.
  @spec stat_child(String.t(), String.t()) :: stat_child()
  defp stat_child(dir_path, name) do
    full = Path.join(dir_path, name)

    case File.lstat(full, time: :posix) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        {name, full, true, false, FileIdentity.from_stat(stat)}

      {:ok, %File.Stat{type: :symlink} = stat} ->
        {name, full, symlink_target_dir?(full), true, FileIdentity.from_stat(stat)}

      {:ok, %File.Stat{} = stat} ->
        {name, full, false, false, FileIdentity.from_stat(stat)}

      {:error, _reason} ->
        {name, full, false, false, nil}
    end
  end

  @spec symlink_target_dir?(String.t()) :: boolean()
  defp symlink_target_dir?(full) do
    case File.stat(full) do
      {:ok, %File.Stat{type: :directory}} -> true
      _ -> false
    end
  end

  @spec walk_entry(
          stat_child(),
          non_neg_integer(),
          walk_context(),
          [boolean()],
          boolean(),
          [entry()]
        ) :: [entry()]
  defp walk_entry(
         {name, full, dir?, symlink?, _identity} = child,
         depth,
         context,
         parent_guides,
         is_last,
         entries
       ) do
    entries =
      if filter_match?(name, full, context) do
        [row(child, depth, parent_guides, is_last) | entries]
      else
        entries
      end

    # Descend even when the directory did not match, but never follow symlinks.
    if dir? and not symlink? and
         (context.needle != nil or MapSet.member?(context.expanded, full)) do
      # Children need to know: at this entry's depth, are there more siblings?
      # If this entry is NOT the last child, its depth column should draw │.
      child_guides = Enum.concat(parent_guides, [not is_last])
      walk(full, depth + 1, context, child_guides, entries)
    else
      entries
    end
  end

  @spec row(child(), non_neg_integer(), [boolean()], boolean()) :: entry()
  defp row({name, path, dir?, _symlink?, identity}, depth, guides, last?) do
    %{
      path: path,
      name: name,
      dir?: dir?,
      identity: identity,
      depth: depth,
      last_child?: last?,
      guides: guides
    }
  end

  @spec filter_match?(String.t(), String.t(), walk_context()) :: boolean()
  defp filter_match?(_name, _full, %{needle: nil}), do: true

  defp filter_match?(name, full, %{needle: needle, root: root}) do
    String.contains?(String.downcase(name), needle) or
      full |> Path.relative_to(root) |> String.downcase() |> String.contains?(needle)
  end

  @spec active_filter?(t()) :: boolean()
  defp active_filter?(%__MODULE__{filter: filter}) when is_binary(filter), do: filter != ""
  defp active_filter?(%__MODULE__{}), do: false

  @doc "Selects a path in the existing rows, keeping the cursor when the path is absent or not visible."
  @spec select_path_or_keep(t(), String.t() | nil) :: t()
  def select_path_or_keep(%__MODULE__{} = tree, nil), do: tree

  def select_path_or_keep(%__MODULE__{} = tree, path) do
    case select_path(tree, path) do
      {:ok, selected} -> selected
      :error -> tree
    end
  end

  @spec path_ancestors(String.t(), String.t()) :: [String.t()]
  defp path_ancestors(path, root) do
    do_ancestors(Path.dirname(path), root, [])
  end

  @spec do_ancestors(String.t(), String.t(), [String.t()]) :: [String.t()]
  defp do_ancestors(path, root, acc) when path == root, do: [root | acc]

  defp do_ancestors(path, root, acc) do
    if String.starts_with?(path, root) do
      do_ancestors(Path.dirname(path), root, [path | acc])
    else
      acc
    end
  end
end
