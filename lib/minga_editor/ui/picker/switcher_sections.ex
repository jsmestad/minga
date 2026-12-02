defmodule MingaEditor.UI.Picker.SwitcherSections do
  @moduledoc """
  Builds the rows of the `SPC ,` switcher from plain facts: the pinned files, the open buffers, Minga's unreviewed changes, the recent visits and the project's file rows.

  The sections come in this order, and a file appears in the first one that fits it:

  1. **Pinned**: the project's pins in slot order. Each row names its key (`SPC 1` to `SPC 4`).
  2. **Changed**: your open buffers with unsaved edits, then the files with Minga's unreviewed changes under one sub-header per task ("Minga · <task> · <state>", the item's `subgroup`), each row with how many changes it holds. A file with Minga's changes is listed under its task even when it also has unsaved edits, which its row says.
  3. **Recent**: files by last visit, with how long ago, then the open buffers that have no recorded visit.
  4. **Files**: the rest of the project. The header is only set when the list has a row in one of the sections above, so a list of plain project files has no header.

  The function is pure: the caller reads the buffers, the clock and the file system, and passes what it found.
  """

  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Item.Status
  alias MingaEditor.UI.Picker.ProjectFileCandidate

  @pinned "Pinned"
  @changed "Changed"
  @recent "Recent"
  @files "Files"

  # Recent rows for files that are not open. Open buffers are always listed, so every open file can be reached.
  @recent_closed_limit 8

  @typedoc "An open buffer: its process, its file (nil for a buffer without one), its display name and whether it has unsaved edits."
  @type buffer :: %{pid: pid(), path: String.t() | nil, name: String.t(), dirty?: boolean()}

  @typedoc "One task's unreviewed changes: the task (id, title and state word) and each file it changed with how many changes are left."
  @type minga_changes :: %{
          task: %{id: String.t(), title: String.t(), state: String.t()},
          files: [{String.t(), pos_integer()}]
        }

  @typedoc """
  What the switcher lists.

  `pins` and `recent` hold absolute paths; `recent` pairs each with the Unix time of its last visit (nil when unknown), most recent first. `missing` holds the pinned paths that no longer exist. `minga` holds Minga's unreviewed changes by task, in task order. `files` are the project's file rows (`MingaEditor.UI.Picker.FileSource` items). `now` is the Unix time ages are measured from.
  """
  @type input :: %{
          root: String.t() | nil,
          pins: [String.t()],
          buffers: [buffer()],
          minga: [minga_changes()],
          recent: [{String.t(), non_neg_integer() | nil}],
          missing: MapSet.t(String.t()),
          files: [Item.t()],
          now: non_neg_integer()
        }

  @doc "The section a pinned row belongs to."
  @spec pinned_group() :: String.t()
  def pinned_group, do: @pinned

  @doc "Builds the switcher's rows, sections first."
  @spec build(input()) :: [Item.t()]
  def build(%{pins: pins, buffers: buffers, files: files} = input) do
    by_path =
      for %{path: path} = buffer <- buffers, is_binary(path), into: %{}, do: {path, buffer}

    pinned = pinned_rows(input, by_path)
    minga = minga_rows(input, by_path, taken(pins, []))
    yours = changed_rows(input, taken(pins, minga))
    recent = recent_rows(input, by_path, taken(pins, yours ++ minga))
    sections = pinned ++ yours ++ minga ++ recent

    sections ++ file_rows(files, listed_paths(sections), sections != [])
  end

  @doc "The key that opens the file pinned at `slot`, as a pinned row shows it."
  @spec slot_key(pos_integer()) :: String.t()
  def slot_key(slot) when is_integer(slot) and slot >= 1, do: "SPC #{slot}"

  @doc """
  How long ago a visit was, in the largest whole unit: `now`, `5 min`, `3 h`, `2 d`.
  """
  @spec age(non_neg_integer(), non_neg_integer()) :: String.t()
  def age(visited, now) when is_integer(visited) and is_integer(now) do
    case max(now - visited, 0) do
      seconds when seconds < 60 -> "now"
      seconds when seconds < 3_600 -> "#{div(seconds, 60)} min"
      seconds when seconds < 86_400 -> "#{div(seconds, 3_600)} h"
      seconds -> "#{div(seconds, 86_400)} d"
    end
  end

  @doc "The sub-header of one task's changes inside Changed: `Minga · <title> · <state>`."
  @spec task_group(%{title: String.t(), state: String.t()}) :: String.t()
  def task_group(%{title: title, state: ""}), do: "Minga · #{title}"
  def task_group(%{title: title, state: state}), do: "Minga · #{title} · #{state}"

  @spec pinned_rows(input(), %{String.t() => buffer()}) :: [Item.t()]
  defp pinned_rows(%{pins: pins, missing: missing} = input, by_path) do
    for {path, slot} <- Enum.with_index(pins, 1) do
      dirty? = match?(%{dirty?: true}, Map.get(by_path, path))
      key = slot_key(slot)

      %{
        file_row(input, path, @pinned)
        | annotation: if(dirty?, do: "unsaved · #{key}", else: key),
          status: if(MapSet.member?(missing, path), do: Status.new(:warn, "gone"))
      }
    end
  end

  @spec changed_rows(input(), MapSet.t(term())) :: [Item.t()]
  defp changed_rows(%{buffers: buffers} = input, taken) do
    for %{dirty?: true} = buffer <- buffers, not MapSet.member?(taken, buffer_id(buffer)) do
      %{buffer_row(input, buffer, @changed) | annotation: "unsaved"}
    end
  end

  # One sub-header per task inside Changed. A file two tasks changed is listed once, under the first task.
  @spec minga_rows(input(), %{String.t() => buffer()}, MapSet.t(term())) :: [Item.t()]
  defp minga_rows(%{minga: minga} = input, by_path, taken) do
    {rows, _taken} =
      Enum.flat_map_reduce(minga, taken, fn %{task: task, files: files}, taken ->
        subgroup = task_group(task)

        rows =
          for {path, count} <- files, not MapSet.member?(taken, {:file, path}) do
            %{
              file_row(input, path, @changed)
              | annotation: changes(count, Map.get(by_path, path)),
                subgroup: subgroup
            }
          end

        {rows, MapSet.union(taken, listed_ids(rows))}
      end)

    rows
  end

  @spec changes(pos_integer(), buffer() | nil) :: String.t()
  defp changes(count, %{dirty?: true}), do: changes(count, nil) <> " · unsaved"
  defp changes(1, _buffer), do: "1 change"
  defp changes(count, _buffer), do: "#{count} changes"

  @spec recent_rows(input(), %{String.t() => buffer()}, MapSet.t(term())) :: [Item.t()]
  defp recent_rows(%{recent: recent, buffers: buffers, now: now} = input, by_path, taken) do
    {visited, _closed} =
      recent
      |> Enum.reject(fn {path, _at} -> MapSet.member?(taken, {:file, path}) end)
      |> Enum.flat_map_reduce(0, fn {path, at}, closed ->
        row = %{file_row(input, path, @recent) | annotation: if(at, do: age(at, now))}

        cond do
          Map.has_key?(by_path, path) -> {[row], closed}
          closed < @recent_closed_limit -> {[row], closed + 1}
          true -> {[], closed}
        end
      end)

    listed = MapSet.union(taken, listed_ids(visited))

    unvisited =
      for buffer <- buffers, not MapSet.member?(listed, buffer_id(buffer)) do
        buffer_row(input, buffer, @recent)
      end

    visited ++ unvisited
  end

  # The project's file rows that no section lists already.
  @spec file_rows([Item.t()], MapSet.t(String.t()), boolean()) :: [Item.t()]
  defp file_rows(files, listed, sections?) do
    group = if sections?, do: @files

    for %Item{id: %ProjectFileCandidate{} = candidate} = item <- files,
        not MapSet.member?(listed, candidate_path(candidate)) do
      %{item | group: group}
    end
  end

  @doc "The absolute path a project file candidate names."
  @spec candidate_path(ProjectFileCandidate.t()) :: String.t()
  def candidate_path(%ProjectFileCandidate{root: root, path: path}),
    do: Path.join(root.path, path)

  @spec taken([String.t()], [Item.t()]) :: MapSet.t(term())
  defp taken(pins, rows),
    do: pins |> MapSet.new(&{:file, &1}) |> MapSet.union(listed_ids(rows))

  @spec listed_ids([Item.t()]) :: MapSet.t(term())
  defp listed_ids(items), do: MapSet.new(items, & &1.id)

  @spec listed_paths([Item.t()]) :: MapSet.t(String.t())
  defp listed_paths(items) do
    for %Item{id: {:file, path}} <- items, into: MapSet.new(), do: path
  end

  @spec buffer_id(buffer()) :: {:file, String.t()} | {:buffer, pid()}
  defp buffer_id(%{path: path}) when is_binary(path), do: {:file, path}
  defp buffer_id(%{pid: pid}), do: {:buffer, pid}

  @spec buffer_row(input(), buffer(), String.t()) :: Item.t()
  defp buffer_row(input, %{path: path}, group) when is_binary(path),
    do: file_row(input, path, group)

  defp buffer_row(_input, %{pid: pid, name: name}, group),
    do: %Item{id: {:buffer, pid}, label: name, search_text: name, group: group}

  @spec file_row(input(), String.t(), String.t()) :: Item.t()
  defp file_row(%{root: root}, path, group) do
    relative = relative(path, root)

    %Item{
      id: {:file, path},
      label: Path.basename(path),
      description: directory(relative),
      search_text: relative,
      group: group
    }
  end

  @spec relative(String.t(), String.t() | nil) :: String.t()
  defp relative(path, nil), do: path
  defp relative(path, root), do: Path.relative_to(path, root)

  @spec directory(String.t()) :: String.t()
  defp directory(relative) do
    case Path.dirname(relative) do
      "." -> ""
      dir -> dir
    end
  end
end
