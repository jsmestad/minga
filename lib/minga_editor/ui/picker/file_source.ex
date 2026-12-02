defmodule MingaEditor.UI.Picker.FileSource do
  @moduledoc """
  Picker source for finding and opening files in the project.

  Reads workspace-relative files from one atomic `Minga.Project` snapshot and
  opens the selected file in a new buffer (or switches to it if already open).
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Project.Root
  alias Minga.Project.WorkspaceSnapshot
  alias Minga.Git
  alias Minga.Language
  alias Minga.Log
  alias Minga.Language.Devicon
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Empty
  alias MingaEditor.UI.Picker.FindFileSession
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.ProjectFileCandidate
  alias MingaEditor.UI.Picker.Source
  alias MingaEditor.State.Tab
  alias MingaEditor.UI.Picker.SwitcherNextSteps

  @impl true
  @spec title() :: String.t()
  def title, do: "Find file"

  @impl true
  @spec async?() :: boolean()
  def async?, do: true

  @impl true
  @spec preview?() :: boolean()
  def preview?, do: true

  @impl true
  @spec gui_preview?() :: boolean()
  def gui_preview?, do: true

  @impl true
  @spec candidates(Context.t() | nil) :: [Item.t()]
  def candidates(ctx) do
    case candidate_result(ctx) do
      {:ok, {items, _activation_id}} -> items
      {:error, _message} -> []
    end
  end

  @impl true
  @spec async_fetch(Context.t()) :: {:ok, [Item.t()], map()} | {:error, String.t()}
  def async_fetch(%Context{picker_ui: %{context: %{project_error: message}}})
      when is_binary(message),
      do: {:error, message}

  def async_fetch(ctx) do
    case candidate_result(ctx) do
      {:ok, {items, activation_id}} ->
        {:ok, items, %{project_activation_id: activation_id}}

      {:error, message} ->
        {:error, message}
    end
  end

  @typep fetch_identity ::
           {:project_activation | :conversation_project_activation,
            WorkspaceSnapshot.activation_id()}

  @doc "Returns the immutable activation identity for a project-backed finder request."
  @spec fetch_identity(Context.t()) :: fetch_identity() | nil
  def fetch_identity(%Context{
        picker_ui: %{
          context: %{
            find_file_session: %FindFileSession{project_activation_id: activation_id}
          }
        }
      })
      when is_integer(activation_id),
      do: {:project_activation, activation_id}

  def fetch_identity(%Context{
        picker_ui: %{context: %{directory_activation: {_root, activation_id}}}
      }),
      do: {:conversation_project_activation, activation_id}

  def fetch_identity(%Context{}), do: nil

  @doc "Returns whether a completed project fetch still belongs to the active activation."
  @spec current_fetch?(
          fetch_identity() | nil,
          Source.fetch_meta() | nil,
          GenServer.server()
        ) :: boolean()
  def current_fetch?({:project_activation, activation_id}, nil, project),
    do: current_activation?(activation_id, project)

  # A captured conversation picker can show the failure of its own live
  # request after the project changes, but cannot publish successful rows.
  def current_fetch?({:conversation_project_activation, _activation_id}, nil, _project), do: true

  def current_fetch?(identity, %{project_activation_id: activation_id}, project) do
    identity_matches?(identity, activation_id) and current_activation?(activation_id, project)
  end

  def current_fetch?(nil, nil, _project), do: true
  def current_fetch?(_identity, _meta, _project), do: false

  @doc "Returns whether a project candidate belongs to the active workspace activation."
  @spec current_candidate?(ProjectFileCandidate.t(), GenServer.server()) :: boolean()
  def current_candidate?(%ProjectFileCandidate{activation_id: nil}, _project), do: false

  def current_candidate?(%ProjectFileCandidate{activation_id: activation_id}, project),
    do: current_activation?(activation_id, project)

  @inactive_workspace "Directory workspace is no longer active"
  @typep project_request ::
           FindFileSession.t()
           | {Root.t(), WorkspaceSnapshot.activation_id()}
           | Root.t()
           | :active
           | :no_workspace
  @typep candidate_result ::
           {:ok, {[Item.t()], WorkspaceSnapshot.activation_id()}} | {:error, String.t()}

  @doc "Captures the directory activation under which a conversation opened this picker."
  @spec conversation_context(MingaEditor.State.t(), Tab.Agent.navigation_target() | nil) :: map()
  def conversation_context(state, origin) do
    context = %{conversation_origin: origin}

    with {:ok, %WorkspaceSnapshot{root: root, activation_id: id}} <-
           active_workspace(state.interaction.project_server),
         {:ok, path} <- conversation_root(state.workspace),
         ^path <- root.path do
      Map.put(context, :directory_activation, {root, id})
    else
      {:error, message} when is_binary(message) -> Map.put(context, :project_error, message)
      _inactive -> Map.put(context, :project_error, @inactive_workspace)
    end
  end

  @spec conversation_root(SessionState.t()) :: {:ok, String.t()} | {:error, term()}
  defp conversation_root(workspace) do
    case SessionState.project_root(workspace) do
      root when is_binary(root) -> Root.canonical_path(root)
      nil -> {:error, "No directory workspace active. Open a folder or switch project."}
    end
  end

  @spec candidate_result(Context.t() | nil) :: candidate_result()
  defp candidate_result(%Context{project_server: project} = ctx),
    do: candidate_result(ctx, project)

  defp candidate_result(nil), do: candidate_result(nil, Minga.Project)

  @spec candidate_result(Context.t() | nil, GenServer.server()) :: candidate_result()
  defp candidate_result(ctx, project) do
    with {:ok, workspace} <- active_workspace(project),
         {:ok, root} <- admit_inventory(workspace, project_request(ctx)) do
      ranked_candidates(workspace, root, project, selection_context(ctx))
    end
  end

  @spec selection_context(Context.t() | nil) :: map()
  defp selection_context(%Context{picker_ui: %{context: %{conversation_origin: origin}}}),
    do: %{conversation_origin: origin}

  defp selection_context(_context), do: %{}

  @spec ranked_candidates(WorkspaceSnapshot.t(), Root.t(), GenServer.server(), map()) ::
          candidate_result()
  defp ranked_candidates(
         %WorkspaceSnapshot{files: paths, activation_id: activation_id},
         root,
         project,
         selection
       ) do
    frecency_map = build_frecency_map(project)
    git_status_map = build_git_status_map(root.path)
    score_map = build_score_map(frecency_map, git_status_map)

    items =
      paths
      |> Enum.flat_map(&lean_candidate(&1, git_status_map, root, activation_id, selection))
      |> sort_by_score(score_map)

    {:ok, {items, activation_id}}
  end

  # The picker reads only the Project-owned cache.
  # A managed `:project_rebuilt` event refreshes an open picker after an empty cache fills.
  # A `:project_rebuild_failed` event refreshes it too, so the picker shows the inventory failure.
  # Picker tasks never start recursive inventory.
  @spec admit_inventory(WorkspaceSnapshot.t() | nil, project_request()) ::
          {:ok, Root.t()} | {:error, String.t()}
  defp admit_inventory(nil, %FindFileSession{}), do: {:error, @inactive_workspace}

  defp admit_inventory(
         %WorkspaceSnapshot{root: active_root, activation_id: id} = active,
         {%Root{} = root, id}
       ) do
    with {:ok, ^active_root} <- admit_inventory(active, :active),
         do: admit_root(root, active_root)
  end

  defp admit_inventory(_workspace, {%Root{}, _activation_id}), do: {:error, @inactive_workspace}

  defp admit_inventory(workspace, request) when is_nil(workspace) or request == :no_workspace,
    do: {:error, "No directory workspace active. Open a folder or switch project."}

  defp admit_inventory(%WorkspaceSnapshot{rebuilding?: true, files: []}, _request),
    do: {:error, "Project file inventory is loading"}

  defp admit_inventory(%WorkspaceSnapshot{inventory_error: message}, _request)
       when is_binary(message),
       do: {:error, "Project file inventory failed: #{message}"}

  defp admit_inventory(%WorkspaceSnapshot{root: root}, :active), do: {:ok, root}

  defp admit_inventory(
         %WorkspaceSnapshot{activation_id: activation_id, root: active_root},
         %FindFileSession{project_root: root, project_activation_id: activation_id}
       ),
       do: admit_root(root, active_root)

  defp admit_inventory(%WorkspaceSnapshot{}, %FindFileSession{}),
    do: {:error, @inactive_workspace}

  defp admit_inventory(%WorkspaceSnapshot{root: active_root}, %Root{} = root),
    do: admit_root(root, active_root)

  @spec admit_root(Root.t(), Root.t()) :: {:ok, Root.t()} | {:error, String.t()}
  defp admit_root(%Root{} = requested, %Root{} = active) do
    if Path.expand(requested.path) == Path.expand(active.path),
      do: {:ok, requested},
      else: {:error, @inactive_workspace}
  end

  # Lean candidate: just enough to match (filename label, full-path search text)
  # and to enrich later (git status stashed in `meta`). Icon, color, two-line
  # description, and the status annotation are built in `enrich/1` for the
  # bounded winners only, so a 50k-file repo never materializes 50k rich items.
  @spec lean_candidate(
          String.t(),
          %{String.t() => atom()},
          Root.t(),
          WorkspaceSnapshot.activation_id(),
          map()
        ) :: [Item.t()]
  defp lean_candidate(path, git_status_map, root, activation_id, selection) do
    case ProjectFileCandidate.new(root, path, activation_id) do
      {:ok, candidate} ->
        [
          %Item{
            id: candidate,
            label: Path.basename(candidate.path),
            search_text: candidate.path,
            meta: Map.put(selection, :git, Map.get(git_status_map, candidate.path))
          }
        ]

      {:error, reason} ->
        Log.warning(
          :editor,
          "Ignoring invalid cached project path #{inspect(path)}: #{inspect(reason)}"
        )

        []
    end
  end

  @impl true
  @spec enrich([Item.t()]) :: [Item.t()]
  def enrich(items), do: Enum.map(items, &enrich_item/1)

  @spec enrich_item(Item.t()) :: Item.t()
  defp enrich_item(%Item{id: %ProjectFileCandidate{path: path}, meta: meta} = item) do
    filename = Path.basename(path)
    dir = Path.dirname(path)
    ft = Language.detect_filetype(filename)
    {icon, color} = Devicon.icon_and_color(ft)
    dir_display = if dir == ".", do: "", else: dir
    annotation = git_status_annotation(Map.get(meta, :git))

    %{
      item
      | label: "#{icon} #{filename}",
        description: dir_display,
        icon_color: color,
        annotation: annotation
    }
  end

  defp enrich_item(%Item{} = item), do: item

  @impl true
  @spec empty(Empty.request()) :: Empty.t() | nil
  def empty(%{query: query, total: total, context: %{conversation_origin: _origin}}) do
    case String.trim(query) do
      "" ->
        nil

      name ->
        count = SwitcherNextSteps.count(total, "file")

        %Empty{
          title: "Nothing matches #{Empty.quoted(name)}.",
          why: "Searched #{count} in this project.",
          rows: []
        }
    end
  end

  def empty(%{query: query, total: total}),
    do:
      SwitcherNextSteps.empty(query, SwitcherNextSteps.count(total, "file") <> " in this project")

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {:next_step, _step}} = item, state),
    do: SwitcherNextSteps.run(item, state)

  # The semantic preview reads the file without opening it. A live preview must
  # not install a file tab or mutate any of the conversation's buffers.
  def on_select(
        %Item{meta: %{conversation_origin: _origin}},
        %{buffer_lifecycle: %{buffer_add_context: :preview}} = state
      ),
      do: state

  def on_select(%Item{id: %ProjectFileCandidate{} = candidate, meta: meta}, state) do
    if current_candidate?(candidate, state.interaction.project_server) do
      Log.debug(:editor, "[file_picker] on_select path=#{candidate.path}")
      open_selected_file(ProjectFileCandidate.resolve(candidate), candidate, meta, state)
    else
      publish_stale_candidate(state)
    end
  end

  @impl true
  @spec selection_disposition(Item.t(), GenServer.server()) :: Source.selection_disposition()
  def selection_disposition(%Item{id: %ProjectFileCandidate{} = candidate}, project) do
    if current_candidate?(candidate, project),
      do: :accept,
      else: {:reject, stale_candidate_message()}
  end

  def selection_disposition(%Item{id: {:next_step, _step}}, _context), do: :accept

  def selection_disposition(%Item{}, _context),
    do: {:reject, "Project file result is unavailable"}

  @spec open_selected_file(
          {:ok, String.t()} | {:error, ProjectFileCandidate.error()},
          ProjectFileCandidate.t(),
          map(),
          term()
        ) :: term()
  defp open_selected_file({:error, reason}, candidate, _meta, state) do
    Log.error(:editor, "Failed to resolve project file candidate: #{inspect(reason)}")
    publish_open_error(state, candidate)
  end

  defp open_selected_file({:ok, path}, candidate, meta, state) do
    case open_file(state, path, candidate, meta) do
      {:ok, new_state} ->
        record_selection(candidate, state)
        new_state

      {:error, preserved, :conversation_unavailable} ->
        NoticeWorkflow.publish(preserved, "Conversation is no longer available")

      {:error, preserved, :project_changed} ->
        publish_stale_candidate(preserved)

      {:error, preserved, reason} ->
        Minga.Log.error(:editor, "Failed to open file: #{inspect(reason)}")
        publish_open_error(preserved, candidate)
    end
  end

  @spec open_file(MingaEditor.State.t(), String.t(), ProjectFileCandidate.t(), map()) ::
          {:ok, MingaEditor.State.t()} | {:error, MingaEditor.State.t(), term()}
  defp open_file(
         state,
         path,
         %ProjectFileCandidate{root: %Root{path: root}, activation_id: id},
         %{conversation_origin: origin}
       ),
       do: BufferRegistry.open_project_file(state, path, {root, id}, origin)

  defp open_file(state, path, _root, _meta) do
    opts = [
      existing_target: existing_target(state),
      start_opts: [history_attribution: :caller_managed]
    ]

    case BufferRegistry.open_or_activate_path(state, path, opts) do
      {:ok, opened, _pid, _status} -> {:ok, opened}
      {:error, reason} -> {:error, state, reason}
    end
  end

  @spec publish_open_error(term(), ProjectFileCandidate.t()) :: term()
  defp publish_open_error(
         %{buffer_lifecycle: %{buffer_add_context: :preview}} = state,
         %ProjectFileCandidate{}
       ),
       do: state

  defp publish_open_error(state, %ProjectFileCandidate{path: path}) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Could not open #{path}")
  end

  @spec publish_stale_candidate(term()) :: term()
  defp publish_stale_candidate(state),
    do: MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, stale_candidate_message())

  @spec stale_candidate_message() :: String.t()
  defp stale_candidate_message,
    do: "Project changed; refresh Find file before selecting this result"

  @spec existing_target(term()) :: :buffer | :tab
  defp existing_target(state) when state.buffer_lifecycle.buffer_add_context == :preview,
    do: :buffer

  defp existing_target(_state), do: :tab

  @impl true
  @spec pin_path(Item.t()) :: String.t() | nil
  def pin_path(%Item{id: %ProjectFileCandidate{root: root, path: path}}),
    do: Path.join(root.path, path)

  def pin_path(%Item{}), do: nil

  @impl true
  @spec on_cancel(term()) :: term()
  def on_cancel(state), do: Source.restore_or_keep(state)

  @impl true
  @spec actions(Item.t()) :: [MingaEditor.UI.Picker.Source.action_entry()]
  def actions(_item) do
    [{"Open", :open}]
  end

  @impl true
  @spec on_action(term(), Item.t(), term()) :: term()
  def on_action(:open, item, state), do: on_select(item, state)
  def on_action(_action, _item, state), do: state

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec record_selection(ProjectFileCandidate.t(), term()) :: :ok
  defp record_selection(_candidate, %{buffer_lifecycle: %{buffer_add_context: :preview}}),
    do: :ok

  defp record_selection(%ProjectFileCandidate{root: root, path: path}, state) do
    Minga.Project.record_file_for_root(state.interaction.project_server, root, path)
  catch
    :exit, _ -> :ok
  end

  # Rank against the same project that supplied the inventory.
  @spec build_frecency_map(GenServer.server()) :: %{String.t() => non_neg_integer()}
  defp build_frecency_map(project) do
    Minga.Project.frecency_scores(project)
  catch
    :exit, _ -> %{}
  end

  # Build a map of relative_path → git status atom from Git.Repo.
  @spec build_git_status_map(String.t()) :: %{String.t() => atom()}
  defp build_git_status_map(root) do
    with {:ok, git_root} <- Minga.Git.root_for(root),
         repo_pid when is_pid(repo_pid) <- Git.lookup_repo(git_root) do
      Git.Repo.status(repo_pid)
      |> Enum.into(%{}, fn entry -> {entry.path, entry.status} end)
    else
      _ -> %{}
    end
  catch
    :exit, _ -> %{}
  end

  # Each distinct Git status path adds five to its existing frecency score.
  # History-only paths already have the right score.
  @spec build_score_map(%{String.t() => non_neg_integer()}, %{String.t() => atom()}) :: %{
          String.t() => non_neg_integer()
        }
  defp build_score_map(frecency_map, git_status_map) do
    Enum.reduce(git_status_map, frecency_map, fn {path, _status}, scores ->
      Map.update(scores, path, 5, &(&1 + 5))
    end)
  end

  # Keep inventory order only when neither source provided any score.
  @spec sort_by_score([Item.t()], %{String.t() => non_neg_integer()}) :: [Item.t()]
  defp sort_by_score(items, score_map) when map_size(score_map) == 0, do: items

  defp sort_by_score(items, score_map) do
    Enum.sort_by(items, fn %Item{id: %ProjectFileCandidate{path: path}} ->
      score = Map.get(score_map, path, 0)
      depth = Enum.count(Path.split(path)) - 1
      {-score, depth, path}
    end)
  end

  # Returns a status annotation letter for display in the picker.
  @spec git_status_annotation(atom() | nil) :: String.t() | nil
  defp git_status_annotation(:modified), do: "M"
  defp git_status_annotation(:added), do: "A"
  defp git_status_annotation(:deleted), do: "D"
  defp git_status_annotation(:untracked), do: "?"
  defp git_status_annotation(:renamed), do: "R"
  defp git_status_annotation(:copied), do: "C"
  defp git_status_annotation(:conflict), do: "!"
  defp git_status_annotation(_), do: nil

  @spec project_request(Context.t() | nil) :: project_request()
  defp project_request(%Context{picker_ui: %{context: %{directory_activation: capture}}}),
    do: capture

  defp project_request(%Context{
         picker_ui: %{
           context: %{
             find_file_session:
               %FindFileSession{project_root: %Root{}, project_activation_id: activation_id} =
                 session
           }
         }
       })
       when is_integer(activation_id),
       do: session

  defp project_request(%Context{picker_ui: %{context: %{project_root: nil}}}),
    do: :no_workspace

  defp project_request(%Context{picker_ui: %{context: %{project_root: %Root{} = root}}}), do: root
  defp project_request(%Context{file_tree: %{project_root: %Root{} = root}}), do: root
  defp project_request(_ctx), do: :active

  @spec active_workspace(GenServer.server()) ::
          {:ok, WorkspaceSnapshot.t() | nil} | {:error, String.t()}
  defp active_workspace(project) do
    {:ok, Minga.Project.snapshot(project)}
  catch
    :exit, _ -> {:error, "Project service is unavailable"}
  end

  @spec identity_matches?(
          fetch_identity()
          | WorkspaceSnapshot.activation_id()
          | nil,
          WorkspaceSnapshot.activation_id()
        ) :: boolean()
  defp identity_matches?(nil, _activation_id), do: true
  defp identity_matches?({:project_activation, activation_id}, activation_id), do: true

  defp identity_matches?({:conversation_project_activation, activation_id}, activation_id),
    do: true

  defp identity_matches?(activation_id, activation_id), do: true
  defp identity_matches?(_expected, _actual), do: false

  @spec current_activation?(WorkspaceSnapshot.activation_id(), GenServer.server()) :: boolean()
  defp current_activation?(activation_id, project) do
    case active_workspace(project) do
      {:ok, %WorkspaceSnapshot{activation_id: ^activation_id}} -> true
      _inactive_or_changed -> false
    end
  end
end
