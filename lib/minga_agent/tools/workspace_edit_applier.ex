defmodule MingaAgent.Tools.WorkspaceEditApplier do
  @moduledoc """
  Applies LSP rename and code-action edits to the live project, in document order.

  Resolve all target paths before any write because language-server URIs are untrusted. Then capture the text each set of positions refers to. Each file gets one conditional buffer call, so changed text is never overwritten using stale positions and unsaved text is never saved by the tool. A partial result reports what actually reached disk.

  For an unopened target without a numeric LSP version, the server computes against disk. A first response can find those files but cannot prove what bytes the server used. The caller recomputes the pure request once with only those files captured before dispatch. This checks locally observable identity and bytes, not the server's index or an external change that is made and reverted between observations.
  """

  alias Minga.Buffer
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.FileMutation.Receipt
  alias Minga.Buffer.Persistence.SystemFileSystem
  alias Minga.Buffer.TextSnapshot
  alias Minga.LSP.Client
  alias Minga.LSP.Client.OpenDocument
  alias Minga.LSP.PositionEncoding
  alias Minga.LSP.TextEdit
  alias Minga.LSP.WorkspaceEdit.Document
  alias MingaAgent.Changeset.PublicationTarget
  alias MingaAgent.ProjectView
  alias MingaAgent.Session
  alias MingaAgent.Tool.Context
  alias MingaAgent.ToolRouter

  @typep target :: {Document.t(), {String.t(), String.t()}}
  @typep closed_files :: %{String.t() => {PublicationTarget.stamp(), binary()}}
  @opaque replay :: %{
            targets: MapSet.t({String.t(), String.t()}),
            open: Client.workspace_baselines(),
            closed: closed_files()
          }

  @typep plan ::
           {:write, ProjectView.Backend.planned_target(), String.t(),
            [FileMutation.replacement()]}
           | {:error, term()}
           | :unchanged
  @type result :: %{
          written: [String.t()],
          unwritten: [String.t()],
          unconfirmed: [String.t()],
          edits: non_neg_integer(),
          errors: [String.t()],
          waits: [String.t()]
        }
  @typep planned :: {String.t(), plan()}
  @typep progress :: %{
           written: [String.t()],
           unwritten: [String.t()],
           unconfirmed: [String.t()],
           edits: non_neg_integer(),
           errors: [String.t()],
           waits: [String.t()]
         }
  @file_system {SystemFileSystem, []}

  @doc "Applies an edit or returns the disk baselines needed to recompute it once without side effects."
  @spec apply(
          [Document.t()],
          Client.workspace_baselines(),
          PositionEncoding.encoding(),
          Context.t()
        ) ::
          {:ok, result()} | {:recompute, replay()} | {:error, String.t()}
  def apply(documents, observed, encoding, %Context{project_root: root} = context) do
    with {:ok, targets} <- contain(documents, root),
         {:ok, closed} <- capture_closed(targets, observed) do
      if map_size(closed) == 0 do
        {:ok,
         apply_in_order(Enum.map(targets, &plan(&1, observed, %{}, encoding, context)), context)}
      else
        {:recompute,
         %{
           targets: target_keys(targets),
           open: observed_targets(observed, targets),
           closed: closed
         }}
      end
    else
      {:error, errors} when is_list(errors) ->
        {:error,
         Enum.join(
           [
             "Workspace edit refused, no files were changed: it targets paths outside the project"
             | errors
           ],
           "\n"
         )}

      {:error, {path, reason}} ->
        {:error, replay_error("#{path}: #{reason}")}
    end
  end

  @doc "Checks every replay target before starting any write."
  @spec apply_replayed(
          [Document.t()],
          Client.workspace_baselines(),
          replay(),
          PositionEncoding.encoding(),
          Context.t()
        ) ::
          {:ok, result()} | {:error, String.t()}
  def apply_replayed(
        documents,
        observed,
        replay,
        encoding,
        %Context{project_root: root} = context
      ) do
    case contain(documents, root) do
      {:ok, targets} ->
        if target_keys(targets) == replay.targets and
             observed_targets(observed, targets) == replay.open do
          targets
          |> Enum.map(&plan(&1, observed, replay.closed, encoding, context))
          |> apply_replay_plan(context)
        else
          replay_target_changed()
        end

      {:error, _errors} ->
        replay_target_changed()
    end
  end

  @spec replay_target_changed() :: {:error, String.t()}
  defp replay_target_changed,
    do: {:error, replay_error("the target set or an open document changed")}

  @spec apply_replay_plan([planned()], Context.t()) :: {:ok, result()} | {:error, String.t()}
  defp apply_replay_plan(planned, context) do
    case Enum.find(planned, fn {_path, action} -> match?({:error, _}, action) end) do
      nil -> {:ok, apply_in_order(planned, context)}
      {path, {:error, reason}} -> {:error, replay_error("#{path}: #{format_error(reason)}")}
    end
  end

  @spec replay_error(String.t()) :: String.t()
  defp replay_error(reason),
    do: "Workspace edit refused before writing: #{reason}. Rerun the operation."

  @spec target_keys([target()]) :: MapSet.t({String.t(), String.t()})
  defp target_keys(targets),
    do: MapSet.new(targets, fn {document, {_, path}} -> {document.uri, path} end)

  @spec observed_targets(Client.workspace_baselines(), [target()]) :: Client.workspace_baselines()
  defp observed_targets(observed, targets),
    do: Map.take(observed, Enum.map(targets, fn {document, _} -> document.uri end))

  @spec capture_closed([target()], Client.workspace_baselines()) ::
          {:ok, closed_files()} | {:error, {String.t(), String.t()}}
  defp capture_closed(targets, observed) do
    Enum.reduce_while(targets, {:ok, %{}}, fn
      {%Document{edits: [_ | _], uri: uri, version: nil}, {shown, path}}, {:ok, captured} ->
        capture_closed_target(captured, observed, uri, shown, path)

      _other, result ->
        {:cont, result}
    end)
  end

  @spec capture_closed_target(
          closed_files(),
          Client.workspace_baselines(),
          String.t(),
          String.t(),
          String.t()
        ) :: {:cont, {:ok, closed_files()}} | {:halt, {:error, {String.t(), String.t()}}}
  defp capture_closed_target(captured, observed, uri, shown, path) do
    if is_map_key(observed, uri) or is_map_key(captured, uri) or
         Buffer.pid_for_file(path) != :not_found do
      {:cont, {:ok, captured}}
    else
      case capture_closed_file(path) do
        {:ok, baseline} -> {:cont, {:ok, Map.put(captured, uri, baseline)}}
        {:error, reason} -> {:halt, {:error, {shown, reason}}}
      end
    end
  end

  @spec capture_closed_file(String.t()) ::
          {:ok, {PublicationTarget.stamp(), binary()}} | {:error, String.t()}
  defp capture_closed_file(path) do
    case read_stable_file(path) do
      {:ok, stamp, bytes} ->
        # Replay compares the same bytes before decoding any LSP positions.
        if String.valid?(bytes),
          do: {:ok, {stamp, bytes}},
          else: {:error, "the unopened file is not valid UTF-8"}

      {:error, reason} ->
        {:error, "cannot capture the disk file (#{inspect(reason)})"}
    end
  end

  @spec read_stable_file(String.t()) ::
          {:ok, PublicationTarget.stamp(), binary()} | {:error, term()}
  defp read_stable_file(path) do
    with {:ok, stamp} <- PublicationTarget.file_stamp(path),
         {:ok, bytes} <- File.read(path),
         {:ok, ^stamp} <- PublicationTarget.file_stamp(path) do
      {:ok, stamp, bytes}
    else
      {:ok, _changed} -> {:error, :write_target_changed}
      {:error, _reason} = error -> error
    end
  end

  @spec contain([Document.t()], String.t()) ::
          {:ok, [target()]} | {:error, [String.t()]}
  defp contain(documents, root) do
    {targets, errors} =
      Enum.reduce(documents, {[], []}, fn document, {targets, errors} ->
        case PublicationTarget.relative_path(root, document.path, @file_system) do
          {:ok, paths} -> {[{document, paths} | targets], errors}
          {:error, reason} -> {targets, [line(document.path, containment_error(reason)) | errors]}
        end
      end)

    case errors do
      [] -> {:ok, Enum.reverse(targets)}
      [_ | _] -> {:error, Enum.reverse(errors)}
    end
  end

  @spec containment_error(PublicationTarget.error()) :: String.t()
  defp containment_error(:outside_project_root), do: "outside the project root"
  defp containment_error(:invalid_path), do: "not a file path inside the project"
  defp containment_error(reason), do: "could not resolve the path: #{inspect(reason)}"

  @spec plan(
          target(),
          Client.workspace_baselines(),
          closed_files(),
          PositionEncoding.encoding(),
          Context.t()
        ) :: planned()
  defp plan(
         {%Document{edits: [], version: nil}, {shown, _path}},
         _client,
         _closed,
         _encoding,
         _context
       ),
       do: {shown, :unchanged}

  defp plan({document, {shown, path}}, observed, closed, encoding, context) do
    plan =
      with {:ok, old, owner, stamp} <- baseline(document, path, observed, closed),
           {:ok, replacements} <- TextEdit.replacements(old, document.edits, encoding) do
        if replacements == [] do
          :unchanged
        else
          expected =
            FileMutation.revision(
              old,
              nil,
              {:project_view, Path.join(context.project_root, shown)}
            )

          {:write, {document.path, path, owner, stamp}, expected, replacements}
        end
      end

    {shown, plan}
  catch
    :exit, reason -> {shown, {:error, {:buffer_unavailable, reason}}}
  end

  @spec baseline(Document.t(), String.t(), Client.workspace_baselines(), closed_files()) ::
          {:ok, binary(), pid() | nil, PublicationTarget.stamp()} | {:error, term()}
  defp baseline(%Document{uri: uri, version: nil}, path, _observed, closed)
       when is_map_key(closed, uri) do
    {stamp, bytes} = Map.fetch!(closed, uri)

    with :not_found <- Buffer.pid_for_file(path),
         {:ok, ^stamp, ^bytes} <- read_stable_file(path) do
      {:ok, bytes, nil, stamp}
    else
      _changed -> {:error, "the unopened file changed during recomputation"}
    end
  end

  defp baseline(document, path, observed, _closed) do
    case {Buffer.editable_file_owner(path), Map.get(observed, document.uri)} do
      {{:ok, buffer}, %OpenDocument{buffer: buffer} = server_doc} ->
        %TextSnapshot{} = text = Buffer.text_snapshot(buffer)
        wire_version = document.version || server_doc.version

        with :ok <-
               OpenDocument.validate(
                 server_doc,
                 wire_version,
                 buffer,
                 text.version,
                 text.sequence
               ),
             {:ok, stamp} <- PublicationTarget.file_stamp(path),
             do: {:ok, text.content, buffer, stamp}

      {{:error, :ambiguous_file_owner} = error, _} ->
        error

      {:not_found, _} when is_integer(document.version) ->
        {:error, "cannot verify document version for a closed file"}

      _unobserved ->
        {:error, "cannot verify the text the language server observed"}
    end
  end

  @spec apply_in_order([planned()], Context.t()) :: result()
  defp apply_in_order(
         planned,
         %Context{router_context: %{project_view: %ProjectView{}}} = context
       ) do
    progress = %{written: [], unwritten: [], unconfirmed: [], edits: 0, errors: [], waits: []}

    case plan_edit(context, planned) do
      :ok ->
        write_files(planned, context, progress)

      {:error, :stale_invocation} ->
        stopped_result(planned, progress, "No file write started before the task stopped.")
    end
  end

  defp apply_in_order(_planned, %Context{}),
    do: %{
      written: [],
      unwritten: [],
      unconfirmed: [],
      edits: 0,
      waits: [],
      errors: ["  no editable project view"]
    }

  @spec plan_edit(Context.t(), [planned()]) :: :ok | {:error, :stale_invocation}
  defp plan_edit(%Context{session_invocation: {session, invocation}}, planned) do
    paths = for {path, plan} <- planned, plan != :unchanged, do: path
    Session.plan_workspace_edit(session, invocation, paths)
  end

  defp plan_edit(%Context{}, _planned), do: :ok

  @spec write_files([planned()], Context.t(), progress()) :: result()
  defp write_files([], _context, progress), do: result(progress)

  defp write_files([{shown, plan} | rest] = remaining, context, progress) do
    case write_one(shown, plan, context, progress) do
      :stopped ->
        stopped_result(remaining, progress, "Stopped before writing #{shown}.")

      {:continue, next} ->
        write_files(rest, context, next)
    end
  end

  @spec write_one(String.t(), plan(), Context.t(), progress()) ::
          :stopped | {:continue, progress()}
  defp write_one(_shown, :unchanged, _context, progress), do: {:continue, progress}

  defp write_one(shown, {:error, reason}, _context, progress),
    do: {:continue, failed(progress, shown, reason)}

  defp write_one(shown, {:write, target, expected, replacements}, context, progress) do
    opts = [{:planned_target, target} | Context.file_mutation_options(context, shown)]
    path = Path.join(context.project_root, shown)

    case ToolRouter.conditional_mutate(
           context.router_context,
           path,
           expected,
           {:replace_ranges, replacements},
           opts
         ) do
      {:ok, %Receipt{before: bytes, after: bytes}} ->
        {:continue, progress}

      {:ok, %Receipt{} = receipt} ->
        waits =
          if receipt.waited?,
            do: ["Waited for the user to save #{shown}, then made the edit." | progress.waits],
            else: progress.waits

        {:continue,
         %{
           progress
           | written: [shown | progress.written],
             edits: progress.edits + length(replacements),
             waits: waits
         }}

      {:error, reason} when reason in [:stopped, :stopped_while_waiting, :stale_invocation] ->
        :stopped

      {:error, reason} ->
        {:continue, failed(progress, shown, reason)}
    end
  end

  @spec failed(progress(), String.t(), term()) :: progress()
  defp failed(progress, shown, :write_outcome_unconfirmed) do
    %{
      progress
      | unconfirmed: [shown | progress.unconfirmed],
        errors: [line(shown, "write outcome could not be confirmed") | progress.errors]
    }
  end

  defp failed(progress, shown, reason) do
    %{
      progress
      | unwritten: [shown | progress.unwritten],
        errors: [line(shown, format_error(reason)) | progress.errors]
    }
  end

  @spec format_error(term()) :: String.t()
  defp format_error(reason) do
    case reason do
      :stale_revision ->
        "content no longer matches the language server's edit"

      :write_target_changed ->
        "the file no longer matches the language server's planned destination"

      :ambiguous_file_owner ->
        "is open in more than one buffer. Close the duplicate buffer and retry."

      :read_only ->
        "buffer is read-only"

      :changed_while_waiting ->
        "changed while you waited for the user to save it, so your edit was not made. Read the file again before editing it."

      :recovered_unsaved_text ->
        "has recovered unsaved text the user has not restored or discarded. Your edit was not made. Ask the user to restore or discard it with SPC q u."

      :buffer_stopped ->
        "was closed while you waited for the user to save it, so your edit was not made. Read the file again before editing it."

      reason when is_binary(reason) ->
        reason

      reason ->
        inspect(reason)
    end
  end

  @spec stopped_result([planned()], progress(), String.t()) :: result()
  defp stopped_result(remaining, progress, reason) do
    unwritten =
      Enum.reduce(remaining, progress.unwritten, fn
        {_shown, :unchanged}, paths -> paths
        {shown, _plan}, paths -> [shown | paths]
      end)

    result(%{progress | unwritten: unwritten, errors: ["  " <> reason | progress.errors]})
  end

  @spec result(progress()) :: result()
  defp result(progress) do
    %{
      written: Enum.reverse(progress.written),
      unwritten: Enum.reverse(progress.unwritten),
      unconfirmed: Enum.reverse(progress.unconfirmed),
      edits: progress.edits,
      errors: Enum.reverse(progress.errors),
      waits: Enum.reverse(progress.waits)
    }
  end

  @doc "Reports which files reached disk and why the others did not."
  @spec file_report(result()) :: [String.t()]
  def file_report(result) do
    written = "  Written: " <> paths(result.written)
    unwritten = "  Not written: " <> paths(result.unwritten)

    case result.unconfirmed do
      [] -> result.errors ++ [written, unwritten]
      files -> result.errors ++ [written, unwritten, "  Unconfirmed files: " <> paths(files)]
    end
  end

  @spec paths([String.t()]) :: String.t()
  defp paths([]), do: "none"
  defp paths(paths), do: Enum.join(paths, ", ")

  @spec line(String.t(), String.t()) :: String.t()
  defp line(path, error), do: "  #{path}: #{error}"
end
