defmodule MingaEditor.State.Launchpad do
  @moduledoc """
  State for the project home, `*home*` (#4056): the resting view Minga opens on when there is nothing to restore.

  The home describes where you are. In a project it shows the project's name, path and git state, the files you opened recently in it, Minga's tasks and the next actions. In a folder without project markers it says so in one line and offers the file tree first. Outside any project it lists recent projects.

  Filesystem, git and project data are snapshotted once when the home is entered, so the render builder stays pure and frame builds never touch the filesystem. Minga's tasks are live: callers pass the current task ids to the focus functions, and the builder reads them from the frame.

  This module owns focus movement; activation semantics live in `MingaEditor.Commands.Launchpad` so both frontends behave identically.
  """

  alias Minga.Project.Detector
  alias MingaEditor.State.Conversation

  @max_rows 9

  @typedoc "Where the home was opened: a marked project, a plain folder used as the root, or no root at all."
  @type place :: :project | :folder | :outside

  @typedoc "Git state for the project header, from the cached repository status."
  @type git :: %{branch: String.t(), changed: non_neg_integer()}

  @type t :: %__MODULE__{
          place: place(),
          root: String.t() | nil,
          canonical_root: String.t() | nil,
          git: git() | nil,
          recents: [String.t()],
          projects: [String.t()],
          focused_id: String.t() | nil,
          pending_g?: boolean(),
          waiting: MapSet.t(String.t())
        }

  defstruct place: :outside,
            root: nil,
            canonical_root: nil,
            git: nil,
            recents: [],
            projects: [],
            focused_id: nil,
            pending_g?: false,
            waiting: MapSet.new()

  @doc """
  Builds the home by snapshotting project, git and recent data.

  Options: `:project_root` (nil outside a project). Tests can override every read: `:place`, `:recents` (paths relative to the root), `:projects` (roots) and `:git`.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    root = Keyword.get(opts, :project_root)
    place = Keyword.get_lazy(opts, :place, fn -> place_of(root) end)
    recents = Keyword.get_lazy(opts, :recents, fn -> recents_of(place) end)
    projects = Keyword.get_lazy(opts, :projects, fn -> projects_of(place) end)

    home = %__MODULE__{
      place: place,
      root: root,
      canonical_root: if(root, do: canonical(root)),
      git: Keyword.get_lazy(opts, :git, fn -> git_of(place, root) end),
      recents: Enum.take(recents, @max_rows),
      projects: Enum.take(projects, @max_rows)
    }

    %{home | focused_id: List.first(item_ids(home, []))}
  end

  @doc """
  Ordered focusable item ids: recent files or recent projects, then Minga's tasks, then the next actions.

  In a folder that is not a project the file tree action comes first among the actions, because there is nothing recent to go back to.
  """
  @spec item_ids(t(), [String.t()]) :: [String.t()]
  def item_ids(%__MODULE__{} = home, task_ids) do
    rows(home) ++ task_ids ++ Enum.map(actions(home), &action_id/1)
  end

  @doc "The next actions for this home, as `{command, label}` in display order."
  @spec actions(t()) :: [{atom(), String.t()}]
  def actions(%__MODULE__{place: :project}) do
    [
      {:project_find_file, "Find a file"},
      {:agent_new_task, "New task"},
      {:toggle_file_tree, "File tree"},
      {:project_switch, "Switch project"}
    ]
  end

  def actions(%__MODULE__{place: :folder}) do
    [
      {:toggle_file_tree, "File tree"},
      {:project_find_file, "Find a file"},
      {:project_add, "Remember as a project"},
      {:agent_new_task, "New task"}
    ]
  end

  def actions(%__MODULE__{place: :outside}) do
    [
      {:project_switch, "Switch project"},
      {:find_file, "Find a file"},
      {:project_add, "Add a project"}
    ]
  end

  @doc "The item id for a next action."
  @spec action_id({atom(), String.t()} | atom()) :: String.t()
  def action_id({command, _label}), do: action_id(command)
  def action_id(command) when is_atom(command), do: "action-" <> Atom.to_string(command)

  @doc "The item id for the recent file at 1-based position `i`."
  @spec recent_id(pos_integer()) :: String.t()
  def recent_id(i) when is_integer(i) and i > 0, do: "recent-#{i}"

  @doc "The item id for the recent project at 1-based position `i`."
  @spec project_id(pos_integer()) :: String.t()
  def project_id(i) when is_integer(i) and i > 0, do: "project-#{i}"

  @doc "The item id for a Minga task, by its exact conversation id."
  @spec task_id(String.t()) :: String.t()
  def task_id(id) when is_binary(id), do: "task-" <> id

  @type activation ::
          {:edit, String.t()}
          | {:open_project, String.t()}
          | {:conversation, String.t()}
          | {:command, atom()}

  @doc "Resolves the number key's recent file or recent project on this home."
  @spec numbered_activation(t(), pos_integer()) :: activation() | nil
  def numbered_activation(%__MODULE__{place: :outside} = home, number),
    do: row_activation(home, :project, number)

  def numbered_activation(%__MODULE__{} = home, number),
    do: row_activation(home, :recent, number)

  @doc "Resolves a home item ID in the current snapshot without performing its action."
  @spec activation(t(), String.t()) :: activation() | nil
  def activation(%__MODULE__{} = home, "recent-" <> idx),
    do: resolve_row(home, :recent, idx)

  def activation(%__MODULE__{} = home, "project-" <> idx),
    do: resolve_row(home, :project, idx)

  def activation(%__MODULE__{}, "task-" <> id) when byte_size(id) > 0,
    do: {:conversation, id}

  def activation(%__MODULE__{} = home, "action-" <> _ = id) do
    Enum.find_value(actions(home), fn {command, _label} ->
      if action_id(command) == id, do: {:command, command}
    end)
  end

  def activation(%__MODULE__{}, _id), do: nil

  @spec resolve_row(t(), :recent | :project, String.t()) :: activation() | nil
  defp resolve_row(home, kind, idx) do
    case Integer.parse(idx) do
      {i, ""} when i > 0 -> row_activation(home, kind, i)
      _other -> nil
    end
  end

  @spec row_activation(t(), :recent | :project, pos_integer()) :: activation() | nil
  defp row_activation(%__MODULE__{recents: recents, root: root}, :recent, i) do
    case Enum.at(recents, i - 1) do
      path when is_binary(path) -> {:edit, if(root, do: Path.expand(path, root), else: path)}
      _other -> nil
    end
  end

  defp row_activation(%__MODULE__{projects: projects}, :project, i) do
    case Enum.at(projects, i - 1) do
      nil -> nil
      root -> {:open_project, root}
    end
  end

  @doc """
  Marks the recent projects with unsaved text waiting in swap files (`Minga.Session.recoverable_projects/1`), so the home says where text can be recovered.

  Roots are compared as canonical paths, the way session files are keyed.
  """
  @spec mark_waiting(t(), [%{root: String.t() | nil, files: pos_integer()}]) :: t()
  def mark_waiting(%__MODULE__{projects: projects} = home, waiting) do
    roots =
      for %{root: root} when is_binary(root) <- waiting, into: MapSet.new(), do: canonical(root)

    %{
      home
      | waiting: projects |> Enum.filter(&MapSet.member?(roots, canonical(&1))) |> MapSet.new()
    }
  end

  @doc "True when a recent project has unsaved text waiting."
  @spec waiting?(t(), String.t()) :: boolean()
  def waiting?(%__MODULE__{waiting: waiting}, root), do: MapSet.member?(waiting, root)

  @spec canonical(String.t()) :: String.t()
  defp canonical(root) do
    case Minga.Project.Root.canonical_path(root) do
      {:ok, path} -> path
      _error -> Path.expand(root)
    end
  end

  @doc """
  Takes a repository's new status for the header, when the home's root is inside that repository.

  `Git.Repo` publishes status on `:git_status_changed`; the home starts without it when the repository was not tracked yet.
  """
  @spec accept_git(t(), Minga.Events.GitStatusEvent.t()) :: t()
  def accept_git(%__MODULE__{root: root} = home, %Minga.Events.GitStatusEvent{} = event)
      when is_binary(root) and is_binary(event.branch) do
    if root == event.git_root or String.starts_with?(root, event.git_root <> "/"),
      do: %{home | git: %{branch: event.branch, changed: length(event.entries)}},
      else: home
  end

  def accept_git(%__MODULE__{} = home, _event), do: home

  @type task :: {String.t(), MingaEditor.Agent.Tasks.Entry.t()}

  @doc "Lists the project's tracked tasks whose exact conversation can open from Home."
  @spec tasks(MingaEditor.Agent.Tasks.t(), MingaEditor.State.Conversations.t(), t()) :: [task()]
  def tasks(%MingaEditor.Agent.Tasks{} = tasks, conversations, %__MODULE__{} = home) do
    for %{item: %MingaEditor.Agent.Tasks.Entry{pid: pid, task_id: id} = entry, depth: 0} <-
          MingaEditor.Agent.Tasks.tree(tasks),
        %Conversation{session: ^pid} = conversation <- [Map.get(conversations, id)],
        in_project?(conversation, home),
        do: {id, entry}
  end

  @spec in_project?(Conversation.t(), t()) :: boolean()
  defp in_project?(%Conversation{project_root: nil}, _home), do: true
  defp in_project?(_conversation, %__MODULE__{root: nil}), do: true

  # Local conversations capture their canonical source root at launch or restore.
  defp in_project?(%Conversation{remote_session: nil, project_root: task_root}, home),
    do: task_root == home.canonical_root

  # A remote conversation is associated with the original local tree spelling.
  defp in_project?(%Conversation{project_root: task_root}, home),
    do: Path.expand(task_root) == Path.expand(home.root)

  @doc "The item ids of the tasks the home lists, for the focus functions."
  @spec task_ids(MingaEditor.Agent.Tasks.t(), MingaEditor.State.Conversations.t(), t()) :: [
          String.t()
        ]
  def task_ids(tasks, conversations, home),
    do: tasks |> tasks(conversations, home) |> Enum.map(fn {id, _entry} -> task_id(id) end)

  @doc "Moves focus by one step or to an edge, over the rows and the current tasks."
  @spec move_focus(t(), :next | :prev | :first | :last, [String.t()]) :: t()
  def move_focus(%__MODULE__{} = home, direction, task_ids) do
    ids = item_ids(home, task_ids)
    current = Enum.find_index(ids, &(&1 == home.focused_id)) || 0

    target =
      case direction do
        :next -> min(current + 1, length(ids) - 1)
        :prev -> max(current - 1, 0)
        :first -> 0
        :last -> length(ids) - 1
      end

    %{home | focused_id: Enum.at(ids, target)}
  end

  @doc "Sets focus to a specific item id when it exists."
  @spec focus(t(), String.t(), [String.t()]) :: t()
  def focus(%__MODULE__{} = home, id, task_ids) do
    if id in item_ids(home, task_ids), do: %{home | focused_id: id}, else: home
  end

  @doc """
  Handles a `g` keypress for the `gg` go-to-first chord.

  The first `g` arms the pending state; the second moves focus to the first item. Any other key must call `clear_pending_g/1`.
  """
  @spec press_g(t(), [String.t()]) :: t()
  def press_g(%__MODULE__{pending_g?: true} = home, task_ids) do
    %{move_focus(home, :first, task_ids) | pending_g?: false}
  end

  def press_g(%__MODULE__{} = home, _task_ids), do: %{home | pending_g?: true}

  @doc "Disarms a pending `gg` chord."
  @spec clear_pending_g(t()) :: t()
  def clear_pending_g(%__MODULE__{} = home), do: %{home | pending_g?: false}

  @spec rows(t()) :: [String.t()]
  defp rows(%__MODULE__{place: :outside, projects: projects}),
    do: projects |> Enum.with_index(1) |> Enum.map(fn {_root, i} -> project_id(i) end)

  defp rows(%__MODULE__{recents: recents}),
    do: recents |> Enum.with_index(1) |> Enum.map(fn {_path, i} -> recent_id(i) end)

  # A root with a project marker (`.git`, `mix.exs` and the others) is a project.
  # Any other directory is a folder Minga uses as the root for now.
  @spec place_of(String.t() | nil) :: place()
  defp place_of(nil), do: :outside

  defp place_of(root) do
    case Detector.detect_at_directory(root) do
      {:ok, ^root, _type} -> :project
      _other -> :folder
    end
  end

  @spec git_of(place(), String.t() | nil) :: git() | nil
  defp git_of(:outside, _root), do: nil

  defp git_of(_place, root) do
    case Minga.Git.Repo.cached_status_for_path(root) do
      {:ok, %{branch: branch, entries: entries}} when is_binary(branch) ->
        %{branch: branch, changed: length(entries)}

      _other ->
        nil
    end
  end

  @spec recents_of(place()) :: [String.t()]
  defp recents_of(:outside), do: []

  defp recents_of(_place) do
    Minga.Project.recent_files()
  catch
    :exit, _ -> []
  end

  @spec projects_of(place()) :: [String.t()]
  defp projects_of(:outside) do
    Minga.Project.known_projects()
  catch
    :exit, _ -> []
  end

  defp projects_of(_place), do: []
end
