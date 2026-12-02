defmodule MingaEditor.State.BufferLifecycle.FileIdentities do
  @moduledoc """
  Open-buffer name index owned by the Editor's buffer lifecycle.

  Local files share a basename group by canonical path, with one reference per
  registered buffer, not per pane. When canonical parents tie, the group labels
  the visited directories instead. Named and remote buffers do not join groups.
  """

  @type identity :: %{basename: String.t(), directory: String.t(), qualifier: String.t()}
  @type local_file :: %{
          key: String.t(),
          path: String.t(),
          visit: String.t(),
          basename: String.t(),
          root_paths: {String.t(), String.t()} | nil
        }
  @type source :: {:local, local_file()} | {:named, label :: String.t(), path :: String.t() | nil}
  @typep members :: %{optional(String.t()) => %{optional(String.t()) => pos_integer()}}
  @typep suffixes :: %{optional(String.t()) => String.t()}
  @typep group :: {members(), :canonical | :visited, suffixes()}
  @typep label_path :: {key :: String.t(), path :: String.t(), parent :: String.t()}
  @typep candidate :: {reversed_parent :: [String.t()], key :: String.t(), path :: String.t()}
  @type t :: %__MODULE__{
          by_pid: %{optional(pid()) => source()},
          groups: %{optional(String.t()) => group()}
        }

  defstruct by_pid: %{}, groups: %{}

  @doc "Records one process's prepared identity, moving its membership if its path changed."
  @spec put(t(), pid(), source() | nil) :: t()
  def put(%__MODULE__{} = index, pid, nil), do: remove(index, pid)

  def put(%__MODULE__{} = index, pid, source) when is_pid(pid) do
    case Map.get(index.by_pid, pid) do
      ^source ->
        index

      previous ->
        groups = index.groups |> forget(previous) |> remember(source)
        %{index | by_pid: Map.put(index.by_pid, pid, source), groups: groups}
    end
  end

  @doc "Drops a closed or dead buffer and resolves any remaining collision in its group."
  @spec remove(t(), pid()) :: t()
  def remove(%__MODULE__{} = index, pid) when is_pid(pid) do
    case Map.pop(index.by_pid, pid) do
      {nil, _by_pid} -> index
      {source, by_pid} -> %{index | by_pid: by_pid, groups: forget(index.groups, source)}
    end
  end

  @doc "Forgets display identities for buffers no longer in the Editor's open inventory."
  @spec retain(t(), MapSet.t(pid())) :: t()
  def retain(%__MODULE__{} = index, open_pids) do
    Enum.reduce(index.by_pid, index, fn {pid, _source}, acc ->
      if MapSet.member?(open_pids, pid), do: acc, else: remove(acc, pid)
    end)
  end

  @doc "Returns whether a buffer has a prepared identity."
  @spec recorded?(t(), pid()) :: boolean()
  def recorded?(%__MODULE__{by_pid: by_pid}, pid), do: Map.has_key?(by_pid, pid)

  @doc "Returns the source path, or nil for an unknown or pathless buffer."
  @spec path(t(), pid()) :: String.t() | nil
  def path(%__MODULE__{by_pid: by_pid}, pid) do
    case Map.get(by_pid, pid) do
      {:local, %{path: path}} -> path
      {:named, _label, path} -> path
      nil -> nil
    end
  end

  @doc "Returns whether a tracked path belongs to a named remote buffer, not a local file."
  @spec remote_path?(t(), pid()) :: boolean()
  def remote_path?(%__MODULE__{by_pid: by_pid}, pid),
    do: match?({:named, _label, path} when is_binary(path), Map.get(by_pid, pid))

  @doc "Projects one safe name and, inside the active project, its project-relative parent."
  @spec resolve(t(), pid(), String.t() | nil) :: identity() | nil
  def resolve(%__MODULE__{} = index, pid, root) do
    case Map.get(index.by_pid, pid) do
      nil ->
        nil

      {:named, label, _path} ->
        %{basename: label, directory: "", qualifier: ""}

      {:local, %{key: key, visit: visit, basename: basename, root_paths: root_paths}} ->
        {_members, mode, suffixes} = Map.fetch!(index.groups, basename)
        path = if mode == :canonical, do: key, else: visit
        suffix = Map.fetch!(suffixes, path)
        {directory, qualifier} = project_directory(path, physical_root(root_paths, root), suffix)
        %{basename: basename, directory: directory, qualifier: qualifier}
    end
  end

  @spec remember(map(), source()) :: map()
  defp remember(groups, {:local, %{key: key, visit: visit, basename: basename}}) do
    {members, _, _} = group = Map.get(groups, basename, {%{}, :canonical, %{}})
    visits = Map.get(members, key, %{})
    count = Map.get(visits, visit, 0)
    members = Map.put(members, key, Map.put(visits, visit, count + 1))
    install_group(groups, basename, group, members, count == 0)
  end

  defp remember(groups, {:named, _label, _path}), do: groups

  @spec forget(map(), source() | nil) :: map()
  defp forget(groups, {:local, %{key: key, visit: visit, basename: basename}}) do
    {members, _, _} = group = Map.fetch!(groups, basename)
    visits = Map.fetch!(members, key)

    case Map.fetch!(visits, visit) do
      1 ->
        members =
          if map_size(visits) == 1 do
            Map.delete(members, key)
          else
            Map.put(members, key, Map.delete(visits, visit))
          end

        install_group(groups, basename, group, members, true)

      count ->
        members = Map.put(members, key, Map.put(visits, visit, count - 1))
        install_group(groups, basename, group, members, false)
    end
  end

  defp forget(groups, _named_or_missing), do: groups

  @spec install_group(map(), String.t(), group(), members(), boolean()) :: map()
  defp install_group(groups, basename, _previous, members, _visit_changed?)
       when map_size(members) == 0,
       do: Map.delete(groups, basename)

  defp install_group(groups, basename, {previous, mode, suffixes}, members, visit_changed?) do
    next =
      if map_size(previous) != map_size(members) or (mode == :visited and visit_changed?) do
        resolve_group(members)
      else
        {members, mode, suffixes}
      end

    Map.put(groups, basename, next)
  end

  @spec resolve_group(members()) :: group()
  defp resolve_group(members) when map_size(members) == 1 do
    [{key, _visits}] = Map.to_list(members)
    {members, :canonical, %{key => ""}}
  end

  defp resolve_group(members) do
    {mode, paths} = label_paths(members)

    suffixes =
      paths
      |> Enum.map(fn {key, path, parent} ->
        ["/" | parts] = Path.split(parent)
        {Enum.reverse(parts), key, path}
      end)
      |> Enum.sort()
      |> Enum.chunk_by(&elem(&1, 1))
      |> resolve_neighbors([], %{})

    {members, mode, suffixes}
  end

  @spec label_paths(members()) :: {:canonical | :visited, [label_path()]}
  defp label_paths(members) do
    canonical = Enum.map(members, fn {key, _visits} -> {key, key, Path.dirname(key)} end)

    if MapSet.size(MapSet.new(canonical, &elem(&1, 2))) == map_size(members) do
      {:canonical, canonical}
    else
      visited =
        for {key, visits} <- members,
            {path, _count} <- visits,
            do: {key, path, Path.dirname(path)}

      {:visited, visited}
    end
  end

  # In reversed-component order the longest shared trailing directories are
  # with the nearest paths on either side. Skip contiguous visits of the same
  # canonical file: aliases of one file don't disambiguate each other.
  @spec resolve_neighbors([[candidate()]], [String.t()], suffixes()) :: suffixes()
  defp resolve_neighbors([], _previous, suffixes), do: suffixes

  defp resolve_neighbors([visits | rest], previous, suffixes) do
    following =
      case rest do
        [[{next, _, _} | _] | _] -> next
        [] -> []
      end

    {last, suffixes} =
      Enum.reduce(visits, {previous, suffixes}, fn {parent, _key, path}, {_last, acc} ->
        shared = max(shared_depth(parent, previous, 0), shared_depth(parent, following, 0))

        suffix =
          case parent do
            [] -> "/"
            _ -> parent |> Enum.take(shared + 1) |> Enum.reverse() |> Path.join()
          end

        {parent, Map.put(acc, path, suffix)}
      end)

    resolve_neighbors(rest, last, suffixes)
  end

  @spec shared_depth([String.t()], [String.t()], non_neg_integer()) :: non_neg_integer()
  defp shared_depth([component | left], [component | right], depth),
    do: shared_depth(left, right, depth + 1)

  defp shared_depth(_left, _right, depth), do: depth

  @spec physical_root({String.t(), String.t()} | nil, String.t() | nil) :: String.t() | nil
  defp physical_root({root, canonical}, root), do: canonical
  defp physical_root(_registered_root, root), do: root

  @spec project_directory(String.t(), String.t() | nil, String.t()) :: {String.t(), String.t()}
  defp project_directory(_path, nil, suffix), do: {"", suffix}

  defp project_directory(path, root, suffix) do
    case Path.relative_to(path, root) do
      ^path ->
        {"", suffix}

      relative ->
        case Path.dirname(relative) do
          "." -> {"", if(suffix == "", do: "", else: ".")}
          directory -> project_label(directory, suffix)
        end
    end
  end

  @spec project_label(String.t(), String.t()) :: {String.t(), String.t()}
  defp project_label(directory, ""), do: {directory, ""}
  defp project_label(directory, directory), do: {directory, directory}

  defp project_label(directory, suffix) do
    if String.ends_with?(directory, "/" <> suffix) do
      {directory, suffix}
    else
      # The distinction is the project boundary, not a component we can display.
      # Anchor the relative name in both the preferred and compact forms.
      anchored = "./" <> directory
      {anchored, anchored}
    end
  end
end
