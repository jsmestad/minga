defmodule MingaEditor.FindFileWorkflow do
  @moduledoc "General Find file entry workflows: `SPC f f` (project search and filesystem browsing) and the `SPC ,` switcher."

  alias Minga.Project
  alias Minga.Project.WorkspaceSnapshot
  alias MingaEditor.PickerUI
  alias MingaEditor.State
  alias MingaEditor.UI.Picker.DirectorySource
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.FilesystemContext
  alias MingaEditor.UI.Picker.FilesystemQuery
  alias MingaEditor.UI.Picker.FindFileSession
  alias MingaEditor.UI.Picker.SwitcherSource

  @doc "Opens general Find file from one captured launch directory and Home anchor."
  @spec open(State.t()) :: State.t()
  def open(%State{} = state) do
    launch_directory = File.cwd!()
    home_directory = Path.expand("~")

    case project_snapshot(state.interaction.project_server) do
      {:ok, %WorkspaceSnapshot{} = workspace} ->
        session = FindFileSession.new(launch_directory, home_directory, workspace)
        PickerUI.open(state, FileSource, FindFileSession.project_context(session))

      {:ok, nil} ->
        session = FindFileSession.new(launch_directory, home_directory, nil)
        context = FilesystemContext.new(FilesystemQuery.initial(session))
        PickerUI.open(state, DirectorySource, context)

      {:error, reason} ->
        PickerUI.open(state, FileSource, %{project_error: project_error(reason)})
    end
  end

  @doc """
  Opens the `SPC ,` switcher: the pinned, changed and recent files, then the rest of the project.

  The project's pins are read first, so the Pinned section is there on the first frame. Outside a project the switcher lists only its sections.
  """
  @spec open_switcher(State.t()) :: State.t()
  def open_switcher(%State{} = state) do
    state = MingaEditor.PinWorkflow.ensure_loaded(state)

    case project_snapshot(state.interaction.project_server) do
      {:ok, %WorkspaceSnapshot{} = workspace} ->
        session = FindFileSession.new(File.cwd!(), Path.expand("~"), workspace)
        PickerUI.open(state, SwitcherSource, FindFileSession.project_context(session))

      {:ok, nil} ->
        PickerUI.open(state, SwitcherSource)

      {:error, reason} ->
        PickerUI.open(state, SwitcherSource, %{project_error: project_error(reason)})
    end
  end

  @spec project_snapshot(GenServer.server()) ::
          {:ok, WorkspaceSnapshot.t() | nil} | {:error, term()}
  defp project_snapshot(project) do
    {:ok, Project.snapshot(project)}
  catch
    :exit, reason -> {:error, reason}
  end

  @spec project_error(term()) :: String.t()
  defp project_error(_reason), do: "Project service is unavailable"
end
