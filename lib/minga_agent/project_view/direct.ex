# credo:disable-for-this-file Credo.Check.Refactor.RedundantWithClauseResult

defmodule MingaAgent.ProjectView.Direct do
  @moduledoc """
  Direct project view backend: Minga edits the project files live (ADR-0012).

  A conditional mutation goes through the file's buffer, which checks the revision and writes the file (`Minga.Buffer.conditional_mutate/6`). A file with no buffer gets one through `Minga.Buffer.acquire_file/3`, with no window. Every mutation takes a lease on its buffer, held by the task's turn (`lease_holder`, by default the calling process), whether the buffer was open or not, so a buffer opened only for Minga closes when the last task using it ends, and a buffer you have open is never closed by Minga (ADR-0012, decision 8). An edit to a buffer with your unsaved edits waits for your save and calls `on_wait` (decision 4).

  Reads come from the file's open buffer, including your unsaved edits, or from disk. Commands run in the project root.

  Every path is checked before it is read, written or deleted: every symlink in it is resolved, and a path that leads outside the project root is refused with `{:error, :outside_project_root}`, through the same rule as publication (`MingaAgent.Changeset.PublicationTarget`). Legacy non-model writes (`write_file/3`, `edit_file/4`, `delete_file/2`) still write the disk directly, replacing the directory entry atomically through `Minga.Buffer.Persistence.LocalWriter`, so a hard link to a file outside the project is broken rather than written through.
  """

  @behaviour MingaAgent.ProjectView.Backend

  alias Minga.Buffer
  alias Minga.Buffer.Author
  alias Minga.Buffer.Document
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.Persistence.LocalWriter
  alias Minga.Buffer.Persistence.SystemFileSystem
  alias Minga.Buffer.Replace
  alias MingaAgent.Changeset.PublicationTarget
  alias MingaAgent.ProjectView
  alias MingaAgent.ProjectView.Source
  alias MingaAgent.WorkingFolder

  require Author

  # Direct writes use the plain file API; the publication backend answers the
  # containment question with the same system calls.
  @file_system {SystemFileSystem, []}

  @type direct_state :: %{modified: MapSet.t(String.t()), deleted: MapSet.t(String.t())}

  @doc "Creates a direct backend view."
  @spec create(String.t(), keyword()) :: {:ok, ProjectView.t()} | {:error, term()}
  def create(project_root, opts \\ []) when is_binary(project_root) do
    root = Path.expand(project_root)

    with :ok <- check_launch(Keyword.get(opts, :launch_folder), root),
         :ok <- if(File.dir?(root), do: :ok, else: {:error, {:not_a_directory, root}}),
         {:ok, ref} <- Agent.start_link(&untouched/0) do
      {:ok, ProjectView.new(__MODULE__, root, ref, opts)}
    end
  end

  # No file changed or deleted yet.
  @spec untouched() :: direct_state()
  defp untouched, do: %{modified: MapSet.new(), deleted: MapSet.new()}

  @impl true
  @spec read_file(ProjectView.t(), String.t()) :: {:ok, binary()} | {:error, term()}
  def read_file(%ProjectView{} = view, relative_path) do
    with {:ok, source} <- resolve_source(view, relative_path),
         :ok <- check_root(view),
         do: read_live(source)
  end

  @impl true
  @spec resolve_source(ProjectView.t(), String.t()) :: {:ok, Source.t()} | {:error, term()}
  def resolve_source(%ProjectView{} = view, relative_path) do
    with :ok <- check_root(view),
         {:ok, real_path} <-
           PublicationTarget.read_path(view.project_root, relative_path, @file_system) do
      source_id = source_id(view, relative_path)

      case Buffer.editable_file_owner(source_id) do
        {:ok, buffer} -> {:ok, Source.buffer(source_id, buffer)}
        :not_found -> {:ok, Source.disk(source_id, real_path)}
        {:error, :ambiguous_file_owner} = error -> error
      end
    end
  end

  @impl true
  @spec conditional_mutate(
          ProjectView.t(),
          String.t(),
          FileMutation.expectation(),
          FileMutation.operation(),
          [ProjectView.Backend.mutate_opt()]
        ) :: {:ok, FileMutation.Receipt.t()} | {:error, term()}
  def conditional_mutate(%ProjectView{} = view, relative_path, expected, operation, opts) do
    source_id = source_id(view, relative_path)
    planned = Keyword.get(opts, :planned_target)

    with :ok <- check_root(view),
         {:ok, target} <- destination(view, relative_path, operation),
         :ok <- validate_planned_path(view, target, planned),
         :ok <- validate_planned_stamp(planned, :admit),
         {:ok, buffer} <- acquire_buffer(view, source_id, operation, opts),
         :ok <- validate_planned_owner(buffer, planned),
         checked =
           {target,
            fn path, phase ->
              with :ok <- check_root(view),
                   :ok <- validate_edit_owner(source_id, buffer),
                   {:ok, current} <-
                     checked_destination(view, relative_path, operation, source_id, path),
                   :ok <- validate_planned_path(view, current, planned),
                   :ok <- validate_planned_stamp(planned, phase),
                   do: {:ok, current}
            end},
         {:ok, receipt} <-
           mutate_buffer(
             buffer,
             {expected, operation},
             {:project_view, source_id},
             view,
             Keyword.put(opts, :target, checked)
           ) do
      track_mutation(view, relative_path, operation)
      {:ok, receipt}
    end
  end

  @impl true
  @spec write_file(ProjectView.t(), String.t(), binary()) :: :ok | {:error, term()}
  def write_file(%ProjectView{} = view, relative_path, content) do
    with :ok <- check_root(view),
         :ok <- ensure_tracking_agent_available(view),
         {:ok, target} <-
           PublicationTarget.write_path(view.project_root, relative_path, @file_system),
         :ok <- LocalWriter.write(target, content, :replace, SystemFileSystem, write_opts(view)),
         :ok <- track_modified(view, relative_path) do
      :ok
    end
  end

  @impl true
  @spec edit_file(ProjectView.t(), String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def edit_file(%ProjectView{} = view, relative_path, old_text, new_text) do
    with {:ok, content} <- read_file(view, relative_path),
         {:ok, edited_doc, _msg} <- Replace.apply(Document.new(content), old_text, new_text, nil),
         :ok <- write_file(view, relative_path, Document.content(edited_doc)) do
      :ok
    end
  end

  @impl true
  @spec delete_file(ProjectView.t(), String.t()) :: :ok | {:error, term()}
  def delete_file(%ProjectView{} = view, relative_path) do
    with :ok <- check_root(view),
         :ok <- ensure_tracking_agent_available(view),
         {:ok, entry} <-
           PublicationTarget.remove_path(view.project_root, relative_path, @file_system),
         :ok <- check_root(view),
         :ok <- File.rm(entry),
         :ok <- track_deleted(view, relative_path) do
      :ok
    end
  end

  @impl true
  @spec list_directory(ProjectView.t(), String.t()) ::
          {:ok, [ProjectView.Backend.directory_entry()]} | {:error, term()}
  def list_directory(%ProjectView{} = view, relative_path) do
    with :ok <- check_root(view),
         {:ok, directory} <- directory_path(view, relative_path),
         {:ok, names} <- File.ls(directory) do
      {:ok, names |> Enum.sort() |> Enum.map(&directory_entry(directory, &1))}
    end
  end

  @impl true
  @spec working_dir(ProjectView.t()) :: String.t() | {:error, term()}
  def working_dir(%ProjectView{project_root: root} = view) do
    with :ok <- check_root(view), do: root
  end

  @impl true
  @spec prepare_working_dir(ProjectView.t()) :: {:ok, String.t()} | {:error, term()}
  def prepare_working_dir(%ProjectView{project_root: root} = view) do
    with :ok <- check_root(view), do: {:ok, root}
  end

  @impl true
  @spec command_env(ProjectView.t()) :: [{String.t(), String.t()}] | {:error, term()}
  def command_env(%ProjectView{} = view) do
    with :ok <- check_root(view), do: []
  end

  @spec check_root(ProjectView.t()) :: :ok | {:error, :launch_folder_changed}
  defp check_root(%ProjectView{launch_folder: launch, project_root: root}),
    do: check_launch(launch, root)

  @spec check_launch(WorkingFolder.launch_selection() | nil, String.t()) ::
          :ok | {:error, :launch_folder_changed}
  defp check_launch(nil, _root), do: :ok

  defp check_launch(launch, root) do
    if WorkingFolder.launch_directory?(launch, root),
      do: :ok,
      else: {:error, :launch_folder_changed}
  end

  @spec write_opts(ProjectView.t()) :: keyword()
  defp write_opts(%ProjectView{launch_folder: nil}), do: []
  defp write_opts(view), do: [before_commit: fn -> check_root(view) end]

  @impl true
  @spec diff(ProjectView.t()) :: {:ok, [map()]} | {:error, term()}
  def diff(%ProjectView{} = view) do
    state = Agent.get(view.ref, & &1)

    modified = Enum.map(Enum.sort(state.modified), &%{path: &1, kind: :modified})
    deleted = Enum.map(Enum.sort(state.deleted), &%{path: &1, kind: :deleted})

    {:ok, modified ++ deleted}
  catch
    :exit, reason -> {:error, {:direct_view_unavailable, reason}}
  end

  @impl true
  @spec promote(ProjectView.t(), term()) :: :ok | {:conflict, map()} | {:error, term()}
  def promote(%ProjectView{}, :project_root), do: :ok

  def promote(%ProjectView{project_root: root} = view, target) when is_binary(target) do
    if Path.expand(target) == root,
      do: promote(view, :project_root),
      else: {:error, {:unsupported_target, target}}
  end

  def promote(%ProjectView{}, target), do: {:error, {:unsupported_target, target}}

  @impl true
  @spec discard_file(ProjectView.t(), String.t()) :: :ok | {:error, term()}
  def discard_file(%ProjectView{} = _view, _relative_path) do
    {:error, :discard_not_supported}
  end

  @impl true
  @spec discard(ProjectView.t()) :: :ok | {:error, term()}
  def discard(%ProjectView{} = _view) do
    {:error, :discard_not_supported}
  end

  @impl true
  @spec close(ProjectView.t()) :: :ok | {:error, term()}
  def close(%ProjectView{} = view) do
    Agent.stop(view.ref)
  catch
    :exit, _ -> :ok
  end

  @impl true
  @spec capabilities(ProjectView.t()) :: ProjectView.Backend.capabilities()
  def capabilities(%ProjectView{}) do
    %{
      isolation: :none,
      mutates_project_root: true,
      supports_promote: true,
      supports_discard: false,
      supports_command_env: true
    }
  end

  # ── Live edits through buffers ──

  # The source id is the path the agent names in the project, the same for reads and writes, so the revision a read
  # returns is the one the buffer checks.
  @spec source_id(ProjectView.t(), String.t()) :: String.t()
  defp source_id(%ProjectView{project_root: root}, relative_path),
    do: Path.join(root, relative_path)

  # A deletion unlinks the named entry, so an in-project symlink is removed rather than its target; every other
  # operation writes the file the path resolves to. Either way the path must stay inside the project.
  @spec destination(ProjectView.t(), String.t(), FileMutation.operation()) ::
          {:ok, FileMutation.destination()} | {:error, term()}
  defp destination(view, relative_path, :delete) do
    with {:ok, entry} <-
           PublicationTarget.remove_path(view.project_root, relative_path, @file_system),
         {:ok, backing} <-
           PublicationTarget.read_path(view.project_root, relative_path, @file_system) do
      {:ok, {entry, backing}}
    end
  end

  defp destination(view, relative_path, _operation) do
    with {:ok, path} <-
           PublicationTarget.write_path(view.project_root, relative_path, @file_system),
         do: {:ok, {path, path}}
  end

  @spec checked_destination(
          ProjectView.t(),
          String.t(),
          FileMutation.operation(),
          String.t(),
          String.t()
        ) ::
          {:ok, FileMutation.destination()} | {:error, term()}
  defp checked_destination(view, relative_path, operation, source_id, source_id),
    do: destination(view, relative_path, operation)

  defp checked_destination(view, relative_path, operation, _source_id, buffer_path) do
    with {:ok, {_, backing} = target} <- destination(view, relative_path, operation),
         {:ok, {_, ^backing}} <-
           PublicationTarget.relative_path(view.project_root, buffer_path, @file_system) do
      {:ok, target}
    else
      _ -> {:error, :write_target_changed}
    end
  end

  @spec validate_edit_owner(String.t(), pid()) ::
          :ok | {:error, :ambiguous_file_owner | :write_target_changed}
  defp validate_edit_owner(path, buffer) do
    case Buffer.editable_file_owner(path) do
      {:ok, ^buffer} -> :ok
      {:error, :ambiguous_file_owner} = error -> error
      _owner_changed -> {:error, :write_target_changed}
    end
  end

  @spec validate_planned_path(
          ProjectView.t(),
          FileMutation.destination(),
          ProjectView.Backend.planned_target() | nil
        ) ::
          :ok | {:error, :write_target_changed}
  defp validate_planned_path(_view, _target, nil), do: :ok

  defp validate_planned_path(_view, {path, path}, {path, path, _owner, _stamp}), do: :ok

  defp validate_planned_path(view, {resolved, resolved}, {requested, resolved, _owner, _stamp}) do
    case PublicationTarget.relative_path(view.project_root, requested, @file_system) do
      {:ok, {_, ^resolved}} -> :ok
      _ -> {:error, :write_target_changed}
    end
  end

  defp validate_planned_path(_view, _target, _planned), do: {:error, :write_target_changed}

  @spec validate_planned_owner(pid(), ProjectView.Backend.planned_target() | nil) ::
          :ok | {:error, :write_target_changed}
  defp validate_planned_owner(_buffer, nil), do: :ok
  defp validate_planned_owner(_buffer, {_requested, _resolved, nil, _stamp}), do: :ok
  defp validate_planned_owner(buffer, {_requested, _resolved, buffer, _stamp}), do: :ok
  defp validate_planned_owner(_buffer, _planned), do: {:error, :write_target_changed}

  @spec validate_planned_stamp(
          ProjectView.Backend.planned_target() | nil,
          FileMutation.target_phase()
        ) ::
          :ok | {:error, :write_target_changed}
  # The plan's entry must be unchanged when admitted. After parking, a user's save may replace that
  # entry's inode; the buffer rechecks the destination path and the operation's exact text instead.
  defp validate_planned_stamp({_requested, resolved, _owner, stamp}, :admit) do
    if PublicationTarget.file_stamp(resolved) == {:ok, stamp},
      do: :ok,
      else: {:error, :write_target_changed}
  end

  defp validate_planned_stamp(_planned, _phase), do: :ok

  @spec acquire_buffer(
          ProjectView.t(),
          String.t(),
          FileMutation.operation(),
          [ProjectView.Backend.mutate_opt()]
        ) :: {:ok, pid()} | {:error, term()}
  defp acquire_buffer(view, path, operation, opts) do
    acquisition = [
      lease: Keyword.get(opts, :lease_holder, self()),
      author: open_author(view.edit_source),
      allow_missing: creates?(operation)
    ]

    case Buffer.acquire_file(path, Minga.Events.default_registry(), acquisition) do
      {:ok, buffer, _origin} -> {:ok, buffer}
      {:error, _reason} = error -> error
    end
  end

  # Only a creation may start a buffer for a file that does not exist; anything else reports it missing.
  @spec creates?(FileMutation.operation()) :: boolean()
  defp creates?({:create, _content}), do: true
  defp creates?(_operation), do: false

  @spec open_author(Minga.Buffer.EditSource.undo_source()) :: Minga.Events.BufferEvent.author()
  defp open_author(source) when Author.is_key(source), do: source
  defp open_author(_source), do: :minga

  @spec mutate_buffer(
          pid(),
          {FileMutation.expectation(), FileMutation.operation()},
          FileMutation.identity(),
          ProjectView.t(),
          keyword()
        ) :: {:ok, FileMutation.Receipt.t()} | {:error, term()}
  defp mutate_buffer(buffer, {expected, operation}, identity, view, opts) do
    Buffer.conditional_mutate(
      buffer,
      expected,
      operation,
      identity,
      view.edit_source,
      Keyword.take(opts, [:on_wait, :admission, :target])
    )
  catch
    :exit, reason -> {:error, {:buffer_unavailable, reason}}
  end

  # Reads the text you would see: the open buffer's, or the file on disk when no buffer has it.
  @spec read_live(Source.t()) :: {:ok, binary()} | {:error, term()}
  defp read_live(%Source{owner: {:buffer, buffer}}) do
    {:ok, Buffer.content(buffer)}
  catch
    :exit, reason -> {:error, {:buffer_unavailable, reason}}
  end

  defp read_live(%Source{owner: {:disk, path}}), do: File.read(path)

  @spec directory_path(ProjectView.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  defp directory_path(%ProjectView{project_root: root}, ""), do: {:ok, root}

  defp directory_path(%ProjectView{project_root: root}, relative_path),
    do: PublicationTarget.read_path(root, relative_path, @file_system)

  @spec directory_entry(String.t(), String.t()) :: ProjectView.Backend.directory_entry()
  defp directory_entry(directory, name) do
    type = if File.dir?(Path.join(directory, name)), do: :directory, else: :file
    %{name: name, type: type}
  end

  @spec track_mutation(ProjectView.t(), String.t(), FileMutation.operation()) :: :ok
  defp track_mutation(view, relative_path, :delete) do
    _ = track_deleted(view, relative_path)
    :ok
  end

  defp track_mutation(view, relative_path, _operation) do
    _ = track_modified(view, relative_path)
    :ok
  end

  @spec ensure_tracking_agent_available(ProjectView.t()) :: :ok | {:error, term()}
  defp ensure_tracking_agent_available(%ProjectView{} = view) do
    if Process.alive?(view.ref) do
      :ok
    else
      {:error, {:direct_view_unavailable, :agent_dead}}
    end
  end

  @spec track_modified(ProjectView.t(), String.t()) :: :ok | {:error, term()}
  defp track_modified(%ProjectView{} = view, relative_path) do
    Agent.update(view.ref, fn state ->
      state
      |> Map.update!(:modified, &MapSet.put(&1, relative_path))
      |> Map.update!(:deleted, &MapSet.delete(&1, relative_path))
    end)

    :ok
  catch
    :exit, reason -> {:error, {:direct_view_unavailable, reason}}
  end

  @spec track_deleted(ProjectView.t(), String.t()) :: :ok | {:error, term()}
  defp track_deleted(%ProjectView{} = view, relative_path) do
    Agent.update(view.ref, fn state ->
      state
      |> Map.update!(:modified, &MapSet.delete(&1, relative_path))
      |> Map.update!(:deleted, &MapSet.put(&1, relative_path))
    end)

    :ok
  catch
    :exit, reason -> {:error, {:direct_view_unavailable, reason}}
  end
end
