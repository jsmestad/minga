defmodule MingaEditor.UI.Picker.SidebarSource do
  @moduledoc "Finds registered sidebars and runs their existing actions."

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Extension.Sidebar.Entry
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Empty
  alias MingaEditor.UI.Picker.Item

  @impl true
  @spec title() :: String.t()
  def title, do: "Sidebars"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{picker_ui: %{context: %{sidebar_registry: registry}}}) do
    entries = Sidebar.all(registry)
    active = Sidebar.active_left(entries)
    Enum.map(entries, &item(&1, active))
  end

  @impl true
  @spec empty(Empty.request()) :: Empty.t()
  def empty(%{total: 0}) do
    %Empty{
      title: "No sidebars available",
      why: "Sidebars appear here when their providers are enabled.",
      rows: [],
      typing?: false
    }
  end

  def empty(%{query: query}) do
    %Empty{
      title: "No sidebars match #{Empty.quoted(query)}",
      why: "Try another sidebar name or clear the search.",
      rows: []
    }
  end

  @impl true
  @spec on_select(Item.t(), State.t()) :: State.t()
  def on_select(%Item{id: {source, id}, label: label}, state) do
    case Sidebar.select(state, source, id) do
      {:ok, state} ->
        state

      :unavailable ->
        NoticeWorkflow.publish(state, "Sidebar #{label} is no longer available")

      :no_action_handler ->
        NoticeWorkflow.publish(state, "Sidebar #{label} has no action handler")
    end
  end

  @spec item(Entry.t(), Entry.t() | nil) :: Item.t()
  defp item(%Entry{id: id, source: source} = entry, active) do
    %Item{
      id: {source, id},
      label: entry.display_name,
      description: entry.description,
      search_text: id,
      annotation: if(Entry.actionable?(entry), do: nil, else: "No action handler"),
      active: match?(%Entry{id: ^id, source: ^source}, active)
    }
  end
end
