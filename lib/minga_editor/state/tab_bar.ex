defmodule MingaEditor.State.TabBar do
  @moduledoc """
  Traditional editor context snapshots, including the context set aside for Home.
  Buffer processes live in a shared pool.

  ## Invariants

  - `active_id: nil` means no tab is active.
  - When `active_id` is non-nil, it points at an existing tab.
  - Tab ids are unique and monotonically increasing.
  """

  alias Minga.Project.FileRef
  alias MingaEditor.FeatureState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.File
  alias MingaEditor.State.Tab.Context, as: TabContext

  @typedoc "Tab bar state."
  @type t :: %__MODULE__{
          tabs: [Tab.t()],
          active_id: Tab.id() | nil,
          next_id: Tab.id(),
          home_from: Tab.id() | nil
        }

  @enforce_keys [:tabs, :active_id, :next_id]
  defstruct tabs: [],
            active_id: nil,
            next_id: 1,
            # The tab that stepped aside for the project home, read only while no tab is active.
            home_from: nil

  @doc "Creates the initial editor context."
  @spec new(Tab.t()) :: t()
  def new(%Tab{} = tab),
    do: %__MODULE__{tabs: [tab], active_id: tab.id, next_id: tab.id + 1}

  @doc "Creates an empty editor context for startup at Home."
  @spec new_empty() :: t()
  def new_empty, do: %__MODULE__{tabs: [], active_id: nil, next_id: 1}

  @doc "Returns the active tab."
  @spec active(t()) :: Tab.t() | nil
  def active(%__MODULE__{tabs: tabs, active_id: id}) do
    Enum.find(tabs, &(&1.id == id))
  end

  @doc "Returns the tab with the given id, or nil."
  @spec get(t(), Tab.id()) :: Tab.t() | nil
  def get(%__MODULE__{tabs: tabs}, id) do
    Enum.find(tabs, &(&1.id == id))
  end

  @doc "Returns the number of tabs."
  @spec count(t()) :: non_neg_integer()
  def count(%__MODULE__{tabs: tabs}), do: length(tabs)

  @doc "Returns the index of the active tab (0-based), or nil when no tab is active."
  @spec active_index(t()) :: non_neg_integer() | nil
  def active_index(%__MODULE__{tabs: tabs, active_id: id}) do
    Enum.find_index(tabs, &(&1.id == id))
  end

  @doc """
  Adds a new tab after the active tab and makes it active.

  Returns `{updated_tab_bar, new_tab}` so the caller can use the tab's id.
  """
  @spec add(t(), Tab.kind(), String.t()) :: {t(), Tab.t()}
  def add(%__MODULE__{} = tb, kind, label \\ "") do
    {tb, tab} = insert(tb, kind, label)
    {%{tb | active_id: tab.id}, tab}
  end

  @doc """
  Inserts a new tab next to the active tab without switching to it.

  Returns `{updated_tab_bar, new_tab}`. The caller is responsible for
  calling `switch_to/2` or `EditorState.switch_tab/2` to activate it.
  Empty insertion creates the first real tab id without activating it.
  """
  @spec insert(t(), Tab.kind(), String.t()) :: {t(), Tab.t()}
  def insert(%__MODULE__{} = tb, :file, label \\ "") do
    tab = Tab.new_file(tb.next_id, label)

    active_idx = active_index(tb) || length(tb.tabs) - 1
    {before, rest} = Enum.split(tb.tabs, active_idx + 1)
    # credo:disable-for-next-line Credo.Check.Refactor.AppendSingleItem
    new_tabs = before ++ [tab] ++ rest

    {%{tb | tabs: new_tabs, next_id: tb.next_id + 1}, tab}
  end

  @doc "Clears file tabs when the editor transitions to an empty launchpad."
  @spec remove_file_tabs(t()) :: t()
  def remove_file_tabs(%__MODULE__{} = tb), do: %{tb | tabs: [], active_id: nil}

  @doc """
  Removes the tab with the given id.

  If the removed tab was active, switches to the nearest neighbor (prefer
  right, then left). Returns `{:ok, updated_tab_bar}` or `:last_tab` if
  this is the only tab (can't remove the last one).
  """
  @spec remove(t(), Tab.id()) :: {:ok, t()} | :last_tab
  def remove(%__MODULE__{tabs: [_single]}, _id), do: :last_tab

  def remove(%__MODULE__{tabs: tabs, active_id: active_id} = tb, id) do
    idx = Enum.find_index(tabs, &(&1.id == id))

    case idx do
      nil ->
        {:ok, tb}

      _ ->
        new_tabs = List.delete_at(tabs, idx)

        new_active =
          if id == active_id do
            neighbor = Enum.at(new_tabs, min(idx, length(new_tabs) - 1))
            neighbor.id
          else
            active_id
          end

        {:ok, %{tb | tabs: new_tabs, active_id: new_active}}
    end
  end

  @doc "Returns true if a tab with the given id exists."
  @spec has_tab?(t(), Tab.id()) :: boolean()
  def has_tab?(%__MODULE__{tabs: tabs}, id) do
    Enum.any?(tabs, &(&1.id == id))
  end

  @doc "Updates the label of the tab with the given id."
  @spec update_label(t(), Tab.id(), String.t()) :: t()
  def update_label(%__MODULE__{tabs: tabs} = tb, id, label) do
    tabs =
      Enum.map(tabs, fn
        %{id: ^id} = tab -> %{tab | label: label}
        tab -> tab
      end)

    %{tb | tabs: tabs}
  end

  @doc "Switches the active tab to the one with the given id."
  @spec switch_to(t(), Tab.id()) :: t()
  def switch_to(%__MODULE__{tabs: tabs} = tb, id) do
    if Enum.any?(tabs, &(&1.id == id)) do
      %{tb | active_id: id}
    else
      tb
    end
  end

  @doc "Updates the context of the tab with the given id."
  @spec update_context(t(), Tab.id() | nil, Tab.context() | Tab.legacy_context()) :: t()
  def update_context(%__MODULE__{} = tb, nil, _context), do: tb

  def update_context(%__MODULE__{tabs: tabs} = tb, id, context) do
    new_tabs =
      Enum.map(tabs, fn
        %Tab{id: ^id} = tab -> Tab.set_context(tab, context)
        tab -> tab
      end)

    %{tb | tabs: new_tabs}
  end

  @doc "Leaves no tab active, so the project home shows; every tab keeps its snapshot, and the tab that stepped aside is remembered."
  @spec step_aside(t()) :: t()
  def step_aside(%__MODULE__{active_id: active_id} = tb),
    do: %{tb | active_id: nil, home_from: active_id}

  @doc "The tab that stepped aside for the project home, while the home shows (no tab active)."
  @spec stepped_aside(t()) :: Tab.t() | nil
  def stepped_aside(%__MODULE__{active_id: nil, home_from: id} = tb) when is_integer(id),
    do: get(tb, id)

  def stepped_aside(%__MODULE__{}), do: nil

  @doc "Snapshots the outgoing tab, if any, and activates an existing target tab atomically."
  @spec snapshot_and_switch(t(), Tab.id() | nil, Tab.context(), Tab.id()) :: t()
  def snapshot_and_switch(%__MODULE__{} = tab_bar, current_id, context, target_id) do
    if has_tab?(tab_bar, target_id) do
      tab_bar
      |> update_context(current_id, context)
      |> switch_to(target_id)
    else
      tab_bar
    end
  end

  @doc "Rebinds each matching tab to the new logical file identity."
  @spec rebind_buffer_file(t(), pid(), FileRef.t()) :: t()
  def rebind_buffer_file(%__MODULE__{tabs: tabs} = tab_bar, buffer_pid, %FileRef{} = file_ref)
      when is_pid(buffer_pid) do
    tabs =
      Enum.map(tabs, fn tab ->
        if tab_matches_buffer?(tab, buffer_pid), do: Tab.set_file_ref(tab, file_ref), else: tab
      end)

    %{tab_bar | tabs: tabs}
  end

  @doc "Returns every live buffer pid represented by tab snapshots."
  @spec buffer_pids(t()) :: [pid()]
  def buffer_pids(%__MODULE__{tabs: tabs}) do
    tabs
    |> Enum.flat_map(&TabContext.buffer_pids(&1.context))
    |> Enum.uniq()
  end

  @spec replace_matching_tab(t(), Tab.id(), (Tab.t() -> Tab.t())) :: t()
  defp replace_matching_tab(%__MODULE__{tabs: tabs} = tab_bar, tab_id, transition) do
    tabs =
      Enum.map(tabs, fn
        %Tab{id: ^tab_id} = tab -> transition.(tab)
        tab -> tab
      end)

    %{tab_bar | tabs: tabs}
  end

  @spec tab_matches_buffer?(Tab.t(), pid()) :: boolean()
  defp tab_matches_buffer?(
         %Tab{
           kind: :file,
           payload: %File{file_ref: %FileRef{kind: :buffer, buffer_pid: buffer_pid}}
         },
         buffer_pid
       ),
       do: true

  defp tab_matches_buffer?(%Tab{kind: :file, context: context}, buffer_pid) do
    TabContext.active_buffer_pid(context) == buffer_pid
  end

  defp tab_matches_buffer?(%Tab{}, _buffer_pid), do: false

  @doc "Accepts a concrete tab only at its existing stable identity."
  @spec accept_tab(t(), Tab.t()) :: t()
  def accept_tab(%__MODULE__{} = tab_bar, %Tab{id: tab_id} = accepted) do
    replace_matching_tab(tab_bar, tab_id, fn _current -> accepted end)
  end

  @doc "Retargets one tab to a concrete file identity."
  @spec retarget_tab_file(t(), Tab.id(), FileRef.t()) :: t()
  def retarget_tab_file(%__MODULE__{} = tab_bar, tab_id, %FileRef{} = file_ref),
    do: replace_matching_tab(tab_bar, tab_id, &Tab.set_file_ref(&1, file_ref))

  @doc "Removes a dead buffer pid from every saved context."
  @spec scrub_dead_buffer(t(), pid()) :: t()
  def scrub_dead_buffer(%__MODULE__{tabs: tabs} = tb, pid) when is_pid(pid) do
    %{tb | tabs: Enum.map(tabs, &Tab.scrub_buffer(&1, pid))}
  end

  def scrub_dead_buffer(%__MODULE__{} = tb, _pid), do: tb

  @doc "Drops snapshotted feature state owned by a source from every tab context."
  @spec drop_feature_state_source(t(), FeatureState.source()) :: t()
  def drop_feature_state_source(%__MODULE__{tabs: tabs} = tb, source) do
    %{tb | tabs: Enum.map(tabs, &Tab.drop_feature_state_source(&1, source))}
  end

  @doc "Drops snapshotted extension-owned feature state from every tab context."
  @spec drop_extension_feature_state_sources(t()) :: t()
  def drop_extension_feature_state_sources(%__MODULE__{tabs: tabs} = tb) do
    %{tb | tabs: Enum.map(tabs, &Tab.drop_extension_feature_state_sources/1)}
  end

  @doc "Returns file contexts in picker order."
  @spec visible_file_tabs(t()) :: [Tab.file()]
  def visible_file_tabs(%__MODULE__{tabs: tabs}), do: pinned_first(tabs)

  @doc "Returns the editor context to reopen from Home."
  @spec editor_tab(t()) :: Tab.file() | nil
  def editor_tab(%__MODULE__{tabs: tabs, home_from: home_from}) do
    Enum.find(tabs, &(&1.id == home_from)) || List.first(tabs)
  end

  @doc "Finds the saved editor context that represents the given file."
  @spec find_file_tab(t(), FileRef.t()) :: Tab.file() | nil
  def find_file_tab(%__MODULE__{tabs: tabs}, %FileRef{} = file_ref),
    do: Enum.find(tabs, &tab_matches_file_ref?(&1, file_ref))

  @spec pinned_first([Tab.t()]) :: [Tab.t()]
  defp pinned_first(tabs) do
    {pinned, unpinned} = Enum.split_with(tabs, & &1.pinned?)
    pinned ++ unpinned
  end

  @spec tab_matches_file_ref?(Tab.t(), FileRef.t()) :: boolean()
  defp tab_matches_file_ref?(%Tab{} = tab, %FileRef{} = file_ref) do
    case tab_file_ref(tab) do
      %FileRef{} = tab_ref -> FileRef.equal?(tab_ref, file_ref)
      nil -> false
    end
  end

  @spec tab_file_ref(Tab.t()) :: FileRef.t() | nil
  defp tab_file_ref(%Tab{kind: :file, payload: %File{file_ref: %FileRef{} = file_ref}}),
    do: file_ref

  defp tab_file_ref(%Tab{}), do: nil
end
