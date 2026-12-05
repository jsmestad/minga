defmodule MingaAgent.ProjectView do
  @moduledoc """
  Facade for workspace-local project file access.

  Agent sessions use the direct backend. Paths are logical paths relative to `project_root`; callers never use frontend or tab labels to address files.

  A tool call attributes its copy of the view with `attribute/2`. The backend passes that source to the buffer that owns the write. An unattributed handle carries the legacy `:agent` source.
  """

  alias Minga.Buffer.EditSource

  alias MingaAgent.ProjectView
  alias MingaAgent.ProjectView.Direct
  alias MingaAgent.ProjectView.Overlay
  alias MingaAgent.ProjectView.PathResolver
  alias MingaAgent.ProjectView.Source
  alias MingaAgent.WorkingFolder

  @typedoc "Project view handle."
  @type t :: %__MODULE__{
          id: String.t(),
          project_root: String.t(),
          backend: module(),
          ref: ProjectView.Backend.ref(),
          workspace_id: non_neg_integer() | nil,
          launch_folder: WorkingFolder.launch_selection() | nil,
          edit_source: EditSource.undo_source()
        }

  @enforce_keys [:id, :project_root, :backend, :ref]
  defstruct [
    :id,
    :project_root,
    :backend,
    :ref,
    :launch_folder,
    workspace_id: nil,
    edit_source: :agent
  ]

  @doc "Returns this handle with its conditional mutations attributed to `source`."
  @spec attribute(t(), EditSource.undo_source()) :: t()
  def attribute(%__MODULE__{} = view, source), do: %{view | edit_source: source}

  @doc "Creates a direct project view rooted at `project_root`."
  @spec direct(String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def direct(project_root, opts \\ []) when is_binary(project_root) do
    Direct.create(project_root, opts)
  end

  @doc "Creates an overlay-backed project view rooted at `project_root`."
  @spec overlay(String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def overlay(project_root, opts \\ []) when is_binary(project_root) do
    Overlay.create(project_root, opts)
  end

  @doc """
  Maps a tool path to this view's logical path.

  Relative paths are already logical. An absolute path is accepted only when it is `project_root` or inside it; any other absolute path returns `{:error, :path_traversal}`.
  """
  @spec logical_path(t(), String.t()) :: {:ok, String.t()} | {:error, :path_traversal}
  def logical_path(%__MODULE__{project_root: root}, path) when is_binary(path) do
    PathResolver.logical_path(root, path)
  end

  @doc "Reads a file from the view."
  @spec read_file(t(), String.t()) :: {:ok, binary()} | {:error, term()}
  def read_file(%__MODULE__{} = view, relative_path) when is_binary(relative_path) do
    with {:ok, path} <- normalize_relative_path(relative_path) do
      view.backend.read_file(view, path)
    end
  end

  @doc "Resolves one source owner without reading bytes or changing routing during capture."
  @spec resolve_source(t(), String.t()) :: {:ok, Source.t()} | {:error, term()}
  def resolve_source(%__MODULE__{} = view, relative_path) when is_binary(relative_path) do
    with {:ok, path} <- normalize_relative_path(relative_path) do
      view.backend.resolve_source(view, path)
    end
  end

  @doc """
  Commits one complete mutation only when the owning source still matches the revision.

  Options are `MingaAgent.ProjectView.Backend.mutate_opt/0`: `on_wait` and `lease_holder`, used by the direct view, which edits the project through buffers.
  """
  @spec conditional_mutate(
          t(),
          String.t(),
          Minga.Buffer.FileMutation.expectation(),
          Minga.Buffer.FileMutation.operation(),
          [ProjectView.Backend.mutate_opt()]
        ) :: {:ok, Minga.Buffer.FileMutation.Receipt.t()} | {:error, term()}
  def conditional_mutate(%__MODULE__{} = view, relative_path, expected, operation, opts \\ [])
      when is_binary(relative_path) and is_list(opts) do
    with {:ok, path} <- normalize_relative_path(relative_path),
         :ok <- reject_tombstone_suffix(path) do
      call_backend(fn ->
        view.backend.conditional_mutate(view, path, expected, operation, opts)
      end)
    end
  end

  @doc "Writes a file in the view."
  @spec write_file(t(), String.t(), binary()) :: :ok | {:error, term()}
  def write_file(%__MODULE__{} = view, relative_path, content)
      when is_binary(relative_path) and is_binary(content) do
    with {:ok, path} <- normalize_relative_path(relative_path),
         :ok <- reject_tombstone_suffix(path) do
      view.backend.write_file(view, path, content)
    end
  end

  @doc "Replaces exact text in a file in the view."
  @spec edit_file(t(), String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def edit_file(%__MODULE__{} = view, relative_path, old_text, new_text)
      when is_binary(relative_path) and is_binary(old_text) and is_binary(new_text) do
    with {:ok, path} <- normalize_relative_path(relative_path),
         :ok <- reject_tombstone_suffix(path) do
      view.backend.edit_file(view, path, old_text, new_text)
    end
  end

  @doc "Deletes a file from the view."
  @spec delete_file(t(), String.t()) :: :ok | {:error, term()}
  def delete_file(%__MODULE__{} = view, relative_path) when is_binary(relative_path) do
    with {:ok, path} <- normalize_relative_path(relative_path),
         :ok <- reject_tombstone_suffix(path) do
      view.backend.delete_file(view, path)
    end
  end

  @doc "Lists a directory in the view."
  @spec list_directory(t(), String.t()) ::
          {:ok, [ProjectView.Backend.directory_entry()]} | {:error, term()}
  def list_directory(%__MODULE__{} = view, relative_path) when is_binary(relative_path) do
    with {:ok, path} <- normalize_relative_path(relative_path, allow_root: true) do
      view.backend.list_directory(view, path)
    end
  end

  @doc "Returns the directory shell commands should run in for this view."
  @spec working_dir(t()) :: String.t() | {:error, term()}
  def working_dir(%__MODULE__{} = view), do: view.backend.working_dir(view)

  @doc "Prepares and returns a working directory suitable for shell/search tools."
  @spec prepare_working_dir(t()) :: {:ok, String.t()} | {:error, term()}
  def prepare_working_dir(%__MODULE__{} = view), do: view.backend.prepare_working_dir(view)

  @doc "Returns environment variables shell commands should use for this view."
  @spec command_env(t()) :: [{String.t(), String.t()}] | {:error, term()}
  def command_env(%__MODULE__{} = view), do: view.backend.command_env(view)

  @doc "Returns backend-specific diff data for the view."
  @spec diff(t()) :: {:ok, [map()]} | {:error, term()}
  def diff(%__MODULE__{} = view), do: call_backend(fn -> view.backend.diff(view) end)

  @doc "Promotes view-local changes to `target`."
  @spec promote(t(), term()) :: :ok | {:conflict, map()} | {:error, term()}
  def promote(%__MODULE__{} = view, target),
    do: call_backend(fn -> view.backend.promote(view, target) end)

  @doc "Discards one file from view-local state."
  @spec discard_file(t(), String.t()) :: :ok | {:error, term()}
  def discard_file(%__MODULE__{} = view, relative_path) when is_binary(relative_path) do
    with {:ok, path} <- normalize_relative_path(relative_path),
         :ok <- reject_tombstone_suffix(path) do
      call_backend(fn -> view.backend.discard_file(view, path) end)
    end
  end

  @doc "Discards view-local state."
  @spec discard(t()) :: :ok | {:error, term()}
  def discard(%__MODULE__{} = view), do: call_backend(fn -> view.backend.discard(view) end)

  @doc "Releases backend-owned resources for the view."
  @spec close(t()) :: :ok | {:error, term()}
  def close(%__MODULE__{} = view), do: view.backend.close(view)

  @doc "Returns capability flags for this view."
  @spec capabilities(t()) :: ProjectView.Backend.capabilities()
  def capabilities(%__MODULE__{} = view), do: view.backend.capabilities(view)

  @doc """
  Returns true when the underlying backend is still available.

  Backends may report an unavailable owner either by exiting or by returning `{:error, reason}` from `working_dir/1` (the overlay backend does the latter after a successful promote stops its changeset). Both mean the view can no longer be handed to a session.
  """
  @spec active?(t()) :: boolean()
  def active?(%__MODULE__{} = view) do
    case working_dir(view) do
      {:error, _reason} -> false
      _dir -> true
    end
  catch
    :exit, _ -> false
  end

  @spec new(module(), String.t(), ProjectView.Backend.ref(), keyword()) :: t()
  def new(backend, project_root, ref, opts) when is_atom(backend) and is_binary(project_root) do
    %__MODULE__{
      id: Keyword.get_lazy(opts, :id, fn -> unique_id() end),
      project_root: Path.expand(project_root),
      backend: backend,
      ref: ref,
      launch_folder: Keyword.get(opts, :launch_folder),
      workspace_id: Keyword.get(opts, :workspace_id)
    }
  end

  @spec normalize_relative_path(String.t(), keyword()) ::
          {:ok, String.t()} | {:error, :invalid_path | :path_traversal}
  def normalize_relative_path(path, opts \\ []) when is_binary(path) do
    allow_root? = Keyword.get(opts, :allow_root, false)
    reject_invalid_relative_path(path, normalized_components(path), allow_root?)
  end

  @spec normalized_components(String.t()) :: [String.t()]
  defp normalized_components(path) do
    path
    |> String.trim_leading("./")
    |> Path.split()
    |> Enum.reject(&(&1 in [".", ""]))
  end

  @spec reject_invalid_relative_path(String.t(), [String.t()], boolean()) ::
          {:ok, String.t()} | {:error, :invalid_path | :path_traversal}
  defp reject_invalid_relative_path(path, components, allow_root?) do
    if String.starts_with?(path, "/") or Enum.member?(components, "..") do
      {:error, :path_traversal}
    else
      reject_tombstone_components(components, allow_root?)
    end
  end

  @spec reject_tombstone_suffix(String.t()) :: :ok | {:error, :invalid_path}
  defp reject_tombstone_suffix(path) do
    if tombstone_component?(Path.split(path)), do: {:error, :invalid_path}, else: :ok
  end

  @spec reject_tombstone_components([String.t()], boolean()) ::
          {:ok, String.t()} | {:error, :invalid_path}
  defp reject_tombstone_components(components, allow_root?) do
    if tombstone_component?(components),
      do: {:error, :invalid_path},
      else: relative_path_from_components(components, allow_root?)
  end

  @spec relative_path_from_components([String.t()], boolean()) ::
          {:ok, String.t()} | {:error, :invalid_path}
  defp relative_path_from_components([], true), do: {:ok, ""}
  defp relative_path_from_components([], false), do: {:error, :invalid_path}
  defp relative_path_from_components(components, _allow_root?), do: {:ok, Path.join(components)}

  @spec tombstone_component?([String.t()]) :: boolean()
  defp tombstone_component?(components) do
    Enum.any?(components, &String.ends_with?(&1, ".__changeset_deleted__"))
  end

  @spec call_backend((-> term())) :: term()
  defp call_backend(operation) do
    operation.()
  catch
    :exit, reason -> {:error, {:project_view_unavailable, reason}}
  end

  @spec unique_id() :: String.t()
  defp unique_id do
    :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
  end
end
