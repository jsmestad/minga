defmodule MingaEditor.BufferFileIdentity do
  @moduledoc """
  Focused Editor workflow for logical buffer-to-file identity projection.

  `MingaEditor.State.TabBar` owns the identity-preserving tab
  transition. This module derives a project-aware file reference and installs
  the resulting Traditional shell value into the root.
  """

  alias Minga.Buffer
  alias Minga.Project.FileRef
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.BufferLifecycle.FileIdentities
  alias MingaEditor.State.TabBar

  @doc "Rebinds matching tab references after a buffer path changes."
  @spec rebind(EditorState.t(), pid(), String.t() | nil) :: EditorState.t()
  def rebind(%EditorState{} = state, buffer_pid, path)
      when is_pid(buffer_pid) and (is_binary(path) or is_nil(path)) do
    state = BufferRegistry.refresh_file_identity(state, buffer_pid, path)

    case traditional_tab_bar(state.shell_runtime) do
      %TabBar{} = tab_bar ->
        file_ref = rebound_file_ref(state, buffer_pid, path)

        case TabBar.rebind_buffer_file(tab_bar, buffer_pid, file_ref) do
          ^tab_bar -> state
          rebound -> install_tab_bar(state, rebound)
        end

      nil ->
        state
    end
  end

  @spec rebound_file_ref(EditorState.t(), pid(), String.t() | nil) :: FileRef.t()
  defp rebound_file_ref(state, buffer_pid, path) do
    if FileIdentities.remote_path?(state.buffer_lifecycle.file_identities, buffer_pid) do
      FileRef.from_buffer(buffer_pid)
    else
      normalized_path = FileIdentities.path(state.buffer_lifecycle.file_identities, buffer_pid)
      file_ref(buffer_pid, normalized_path || path, state.workspace.file_tree.project_root)
    end
  end

  @doc "Returns every live buffer pid represented by the workspace or tab snapshots."
  @spec known_open_pids(EditorState.t()) :: [pid()]
  def known_open_pids(%EditorState{} = state) do
    tab_pids =
      case traditional_tab_bar(state.shell_runtime) do
        %TabBar{} = tab_bar -> TabBar.buffer_pids(tab_bar)
        nil -> []
      end

    (state.workspace.buffers.list ++ tab_pids)
    |> Enum.filter(&is_pid/1)
    |> Enum.uniq()
  end

  @doc "Returns the project-aware file reference and display name for an active buffer."
  @spec resolve(EditorState.t(), pid()) :: {:ok, FileRef.t(), String.t()}
  def resolve(%EditorState{} = state, buffer_pid) when is_pid(buffer_pid) do
    case Buffer.file_path(buffer_pid) do
      path when is_binary(path) ->
        file_ref = file_ref(buffer_pid, path, project_root(state.workspace))
        label = if file_ref.kind == :path, do: file_ref.display_name, else: Path.basename(path)
        {:ok, file_ref, label}

      _missing_path ->
        file_ref = FileRef.from_buffer(buffer_pid)
        {:ok, file_ref, file_ref.display_name}
    end
  end

  @doc "Derives a project reference only for a locally backed buffer."
  @spec file_ref(pid(), String.t() | nil, String.t() | nil, String.t() | nil) :: FileRef.t()
  def file_ref(buffer_pid, path, root, label \\ nil) do
    ref =
      if is_binary(path) and Buffer.file_identities(buffer_pid) != [] do
        project_file_ref(root, path)
      end

    case ref do
      {:ok, file_ref} -> file_ref
      _fallback when is_nil(label) -> FileRef.from_buffer(buffer_pid)
      _fallback -> FileRef.from_buffer(buffer_pid, label)
    end
  end

  # A file with no project and no opened folder belongs to no root.
  # Asking the file server for the process directory here would block the Editor and name a folder nobody chose.
  @spec project_root(SessionState.t()) :: String.t() | nil
  defp project_root(%SessionState{} = workspace) do
    workspace.file_tree.project_root || workspace.file_tree.original_root
  end

  @spec project_file_ref(String.t() | nil, String.t()) ::
          {:ok, FileRef.t()} | {:error, :outside_project}
  defp project_file_ref(nil, _path), do: {:error, :outside_project}
  defp project_file_ref(root, path), do: FileRef.from_path(root, path)

  @spec traditional_tab_bar(Runtime.t()) :: TabBar.t() | nil
  defp traditional_tab_bar(%Runtime{state: %TraditionalState{} = shell_state}) do
    TraditionalState.tab_bar(shell_state)
  end

  defp traditional_tab_bar(%Runtime{}), do: nil

  @spec install_tab_bar(EditorState.t(), TabBar.t()) :: EditorState.t()
  defp install_tab_bar(%EditorState{shell_runtime: runtime} = state, %TabBar{} = tab_bar) do
    shell = TraditionalState.install_tab_bar(runtime.state, tab_bar)
    %{state | shell_runtime: Runtime.install_traditional_state(runtime, shell)}
  end
end
