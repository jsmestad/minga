defmodule MingaEditor.UI.Picker.RecentFileSource do
  @moduledoc """
  Picker source for recently opened files in the current project.

  Lists recent files from the current workspace, most recently opened first.
  Selecting a file opens it (or switches to it if already in a buffer).
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Language
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.ProjectFileCandidate

  alias Minga.Project
  alias Minga.Language.Devicon
  alias MingaEditor.UI.Picker.Source

  @impl true
  @spec title() :: String.t()
  def title, do: "Recent files"

  @impl true
  @spec preview?() :: boolean()
  def preview?, do: true

  @impl true
  @spec gui_preview?() :: boolean()
  def gui_preview?, do: true

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{project_server: project}) do
    case Project.recent_file_candidates(project) do
      {root, activation_id, files} ->
        for path <- files,
            {:ok, candidate} <- [ProjectFileCandidate.new(root, path, activation_id)] do
          filename = Path.basename(path)
          dir = Path.dirname(path)
          {icon, color} = filename |> Language.detect_filetype() |> Devicon.icon_and_color()

          %Item{
            id: candidate,
            label: "#{icon} #{filename}",
            search_text: path,
            description: if(dir == ".", do: "", else: dir),
            icon_color: color
          }
        end

      nil ->
        []
    end
  catch
    :exit, _reason -> []
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(item, state), do: FileSource.on_select(item, state)

  @impl true
  @spec selection_disposition(Item.t(), GenServer.server()) :: Source.selection_disposition()
  def selection_disposition(item, project), do: FileSource.selection_disposition(item, project)

  @impl true
  @spec actions(Item.t()) :: [Source.action_entry()]
  def actions(item), do: FileSource.actions(item)

  @impl true
  @spec on_action(term(), Item.t(), term()) :: term()
  def on_action(action, item, state), do: FileSource.on_action(action, item, state)
  @impl true
  def on_cancel(state), do: Source.restore_or_keep(state)
end
