defmodule MingaEditor.State.FileTree do
  @moduledoc """
  File tree sub-state: tree data, focus, and backing buffer.

  Wraps the file-tree-related fields from EditorState into a single
  struct with query and transition helpers. Includes inline editing state
  for new file, new folder, and rename operations.
  """

  alias Minga.Project.FileTree
  alias MingaEditor.FileTree.FilterWalk.Result, as: FilterResult
  alias MingaEditor.FileTree.ProjectCache.Snapshot, as: ProjectCacheSnapshot
  alias MingaEditor.State.FileTree.ClipboardMark
  alias MingaEditor.State.FileTree.Refresh
  alias MingaEditor.State.FileTree.Watchers

  @typedoc """
  Inline editing state for creating files/folders or renaming entries.

  Present while `interaction` is `{:editing, editing()}`. The `editing/1`
  query returns `nil` in every other interaction phase.
  The `index` is the visual position in the visible entry list where
  the editing row appears. For new file/folder, this is the insertion
  point and `parent_path` is the immutable admitted destination. For rename, this is the entry being renamed.
  """
  @type editing_type :: :new_file | :new_folder | :rename
  @type edit_token :: 1..4_294_967_295

  @type editing :: %{
          index: non_neg_integer(),
          text: String.t(),
          type: editing_type(),
          original_name: String.t() | nil,
          parent_path: String.t() | nil,
          source_path: String.t() | nil,
          token: edit_token()
        }

  @type clipboard_operation :: ClipboardMark.operation()
  @type clipboard_mark :: ClipboardMark.t()

  @typedoc "Identity of the latest admitted filter request."
  @type filter_request :: %{
          root: String.t(),
          filter: String.t(),
          token: reference()
        }

  @typedoc "Derived presentation state for the file tree sidebar."
  @type status :: :hidden | :loading | :empty | :ready | {:error, String.t()}

  @typedoc "Single owner tag for resident file-tree content."
  @type content ::
          :closed
          | {:loading, FileTree.t() | nil}
          | {:ready, FileTree.t()}
          | {:error, String.t(), FileTree.t() | nil}

  @typedoc "Explicit visibility phase for the file tree sidebar."
  @type visibility :: :hidden | :visible | :focused

  @typedoc "Explicit user interaction phase for the file tree sidebar."
  @type interaction :: :browse | {:editing, editing()} | :filtering | :help

  @typedoc "File tree sub-state."
  @type t :: %__MODULE__{
          content: content(),
          visibility: visibility(),
          buffer: pid() | nil,
          interaction: interaction(),
          project_root: String.t() | nil,
          original_root: String.t() | nil,
          tree_width: pos_integer(),
          refresh: Refresh.t(),
          clipboard_mark: clipboard_mark() | nil,
          filter_request: filter_request() | nil,
          watchers: Watchers.t(),
          presentation_generation: non_neg_integer(),
          empty_selected: non_neg_integer()
        }

  defstruct content: :closed,
            visibility: :hidden,
            buffer: nil,
            interaction: :browse,
            project_root: nil,
            original_root: nil,
            tree_width: 30,
            refresh: %Refresh{},
            clipboard_mark: nil,
            filter_request: nil,
            watchers: %Watchers{},
            presentation_generation: 0,
            empty_selected: 0

  @doc "The next step an empty folder has preselected."
  @spec empty_selected(t()) :: non_neg_integer()
  def empty_selected(%__MODULE__{empty_selected: selected}), do: selected

  # Another folder's empty state starts on its first step; the same folder keeps the step you moved to across refreshes.
  @spec empty_selected_for_root(t(), String.t()) :: non_neg_integer()
  defp empty_selected_for_root(%__MODULE__{project_root: root, empty_selected: selected}, root),
    do: selected

  defp empty_selected_for_root(%__MODULE__{}, _other_root), do: 0

  @doc "Moves an empty folder's preselected next step by `delta`, staying within its `count` steps."
  @spec move_empty_selection(t(), integer(), pos_integer()) :: t()
  def move_empty_selection(%__MODULE__{empty_selected: selected} = ft, delta, count)
      when is_integer(delta) and is_integer(count) and count > 0,
      do: %{ft | empty_selected: (selected + delta) |> max(0) |> min(count - 1)}

  @spec content(t()) :: content()
  def content(%__MODULE__{content: content}), do: content

  @spec tree(t()) :: FileTree.t() | nil
  def tree(%__MODULE__{content: {:loading, tree}}), do: tree
  def tree(%__MODULE__{content: {:ready, %FileTree{} = tree}}), do: tree
  def tree(%__MODULE__{content: {:error, _reason, tree}}), do: tree
  def tree(%__MODULE__{}), do: nil

  @doc "Returns the committed topology on which selection-based actions can operate."
  @spec resident_tree(t()) :: FileTree.t() | nil
  def resident_tree(%__MODULE__{content: {:ready, %FileTree{entries: entries} = tree}})
      when is_list(entries),
      do: tree

  def resident_tree(%__MODULE__{}), do: nil

  @doc """
  Returns true when the file tree has loaded data.

  A hidden-but-loaded tree is still loaded: the data, buffer, and watchers stay
  alive so refresh handlers keep it fresh. This is intentionally NOT "is the
  sidebar visible" — use `visible?/1` for that. Mixing the two leaks the backing
  buffer (see #2626).
  """
  @spec loaded?(t()) :: boolean()
  def loaded?(%__MODULE__{} = ft), do: match?(%FileTree{}, tree(ft))

  @spec visible?(t()) :: boolean()
  def visible?(%__MODULE__{visibility: visibility}), do: visibility != :hidden

  @spec focused?(t()) :: boolean()
  def focused?(%__MODULE__{visibility: :focused} = ft), do: match?(%FileTree{}, tree(ft))
  def focused?(%__MODULE__{}), do: false

  @spec editing?(t()) :: boolean()
  def editing?(%__MODULE__{} = ft), do: editing(ft) != nil

  @spec editing(t()) :: editing() | nil
  def editing(%__MODULE__{interaction: {:editing, editing}}), do: editing
  def editing(%__MODULE__{}), do: nil

  @spec status(t()) :: status()
  def status(%__MODULE__{visibility: :hidden, content: {:loading, %FileTree{}}}), do: :hidden
  def status(%__MODULE__{visibility: :hidden, content: {:ready, %FileTree{}}}), do: :hidden

  def status(%__MODULE__{visibility: :hidden, content: {:error, _reason, %FileTree{}}}),
    do: :hidden

  def status(%__MODULE__{content: :closed}), do: :hidden
  def status(%__MODULE__{content: {:loading, _tree}}), do: :loading
  def status(%__MODULE__{content: {:error, reason, _tree}}), do: {:error, reason}

  # Naming the first file or folder of an empty folder draws its editing row.
  # The folder is therefore not shown as empty meanwhile.
  def status(%__MODULE__{content: {:ready, %FileTree{}}, interaction: {:editing, _editing}}),
    do: :ready

  def status(%__MODULE__{content: {:ready, %FileTree{} = tree}}), do: classify_tree(tree)

  @spec visible_status?(status()) :: boolean()
  def visible_status?(:hidden), do: false
  def visible_status?(_status), do: true

  @doc "Marks the visible file tree as focused."
  @spec focus(t()) :: t()
  def focus(%__MODULE__{visibility: :visible} = ft), do: %{ft | visibility: :focused}
  def focus(%__MODULE__{} = ft), do: ft

  @doc "Marks the file tree as unfocused."
  @spec unfocus(t()) :: t()
  def unfocus(%__MODULE__{visibility: :focused} = ft), do: %{ft | visibility: :visible}
  def unfocus(%__MODULE__{} = ft), do: ft

  @doc """
  Hides the sidebar while keeping the loaded tree, backing buffer, and watchers.

  Toggling visibility off is a pure layout change: the render model still carries
  the full tree data so showing it again does not rebuild anything (#2626).
  """
  @spec hide(t()) :: t()
  def hide(%__MODULE__{} = ft), do: %{ft | visibility: :hidden, interaction: :browse}

  @spec show(t()) :: t()
  def show(%__MODULE__{} = ft), do: %{ft | visibility: :focused}

  @spec width(t()) :: pos_integer()
  def width(%__MODULE__{} = ft) do
    case tree(ft) do
      %FileTree{width: width} -> width
      nil -> ft.tree_width
    end
  end

  @spec open(t(), FileTree.t(), pid() | nil) :: t()
  def open(%__MODULE__{} = ft, tree, buffer) do
    watchers = Watchers.retarget(ft.watchers, current_tree_roots(ft), tree)
    presentation_generation = generation_for_root(ft, tree.root)

    %{
      ft
      | content: content_for_tree(tree),
        visibility: :focused,
        buffer: buffer,
        interaction: :browse,
        project_root: tree.root,
        original_root: ft.original_root || tree.root,
        empty_selected: 0,
        tree_width: tree.width,
        refresh: refresh_for_tree(ft, tree.root),
        filter_request: nil,
        watchers: watchers,
        presentation_generation: presentation_generation
    }
  end

  @doc """
  Installs a topology whose listings a scan is about to read.

  A tree laid out from resident listings stays visible and actionable while the
  scan reads the directories it is missing. Only a tree with no layout yet, such
  as one whose root was never read, shows the loading state.
  """
  @spec begin_loading_scan(t(), FileTree.t(), keyword()) :: t()
  def begin_loading_scan(%__MODULE__{} = ft, %FileTree{} = tree, opts) do
    # A scan still in flight is superseded, so its pending reveal or creation
    # carries over unless this topology names its own.
    refresh =
      Refresh.prepare_scan(
        Keyword.get(opts, :selection_path, ft.refresh.selection_path),
        ft.refresh.previous_root,
        Keyword.get(opts, :creation, ft.refresh.creation)
      )

    content = if FileTree.resident?(tree), do: content_for_tree(tree), else: loading_content(tree)

    %{
      ft
      | content: content,
        interaction: :browse,
        refresh: refresh,
        filter_request: nil
    }
  end

  @doc """
  Installs rows laid out again from resident listings, with no scan.

  Watcher intent is retargeted only when the expanded directories changed.
  Returns whether it was, so the caller knows to synchronize watchers.
  """
  @spec replace_layout(t(), FileTree.t()) :: {:unchanged | :retargeted, t()}
  def replace_layout(%__MODULE__{} = ft, %FileTree{} = tree) do
    content = content_for_tree(tree)

    case tree(ft) do
      %FileTree{expanded: expanded} when expanded == tree.expanded ->
        {:unchanged, %{ft | content: content, tree_width: tree.width}}

      _changed ->
        watchers = Watchers.retarget(ft.watchers, current_tree_roots(ft), tree)
        {:retargeted, %{ft | content: content, tree_width: tree.width, watchers: watchers}}
    end
  end

  @doc "Returns the topology intent retained across refresh retries."
  @spec refresh_scan_options(t()) :: keyword()
  def refresh_scan_options(%__MODULE__{refresh: %Refresh{} = refresh}) do
    for {key, value} <- [
          selection_path: refresh.selection_path,
          previous_root: refresh.previous_root,
          creation: refresh.creation
        ],
        not is_nil(value),
        do: {key, value}
  end

  @doc "Returns the pending refresh timer to arm after a topology scan completes."
  @spec pending_refresh_timer(t()) :: Refresh.debounce_token() | nil
  def pending_refresh_timer(%__MODULE__{refresh: %Refresh{phase: {:debounced, token, _}}}),
    do: token

  def pending_refresh_timer(%__MODULE__{}), do: nil

  @spec replace_tree(t(), FileTree.t()) :: t()
  def replace_tree(%__MODULE__{} = ft, %FileTree{} = tree) do
    refresh = refresh_for_tree(ft, tree.root)
    watchers = Watchers.retarget(ft.watchers, current_tree_roots(ft), tree)
    presentation_generation = generation_for_root(ft, tree.root)

    %{
      ft
      | content: replacement_content(ft, tree),
        project_root: tree.root,
        empty_selected: empty_selected_for_root(ft, tree.root),
        tree_width: tree.width,
        refresh: refresh,
        filter_request: nil,
        watchers: watchers,
        presentation_generation: presentation_generation
    }
  end

  @doc "Replaces metadata on the current tree without changing topology status or refresh correlation."
  @spec replace_tree_metadata(t(), FileTree.t()) :: t()
  def replace_tree_metadata(%__MODULE__{} = ft, %FileTree{} = tree),
    do: put_content_tree(ft, tree)

  @doc "Marks the sidebar as loading."
  @spec loading(t()) :: t()
  def loading(%__MODULE__{} = ft) do
    %{
      ft
      | content: {:loading, tree(ft)},
        visibility: :visible,
        interaction: :browse,
        filter_request: nil
    }
  end

  @doc "Updates the project root associated with the file tree."
  @spec set_project_root(t(), String.t() | nil) :: t()
  def set_project_root(%__MODULE__{} = ft, nil),
    do: %{ft | project_root: nil, original_root: nil}

  def set_project_root(%__MODULE__{} = ft, root) when is_binary(root) do
    expanded = Path.expand(root)

    %{
      ft
      | project_root: expanded,
        original_root: expanded,
        presentation_generation: generation_for_root(ft, expanded)
    }
  end

  @doc "Publishes an immediate loading tree for a root scan without resolving entries."
  @spec begin_root_scan(t(), FileTree.t(), :project | :reroot) :: t()
  def begin_root_scan(%__MODULE__{} = ft, %FileTree{} = tree, kind)
      when kind in [:project, :reroot] do
    expanded_root = Path.expand(tree.root)
    original_root = if kind == :project, do: expanded_root, else: ft.original_root
    roots = current_tree_roots(ft)
    watchers = Watchers.retarget(ft.watchers, roots, tree)
    presentation_generation = generation_for_root(ft, expanded_root)

    %{
      ft
      | content: loading_content(tree),
        project_root: expanded_root,
        original_root: original_root,
        empty_selected: 0,
        tree_width: tree.width,
        interaction: :browse,
        filter_request: nil,
        refresh: Refresh.prepare_scan(nil, ft.refresh.previous_root || List.first(roots)),
        watchers: watchers,
        presentation_generation: presentation_generation
    }
  end

  @doc "Returns the immutable watcher intent owned by this file tree."
  @spec watcher_intent(t()) :: Watchers.t()
  def watcher_intent(%__MODULE__{} = ft), do: ft.watchers

  @doc "Returns the opaque generation of the current file-tree presentation lifecycle."
  @spec presentation_generation(t()) :: non_neg_integer()
  def presentation_generation(%__MODULE__{presentation_generation: generation}), do: generation

  @doc "Correlates the latest admitted watcher synchronization request."
  @spec track_watcher_request(t(), reference()) :: t()
  def track_watcher_request(%__MODULE__{} = ft, token) when is_reference(token) do
    %{ft | watchers: Watchers.request_admitted(ft.watchers, token)}
  end

  @doc "Collapses watcher lineage only for the latest exact successful request."
  @spec accept_watcher_result(t(), reference(), String.t() | nil) :: {:current | :stale, t()}
  def accept_watcher_result(%__MODULE__{} = ft, token, target) when is_reference(token) do
    case Watchers.synchronized(ft.watchers, token, target) do
      {status, watchers} -> {status, %{ft | watchers: watchers}}
    end
  end

  @doc "Finishes watcher work without discarding cleanup candidates."
  @spec finish_watcher_request(t(), reference()) :: {:current | :stale, t()}
  def finish_watcher_request(%__MODULE__{} = ft, token) when is_reference(token) do
    case Watchers.request_finished(ft.watchers, token) do
      {status, watchers} -> {status, %{ft | watchers: watchers}}
    end
  end

  @doc "Correlates a bounded watcher synchronization retry."
  @spec schedule_watcher_retry(t(), reference()) :: {pos_integer(), t()}
  def schedule_watcher_retry(%__MODULE__{} = ft, token) when is_reference(token) do
    {attempt, watchers} = Watchers.retry_scheduled(ft.watchers, token)
    {attempt, %{ft | watchers: watchers}}
  end

  @doc "Consumes only the current watcher retry timer."
  @spec watcher_retry_elapsed(t(), reference()) :: {:current | :stale, t()}
  def watcher_retry_elapsed(%__MODULE__{} = ft, token) when is_reference(token) do
    case Watchers.retry_elapsed(ft.watchers, token) do
      {status, watchers} -> {status, %{ft | watchers: watchers}}
    end
  end

  @doc "Terminalizes watcher retry correlation after the bounded attempt budget."
  @spec exhaust_watcher_retry(t()) :: t()
  def exhaust_watcher_retry(%__MODULE__{} = ft) do
    %{ft | watchers: Watchers.retry_exhausted(ft.watchers)}
  end

  @doc "Changes the watcher target to cleanup-only while retaining all known roots."
  @spec cleanup_watchers(t()) :: t()
  def cleanup_watchers(%__MODULE__{} = ft) do
    %{ft | watchers: Watchers.cleanup(ft.watchers, current_tree_roots(ft))}
  end

  @doc "Records one debounced request to refresh the open tree."
  @spec request_refresh_debounce(t(), Refresh.debounce_token()) ::
          {:scheduled | :already_scheduled, t()}
  # A scan admitted for a loading tree, or for one laid out from listings, stays
  # authoritative and the refresh runs after it. A listing result merges by read
  # time, so it cannot overwrite newer listings. Any other newer intent supersedes.
  def request_refresh_debounce(
        %__MODULE__{refresh: %Refresh{phase: {:admitted, _, _}}} = ft,
        token
      )
      when is_reference(token) do
    if keeps_admitted_scan?(ft.content) do
      {:already_scheduled, %{ft | refresh: Refresh.defer_debounce(ft.refresh, token)}}
    else
      supersede_refresh(ft, token)
    end
  end

  def request_refresh_debounce(%__MODULE__{} = ft, token) when is_reference(token),
    do: supersede_refresh(ft, token)

  @spec keeps_admitted_scan?(content()) :: boolean()
  defp keeps_admitted_scan?({:loading, _tree}), do: true
  defp keeps_admitted_scan?({:ready, %FileTree{} = tree}), do: FileTree.resident?(tree)
  defp keeps_admitted_scan?(_content), do: false

  @spec supersede_refresh(t(), Refresh.debounce_token()) :: {:scheduled | :already_scheduled, t()}
  defp supersede_refresh(%__MODULE__{} = ft, token) do
    {status, refresh} = Refresh.request_debounce(ft.refresh, token)
    {status, %{ft | refresh: refresh}}
  end

  @doc "Consumes a correlated debounce message and focuses the result on the live tree."
  @spec refresh_debounce_elapsed(t(), Refresh.debounce_token()) ::
          {:ready, FileTree.t(), non_neg_integer(), t()}
          | {:closed, non_neg_integer(), t()}
          | {:stale, t()}
  def refresh_debounce_elapsed(%__MODULE__{} = ft, token) when is_reference(token) do
    case Refresh.debounce_elapsed(ft.refresh, token) do
      {:stale, refresh} ->
        {:stale, %{ft | refresh: refresh}}

      {:current, attempt, refresh} ->
        refresh_debounce_tree(%{ft | refresh: refresh}, attempt)
    end
  end

  @doc "Correlates an admitted typed refresh request with the root it scans."
  @spec track_refresh_request(t(), String.t(), Refresh.request_token()) :: t()
  def track_refresh_request(%__MODULE__{} = ft, root, token)
      when is_binary(root) and is_reference(token) do
    %{ft | refresh: Refresh.request_admitted(ft.refresh, root, token)}
  end

  @doc "Re-arms one pending refresh intent after scheduler admission pressure."
  @spec track_refresh_retry(t(), Refresh.debounce_token()) :: {pos_integer(), t()}
  def track_refresh_retry(%__MODULE__{} = ft, token) when is_reference(token) do
    {attempt, refresh} = Refresh.retry_debounce(ft.refresh, token)
    {attempt, %{ft | refresh: refresh}}
  end

  @doc """
  Atomically accepts a current refresh result or identifies why it cannot apply.

  An unfiltered result merges its listings into the live tree, which keeps the
  expansion and selection the user changed while the scan ran. `selection_path`
  is the scan's requested selection, applied when that path is now visible.
  """
  @spec accept_refresh_result(
          t(),
          String.t(),
          Refresh.request_token(),
          FileTree.t(),
          String.t() | nil
        ) :: {:accepted | :closed | :rerooted | :stale, t()}
  def accept_refresh_result(
        %__MODULE__{} = ft,
        root,
        token,
        %FileTree{} = refreshed_tree,
        selection_path \\ nil
      )
      when is_binary(root) and is_reference(token) do
    case Refresh.request_finished(ft.refresh, root, token) do
      {:stale, refresh} ->
        {:stale, %{ft | refresh: refresh}}

      {:current, refresh} ->
        accept_current_refresh(%{ft | refresh: refresh}, root, refreshed_tree, selection_path)
    end
  end

  @doc "Finishes a failed or canceled current request without changing tree content."
  @spec finish_refresh(t(), String.t(), Refresh.request_token()) ::
          {:current | :closed | :rerooted | :stale, t()}
  def finish_refresh(%__MODULE__{} = ft, root, token)
      when is_binary(root) and is_reference(token) do
    case Refresh.request_finished(ft.refresh, root, token) do
      {:stale, refresh} -> {:stale, %{ft | refresh: refresh}}
      {:current, refresh} -> classify_current_tree(%{ft | refresh: refresh}, root)
    end
  end

  @doc "Marks the sidebar as failed with a displayable reason."
  @spec error(t(), term()) :: t()
  def error(%__MODULE__{} = ft, reason) do
    %{
      ft
      | content: {:error, format_error_reason(reason), tree(ft)},
        visibility: :visible,
        interaction: :browse
    }
  end

  @doc "Reports a refresh failure while preserving the open tree interaction state."
  @spec refresh_failed(t(), term()) :: t()
  def refresh_failed(%__MODULE__{} = ft, reason) do
    %{ft | content: {:error, format_error_reason(reason), tree(ft)}}
  end

  @doc "Installs an empty failed root scan while retaining the requested root."
  @spec root_scan_failed(t(), term()) :: t()
  def root_scan_failed(%__MODULE__{} = ft, reason) do
    file_tree =
      case tree(ft) do
        %FileTree{} = tree -> put_content_tree(ft, FileTree.put_entries(tree, []))
        nil -> ft
      end

    refresh_failed(file_tree, reason)
  end

  @doc "Closes the tree and clears the buffer."
  @spec close(t()) :: t()
  def close(%__MODULE__{} = ft) do
    watchers = Watchers.cleanup(ft.watchers, current_tree_roots(ft))

    %{
      ft
      | content: :closed,
        visibility: :hidden,
        buffer: nil,
        interaction: :browse,
        clipboard_mark: nil,
        filter_request: nil,
        watchers: watchers,
        refresh: Refresh.invalidate(ft.refresh)
    }
  end

  @doc """
  Enters inline editing mode at the given index.

  For new file/folder, `initial_text` is empty.
  """
  @spec start_editing(
          t(),
          non_neg_integer(),
          :new_file | :new_folder,
          String.t(),
          edit_token(),
          String.t()
        ) :: t()
  def start_editing(%__MODULE__{} = ft, index, type, parent_path, token, initial_text \\ "")
      when type in [:new_file, :new_folder] and is_integer(index) and index >= 0 and
             is_binary(parent_path) and
             is_integer(token) and token > 0 and token <= 4_294_967_295 do
    admit_edit(ft, index, type, initial_text, Path.expand(parent_path), nil, token)
  end

  @doc "Enters inline rename mode while retaining the admitted source path as authority."
  @spec start_rename(t(), non_neg_integer(), FileTree.entry(), edit_token()) :: t()
  def start_rename(%__MODULE__{} = ft, index, %{path: path, name: name}, token)
      when is_integer(index) and index >= 0 and is_binary(path) and is_binary(name) and
             is_integer(token) and token > 0 and token <= 4_294_967_295 do
    admit_edit(ft, index, :rename, name, nil, Path.expand(path), token)
  end

  @doc "Accepts native confirmation text only for the currently admitted edit token."
  @spec accept_edit_confirmation(t(), non_neg_integer(), String.t()) ::
          {:accepted | :stale, t()}
  def accept_edit_confirmation(
        %__MODULE__{interaction: {:editing, %{token: token} = editing}} = ft,
        token,
        text
      )
      when is_integer(token) and token >= 0 and is_binary(text) do
    {:accepted, %{ft | interaction: {:editing, %{editing | text: text}}}}
  end

  def accept_edit_confirmation(%__MODULE__{} = ft, token, text)
      when is_integer(token) and token >= 0 and is_binary(text),
      do: {:stale, ft}

  @doc "Updates the text being typed in the inline editor."
  @spec update_editing_text(t(), String.t()) :: t()
  def update_editing_text(%__MODULE__{interaction: {:editing, editing}} = ft, new_text)
      when is_binary(new_text) do
    %{ft | interaction: {:editing, %{editing | text: new_text}}}
  end

  def update_editing_text(%__MODULE__{} = ft, _new_text), do: ft

  @spec admit_edit(
          t(),
          non_neg_integer(),
          editing_type(),
          String.t(),
          String.t() | nil,
          String.t() | nil,
          edit_token()
        ) :: t()
  defp admit_edit(%__MODULE__{} = ft, index, type, text, parent_path, source_path, token) do
    original_name = if type == :rename, do: text, else: nil

    editing = %{
      index: index,
      text: text,
      type: type,
      original_name: original_name,
      parent_path: parent_path,
      source_path: source_path,
      token: token
    }

    %{ft | interaction: {:editing, editing}}
  end

  @doc "Stores a pending file tree clipboard operation."
  @spec mark_clipboard(t(), String.t(), String.t(), boolean(), clipboard_operation()) :: t()
  def mark_clipboard(%__MODULE__{} = ft, path, name, dir?, operation)
      when is_binary(path) and is_binary(name) and is_boolean(dir?) and
             operation in [:copy, :move] do
    %{ft | clipboard_mark: ClipboardMark.new(path, name, dir?, operation)}
  end

  @doc "Clears a pending file tree clipboard operation."
  @spec clear_clipboard(t()) :: t()
  def clear_clipboard(%__MODULE__{} = ft), do: %{ft | clipboard_mark: nil}

  @doc "Starts inline file tree filtering without resolving any rows."
  @spec start_filtering(t()) :: t()
  def start_filtering(%__MODULE__{} = ft) do
    case tree(ft) do
      %FileTree{filter: filter} = tree when filter in [nil, ""] ->
        ft
        |> put_content_tree(FileTree.begin_filter(tree))
        |> then(&%{&1 | interaction: :filtering})

      %FileTree{filter: filter} when is_binary(filter) and filter != "" ->
        ft
        |> update_filter(filter)
        |> then(&%{&1 | interaction: :filtering})

      nil ->
        ft
    end
  end

  @doc "Publishes a loading filter transition without cache or filesystem calls."
  @spec update_filter(t(), String.t()) :: t()
  def update_filter(%__MODULE__{} = ft, filter) when is_binary(filter) and filter != "" do
    case tree(ft) do
      %FileTree{} = tree ->
        tree = tree |> FileTree.put_cached_files(nil) |> FileTree.set_filter(filter)

        %{
          ft
          | content: loading_content(tree),
            filter_request: nil,
            refresh: Refresh.invalidate(ft.refresh)
        }

      nil ->
        ft
    end
  end

  def update_filter(%__MODULE__{} = ft, _filter), do: ft

  @doc "Publishes an unfiltered loading tree while preserving filter-input disposition."
  @spec clear_filter_loading(t(), :keep_open | :dismiss) :: t()
  def clear_filter_loading(%__MODULE__{} = ft, disposition) do
    case tree(ft) do
      %FileTree{} = tree ->
        tree = tree |> FileTree.put_cached_files(nil) |> FileTree.clear_filter()

        %{
          ft
          | content: loading_content(tree),
            interaction: if(disposition == :keep_open, do: :filtering, else: :browse),
            filter_request: nil,
            refresh: Refresh.invalidate(ft.refresh)
        }

      nil ->
        ft
    end
  end

  @doc "Correlates the latest admitted filter request with its exact root and query."
  @spec track_filter_request(t(), String.t(), String.t(), reference()) :: t()
  def track_filter_request(%__MODULE__{} = ft, root, filter, token)
      when is_binary(root) and is_binary(filter) and is_reference(token) do
    expanded_root = Path.expand(root)

    case tree(ft) do
      %FileTree{root: live_root, filter: live_filter} ->
        if Path.expand(live_root) == expanded_root and live_filter == filter and
             is_binary(ft.project_root) and Path.expand(ft.project_root) == expanded_root do
          request = %{root: expanded_root, filter: filter, token: token}
          %{ft | filter_request: request, refresh: Refresh.invalidate(ft.refresh)}
        else
          ft
        end

      _tree ->
        ft
    end
  end

  @doc "Installs a current filter result prepared by a scheduler worker."
  @spec accept_filter_result(t(), String.t(), String.t(), reference(), FilterResult.t()) ::
          {:accepted | :closed | :rerooted | :stale, t()}
  def accept_filter_result(
        %__MODULE__{} = ft,
        root,
        filter,
        token,
        %FilterResult{} = result
      )
      when is_binary(root) and is_binary(filter) and is_reference(token) do
    case classify_filter_request(ft, root, filter, token) do
      :current -> install_filter_result(%{ft | filter_request: nil}, result)
      reason -> {reason, ft}
    end
  end

  @doc "Finishes a current failed or canceled filter request without installing rows."
  @spec finish_filter(t(), String.t(), String.t(), reference()) ::
          {:current | :closed | :rerooted | :stale, t()}
  def finish_filter(%__MODULE__{} = ft, root, filter, token)
      when is_binary(root) and is_binary(filter) and is_reference(token) do
    case classify_filter_request(ft, root, filter, token) do
      :current -> {:current, %{ft | filter_request: nil}}
      reason -> {reason, ft}
    end
  end

  @doc "Reports a current filter failure while preserving recovery on the next query."
  @spec filter_failed(t(), term()) :: t()
  def filter_failed(%__MODULE__{} = ft, reason), do: refresh_failed(ft, reason)

  @doc "Accepts the current filter and leaves the narrowed tree visible."
  @spec accept_filter(t()) :: t()
  def accept_filter(%__MODULE__{interaction: :filtering} = ft), do: %{ft | interaction: :browse}
  def accept_filter(%__MODULE__{} = ft), do: ft

  @doc "Toggles the file tree help overlay."
  @spec toggle_help(t()) :: t()
  def toggle_help(%__MODULE__{interaction: :browse} = ft), do: %{ft | interaction: :help}
  def toggle_help(%__MODULE__{interaction: :help} = ft), do: %{ft | interaction: :browse}
  def toggle_help(%__MODULE__{interaction: :filtering} = ft), do: %{ft | interaction: :help}
  def toggle_help(%__MODULE__{} = ft), do: ft

  @doc "Hides the file tree help overlay."
  @spec hide_help(t()) :: t()
  def hide_help(%__MODULE__{interaction: :help} = ft), do: %{ft | interaction: :browse}
  def hide_help(%__MODULE__{} = ft), do: ft

  @doc "Cancels inline editing, clearing the editing state back to browse."
  @spec cancel_editing(t()) :: t()
  def cancel_editing(%__MODULE__{interaction: {:editing, _}} = ft),
    do: %{ft | interaction: :browse}

  def cancel_editing(%__MODULE__{} = ft), do: ft

  @doc "Replaces the tree data."
  @spec set_tree(t(), FileTree.t() | nil) :: t()
  def set_tree(%__MODULE__{} = ft, nil), do: close(ft)
  def set_tree(%__MODULE__{} = ft, %FileTree{} = tree), do: replace_tree(ft, tree)

  @spec refresh_debounce_tree(t(), non_neg_integer()) ::
          {:ready, FileTree.t(), non_neg_integer(), t()} | {:closed, non_neg_integer(), t()}
  defp refresh_debounce_tree(%__MODULE__{} = ft, attempt) do
    case tree(ft) do
      %FileTree{} = tree -> {:ready, tree, attempt, ft}
      nil -> {:closed, attempt, ft}
    end
  end

  @spec accept_current_refresh(t(), String.t(), FileTree.t(), String.t() | nil) ::
          {:accepted | :closed | :rerooted | :stale, t()}
  defp accept_current_refresh(
         %__MODULE__{} = ft,
         root,
         %FileTree{root: result_root} = refreshed_tree,
         selection_path
       ) do
    expanded_root = Path.expand(root)

    case tree(ft) do
      nil ->
        {:closed, ft}

      %FileTree{root: live_root} = live_tree ->
        case {Path.expand(live_root) == expanded_root,
              is_binary(ft.project_root) and Path.expand(ft.project_root) == expanded_root,
              Path.expand(result_root) == expanded_root, is_nil(ft.filter_request)} do
          {false, _project_matches?, _result_matches?, _filter_idle?} ->
            {:rerooted, ft}

          {true, false, _result_matches?, _filter_idle?} ->
            {:rerooted, ft}

          {true, true, false, _filter_idle?} ->
            {:stale, ft}

          {true, true, true, false} ->
            {:stale, ft}

          {true, true, true, true} ->
            refreshed_tree = settle_refresh(live_tree, refreshed_tree, selection_path)
            ft = cancel_creation_for_missing_parent(ft, refreshed_tree)
            {:accepted, replace_tree(ft, refreshed_tree)}
        end
    end
  end

  @spec cancel_creation_for_missing_parent(t(), FileTree.t()) :: t()
  defp cancel_creation_for_missing_parent(
         %__MODULE__{interaction: {:editing, %{type: type, parent_path: parent}}} = ft,
         %FileTree{root: root, filter: nil, entries: entries}
       )
       when type in [:new_file, :new_folder] and parent != root and is_list(entries) do
    if Enum.any?(entries, &(&1.dir? and &1.path == parent)),
      do: ft,
      else: cancel_editing(ft)
  end

  defp cancel_creation_for_missing_parent(ft, _tree), do: ft

  # A listing scan carries directory listings, not authority over expansion:
  # merge them into the live tree. A filtered scan, or any result that carries
  # only rows, replaces the tree as a whole.
  @spec settle_refresh(FileTree.t(), FileTree.t(), String.t() | nil) :: FileTree.t()
  defp settle_refresh(%FileTree{} = live_tree, %FileTree{} = refreshed_tree, selection_path) do
    if FileTree.filtered?(live_tree) or not FileTree.resident?(refreshed_tree) do
      preserve_refresh_selection(refreshed_tree, live_tree)
    else
      live_tree
      |> FileTree.merge_scan(refreshed_tree)
      |> select_requested_path(selection_path)
    end
  end

  @spec select_requested_path(FileTree.t(), String.t() | nil) :: FileTree.t()
  defp select_requested_path(tree, nil), do: tree

  defp select_requested_path(tree, path) do
    case FileTree.select_path(tree, path) do
      {:ok, selected} -> selected
      :error -> tree
    end
  end

  # Worker cursors belong to the scan's old row ordering. Resolve the selection
  # from the resident tree at acceptance time, including input received in flight.
  @spec preserve_refresh_selection(FileTree.t(), FileTree.t()) :: FileTree.t()
  defp preserve_refresh_selection(refreshed_tree, %FileTree{entries: entries, cursor: cursor})
       when is_list(entries) do
    with %{path: path} <- Enum.at(entries, cursor),
         {:ok, selected_tree} <- FileTree.select_path(refreshed_tree, path) do
      selected_tree
    else
      _missing_selection -> refreshed_tree
    end
  end

  defp preserve_refresh_selection(refreshed_tree, _live_tree), do: refreshed_tree

  @spec classify_current_tree(t(), String.t()) :: {:current | :closed | :rerooted, t()}
  defp classify_current_tree(%__MODULE__{} = ft, root) do
    expanded_root = Path.expand(root)

    case tree(ft) do
      nil ->
        {:closed, ft}

      %FileTree{root: live_root} ->
        if Path.expand(live_root) == expanded_root and is_binary(ft.project_root) and
             Path.expand(ft.project_root) == expanded_root do
          {:current, ft}
        else
          {:rerooted, ft}
        end
    end
  end

  @spec classify_filter_request(t(), String.t(), String.t(), reference()) ::
          :current | :closed | :rerooted | :stale
  defp classify_filter_request(%__MODULE__{} = ft, root, filter, token) do
    expanded_root = Path.expand(root)

    case {tree(ft), ft.filter_request} do
      {nil, _request} ->
        :closed

      {%FileTree{root: live_root, filter: live_filter},
       %{root: ^expanded_root, filter: ^filter, token: ^token}} ->
        if Path.expand(live_root) == expanded_root and live_filter == filter and
             is_binary(ft.project_root) and Path.expand(ft.project_root) == expanded_root do
          :current
        else
          :rerooted
        end

      {_tree, _request} ->
        :stale
    end
  end

  @spec install_filter_result(t(), FilterResult.t()) ::
          {:accepted | :stale, t()}
  defp install_filter_result(
         %__MODULE__{} = ft,
         %FilterResult{root: root, filter: filter, source: :filesystem, entries: entries}
       )
       when is_list(entries) do
    case tree(ft) do
      %FileTree{} = tree ->
        if Path.expand(tree.root) == Path.expand(root) and tree.filter == filter do
          tree = FileTree.put_entries(tree, entries)
          watchers = Watchers.retarget(ft.watchers, [tree.root], tree)
          {:accepted, %{ft | content: content_for_tree(tree), watchers: watchers}}
        else
          {:stale, ft}
        end

      _tree ->
        {:stale, ft}
    end
  end

  defp install_filter_result(
         %__MODULE__{} = ft,
         %FilterResult{
           root: root,
           filter: filter,
           source: :project_cache,
           entries: entries,
           project_cache: %ProjectCacheSnapshot{} = snapshot
         }
       )
       when is_list(entries) do
    case tree(ft) do
      %FileTree{} = tree ->
        if Path.expand(tree.root) == Path.expand(root) and tree.filter == filter and
             snapshot.active? and Path.expand(snapshot.root) == Path.expand(root) do
          tree =
            tree |> FileTree.put_cached_files(snapshot.files) |> FileTree.put_entries(entries)

          content = cache_result_content(tree, snapshot)
          watchers = Watchers.retarget(ft.watchers, [tree.root], tree)
          {:accepted, %{ft | content: content, watchers: watchers}}
        else
          {:stale, ft}
        end

      _tree ->
        {:stale, ft}
    end
  end

  @spec cache_result_content(FileTree.t(), ProjectCacheSnapshot.t()) :: content()
  defp cache_result_content(%FileTree{} = tree, %ProjectCacheSnapshot{
         files: [],
         rebuilding?: true
       }),
       do: {:loading, tree}

  defp cache_result_content(%FileTree{} = tree, %ProjectCacheSnapshot{}),
    do: content_for_tree(tree)

  @spec current_tree_roots(t()) :: [String.t()]
  defp current_tree_roots(%__MODULE__{} = ft) do
    case tree(ft) do
      %FileTree{root: root} -> [root]
      nil -> []
    end
  end

  @spec refresh_for_tree(t(), String.t()) :: Refresh.t()
  defp refresh_for_tree(%__MODULE__{} = ft, root) do
    case tree(ft) do
      %FileTree{root: ^root} -> ft.refresh
      _tree -> Refresh.invalidate(ft.refresh)
    end
  end

  @spec replacement_content(t(), FileTree.t()) :: content()
  defp replacement_content(
         %__MODULE__{content: {:loading, _tree}},
         %FileTree{entries: nil} = tree
       ),
       do: {:loading, tree}

  defp replacement_content(
         %__MODULE__{content: {:error, reason, _tree}},
         %FileTree{entries: nil} = tree
       ),
       do: {:error, reason, tree}

  defp replacement_content(%__MODULE__{content: {:ready, _tree}}, %FileTree{entries: nil} = tree),
    do: {:ready, tree}

  defp replacement_content(%__MODULE__{}, %FileTree{} = tree), do: content_for_tree(tree)

  @spec loading_content(FileTree.t()) :: content()
  defp loading_content(tree), do: {:loading, FileTree.put_entries(tree, [])}

  @spec content_for_tree(FileTree.t()) :: content()
  defp content_for_tree(%FileTree{entries: nil} = tree), do: loading_content(tree)

  defp content_for_tree(%FileTree{} = tree) do
    if FileTree.sidebar_overflow?(tree) do
      {:error, "Too many entries or levels. Filter (/) or open a smaller folder.",
       FileTree.put_entries(tree, [])}
    else
      {:ready, tree}
    end
  end

  @spec put_content_tree(t(), FileTree.t()) :: t()
  defp put_content_tree(%__MODULE__{} = ft, %FileTree{} = tree) do
    content =
      case ft.content do
        {:loading, _tree} -> {:loading, tree}
        {:ready, _tree} -> {:ready, tree}
        {:error, reason, _tree} -> {:error, reason, tree}
        :closed -> content_for_tree(tree)
      end

    %{ft | content: content, tree_width: tree.width}
  end

  @spec classify_tree(FileTree.t()) :: status()
  defp classify_tree(%FileTree{entries: nil}), do: :ready
  defp classify_tree(%FileTree{entries: entries}), do: classify_entries(entries)

  @spec classify_entries([FileTree.entry()]) :: status()
  defp classify_entries([]), do: :empty
  defp classify_entries(_entries), do: :ready

  @spec generation_for_root(t(), String.t()) :: pos_integer()
  defp generation_for_root(%__MODULE__{} = ft, root) do
    expanded_root = Path.expand(root)

    case {ft.content, ft.project_root, ft.presentation_generation} do
      {content, current_root, generation}
      when content != :closed and is_binary(current_root) and generation > 0 ->
        generation_for_expanded_root(current_root, expanded_root, generation)

      {_content, _different_root, generation} ->
        next_presentation_generation(generation)
    end
  end

  @spec generation_for_expanded_root(String.t(), String.t(), pos_integer()) :: pos_integer()
  defp generation_for_expanded_root(current_root, expanded_root, generation) do
    if Path.expand(current_root) == expanded_root,
      do: generation,
      else: next_presentation_generation(generation)
  end

  @spec next_presentation_generation(non_neg_integer()) :: pos_integer()
  defp next_presentation_generation(4_294_967_295), do: 1
  defp next_presentation_generation(generation), do: generation + 1

  @spec format_error_reason(term()) :: String.t()
  defp format_error_reason(reason) when is_atom(reason),
    do: :file.format_error(reason) |> to_string()

  defp format_error_reason(reason), do: inspect(reason)
end
