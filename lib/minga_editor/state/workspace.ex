defmodule MingaEditor.State.Workspace do
  @moduledoc """
  Domain model for an editor workspace.

  Workspaces retain file membership and presentation metadata. Live conversations are owned separately.
  """

  alias Minga.Project.FileRef
  alias MingaEditor.State.Conversation.RemoteSession

  @typedoc "Workspace kind."
  @type kind :: :manual | :agent

  @typedoc "Workspace icon identifier."
  @type icon :: String.t()

  @typedoc "Manual workspace domain object."
  @type manual :: %__MODULE__{kind: :manual}

  @typedoc "Agent workspace domain object."
  @type agent :: %__MODULE__{kind: :agent}

  @typedoc "A workspace domain object."
  @type t :: manual() | agent()

  @enforce_keys [:id, :kind]
  defstruct id: nil,
            kind: nil,
            label: "Workspace",
            icon: "folder",
            color: 0x51AFEF,
            custom_name: nil,
            files: [],
            project_root: nil,
            legacy_remote: nil

  @doc "Creates the manual project workspace."
  @spec new_manual(String.t() | nil) :: manual()
  def new_manual(project_root) do
    %__MODULE__{
      id: 0,
      kind: :manual,
      label: manual_label(project_root),
      icon: "folder",
      color: 0x51AFEF,
      project_root: normalize_project_root(project_root)
    }
  end

  @doc "Creates a new agent workspace with a unique id."
  @spec new_agent(pos_integer(), String.t(), String.t() | nil) :: agent()
  def new_agent(id, label, project_root \\ nil) when is_integer(id) and id > 0 do
    %__MODULE__{
      id: id,
      kind: :agent,
      label: label,
      icon: "cpu",
      color: agent_color(id),
      project_root: normalize_project_root(project_root)
    }
  end

  @doc "Returns a copy scoped to a project root for persistence."
  @spec with_project_root(t(), String.t() | nil) :: t()
  def with_project_root(%__MODULE__{} = workspace, project_root) do
    %{workspace | project_root: normalize_project_root(project_root)}
  end

  @doc "Renames the workspace and protects it from future auto-naming."
  @spec rename(t(), String.t()) :: t()
  def rename(%__MODULE__{} = workspace, name) when is_binary(name) do
    %{workspace | label: name, custom_name: name}
  end

  @doc "Sets the workspace icon."
  @spec set_icon(t(), String.t()) :: t()
  def set_icon(%__MODULE__{} = workspace, icon) when is_binary(icon) do
    %{workspace | icon: icon}
  end

  @doc "Auto-names an agent workspace from an agent prompt unless the user renamed it."
  @spec auto_name(t(), String.t()) :: t()
  def auto_name(%__MODULE__{custom_name: name} = workspace, _prompt) when is_binary(name),
    do: workspace

  def auto_name(%__MODULE__{} = workspace, prompt) when is_binary(prompt) do
    prompt
    |> prompt_name()
    |> apply_auto_name(workspace)
  end

  @doc "Adds a file membership to the workspace, preserving existing membership order."
  @spec add_file(t(), FileRef.t()) :: t()
  def add_file(%__MODULE__{} = workspace, %FileRef{} = file_ref) do
    if has_file?(workspace, file_ref) do
      workspace
    else
      %{workspace | files: Enum.concat(workspace.files, [file_ref])}
    end
  end

  @doc "Removes a file membership from the workspace."
  @spec remove_file(t(), FileRef.t()) :: t()
  def remove_file(%__MODULE__{} = workspace, %FileRef{} = file_ref) do
    files = Enum.reject(workspace.files, &FileRef.equal?(&1, file_ref))
    %{workspace | files: files}
  end

  @doc "Retargets a file membership for a tab."
  @spec retarget_file(t(), FileRef.t() | nil, FileRef.t()) :: t()
  def retarget_file(%__MODULE__{} = workspace, old_file_ref, %FileRef{} = new_file_ref) do
    case old_file_ref do
      %FileRef{} = old ->
        if FileRef.equal?(old, new_file_ref) do
          add_file(workspace, new_file_ref)
        else
          workspace
          |> remove_file(old)
          |> add_file(new_file_ref)
        end

      nil ->
        add_file(workspace, new_file_ref)
    end
  end

  @doc "Retires every workspace-owned reference to a dead buffer process."
  @spec retire_buffer(t(), pid()) :: t()
  def retire_buffer(%__MODULE__{} = workspace, buffer_pid) when is_pid(buffer_pid) do
    %{workspace | files: Enum.reject(workspace.files, &buffer_ref?(&1, buffer_pid))}
  end

  @doc "Returns true when the workspace already contains the file membership."
  @spec has_file?(t(), FileRef.t()) :: boolean()
  def has_file?(%__MODULE__{files: files}, %FileRef{} = file_ref) do
    Enum.any?(files, &FileRef.equal?(&1, file_ref))
  end

  @doc "Serializes the persisted workspace fields to a JSON-ready map."
  @spec to_persisted_map(t()) :: map()
  def to_persisted_map(%__MODULE__{} = workspace) do
    %{
      "schema_version" => 2,
      "id" => workspace.id,
      "kind" => Atom.to_string(workspace.kind),
      "label" => workspace.label,
      "custom_name" => workspace.custom_name,
      "icon" => workspace.icon,
      "color" => workspace.color,
      "files" => Enum.map(workspace.files, &file_ref_to_map/1)
    }
    |> maybe_put_remote_session(workspace)
  end

  defp maybe_put_remote_session(
         map,
         %__MODULE__{legacy_remote: %RemoteSession{} = remote_session}
       ) do
    Map.put(
      map,
      "remote_session",
      Map.take(remote_session, [:server_name, :session_id, :last_seen_event_id])
    )
  end

  defp maybe_put_remote_session(map, %__MODULE__{}), do: map

  @doc "Restores a workspace from persisted JSON data, ignoring unknown fields and using defaults for missing fields."
  @spec from_persisted_map(map(), String.t()) :: {:ok, t()} | {:error, term()}
  def from_persisted_map(data, project_root) when is_map(data) and is_binary(project_root) do
    root = normalize_project_root(project_root)
    kind = persisted_kind(Map.get(data, "kind"), Map.get(data, "id", 0))
    workspace = default_persisted_workspace(kind, persisted_id(Map.get(data, "id")), root)

    workspace = %{
      workspace
      | label: persisted_string(Map.get(data, "label"), workspace.label),
        custom_name: persisted_nullable_string(Map.get(data, "custom_name")),
        icon: persisted_string(Map.get(data, "icon"), workspace.icon),
        color: persisted_color(Map.get(data, "color"), workspace.color),
        files: persisted_file_refs(Map.get(data, "files"), root),
        project_root: root
    }

    {:ok, restore_remote_metadata(workspace, Map.get(data, "remote_session"))}
  end

  def from_persisted_map(_data, _project_root), do: {:error, :invalid_workspace_json}

  defp restore_remote_metadata(%__MODULE__{kind: :agent} = workspace, remote_session),
    do: %{workspace | legacy_remote: persisted_remote_session(remote_session)}

  defp restore_remote_metadata(%__MODULE__{} = workspace, _remote_session), do: workspace

  defp persisted_remote_session(
         %{"server_name" => server_name, "session_id" => session_id} = data
       )
       when is_binary(server_name) and is_binary(session_id) do
    event_id = Map.get(data, "last_seen_event_id")
    event_id = if is_integer(event_id) and event_id >= 0, do: event_id, else: 0
    RemoteSession.new(server_name, session_id, :disconnected, event_id)
  end

  defp persisted_remote_session(_remote_session), do: nil

  @spec default_persisted_workspace(kind(), non_neg_integer(), String.t() | nil) :: t()
  defp default_persisted_workspace(:manual, _id, project_root), do: new_manual(project_root)

  defp default_persisted_workspace(:agent, id, project_root),
    do: new_agent(max(id, 1), "Agent #{id}", project_root)

  @spec file_ref_to_map(FileRef.t()) :: map()

  defp file_ref_to_map(%FileRef{kind: :path} = file_ref) do
    %{
      "kind" => "path",
      "project_root" => file_ref.project_root,
      "relative_path" => file_ref.relative_path,
      "display_name" => file_ref.display_name
    }
  end

  defp file_ref_to_map(%FileRef{kind: :buffer} = file_ref) do
    %{"kind" => "buffer", "display_name" => file_ref.display_name}
  end

  @spec persisted_id(term()) :: non_neg_integer()
  defp persisted_id(id) when is_integer(id) and id >= 0, do: id
  defp persisted_id(_id), do: 0

  @spec persisted_kind(term(), term()) :: kind()
  defp persisted_kind("manual", _id), do: :manual
  defp persisted_kind("agent", _id), do: :agent
  defp persisted_kind(_kind, 0), do: :manual
  defp persisted_kind(_kind, _id), do: :agent

  @spec persisted_string(term(), String.t()) :: String.t()
  defp persisted_string(value, _default) when is_binary(value), do: value
  defp persisted_string(_value, default), do: default

  @spec persisted_nullable_string(term()) :: String.t() | nil
  defp persisted_nullable_string(value) when is_binary(value), do: value
  defp persisted_nullable_string(_value), do: nil

  @spec persisted_color(term(), non_neg_integer() | nil) :: non_neg_integer() | nil
  defp persisted_color(value, _default) when is_integer(value) and value >= 0, do: value
  defp persisted_color(_value, default), do: default

  @spec persisted_file_refs(term(), String.t() | nil) :: [FileRef.t()]
  defp persisted_file_refs(files, project_root) when is_list(files) do
    Enum.flat_map(files, fn file -> persisted_file_ref_list(file, project_root) end)
  end

  defp persisted_file_refs(_files, _project_root), do: []

  @spec persisted_file_ref_list(term(), String.t() | nil) :: [FileRef.t()]
  defp persisted_file_ref_list(file, project_root) do
    case persisted_file_ref(file, project_root) do
      %FileRef{} = file_ref -> [file_ref]
      nil -> []
    end
  end

  @spec persisted_file_ref(term(), String.t() | nil) :: FileRef.t() | nil
  defp persisted_file_ref(%{"kind" => "path", "relative_path" => path}, project_root)
       when is_binary(path) and is_binary(project_root) do
    case FileRef.from_path(project_root, path) do
      {:ok, file_ref} -> file_ref
      {:error, _reason} -> nil
    end
  end

  defp persisted_file_ref(_file, _project_root), do: nil

  @spec normalize_project_root(String.t() | nil) :: String.t() | nil
  defp normalize_project_root(project_root) when is_binary(project_root),
    do: Path.expand(project_root)

  defp normalize_project_root(_project_root), do: nil

  @spec buffer_ref?(FileRef.t(), pid()) :: boolean()
  defp buffer_ref?(%FileRef{kind: :buffer, buffer_pid: buffer_pid}, buffer_pid), do: true
  defp buffer_ref?(_file_ref, _buffer_pid), do: false

  @spec manual_label(String.t() | nil) :: String.t()
  defp manual_label(nil), do: "Files"

  defp manual_label(project_root) when is_binary(project_root) do
    project_root
    |> Path.basename()
    |> fallback_manual_label()
  end

  @spec fallback_manual_label(String.t()) :: String.t()
  defp fallback_manual_label(""), do: "Files"
  defp fallback_manual_label("."), do: "Files"
  defp fallback_manual_label(label), do: label

  @spec prompt_name(String.t()) :: String.t()
  defp prompt_name(prompt) do
    prompt
    |> String.split("\n")
    |> hd()
    |> String.slice(0, 30)
    |> String.trim()
  end

  @spec apply_auto_name(String.t(), t()) :: t()
  defp apply_auto_name("", workspace), do: workspace

  defp apply_auto_name(name, workspace), do: %{workspace | label: name}

  @workspace_colors [
    0xC678DD,
    0x98BE65,
    0xDA8548,
    0xFF6C6B,
    0x46D9FF,
    0xECBE7B
  ]

  @spec agent_color(pos_integer()) :: non_neg_integer()
  defp agent_color(id) do
    Enum.at(@workspace_colors, rem(id - 1, Enum.count(@workspace_colors)))
  end
end
