defmodule MingaEditor.TaskMCP do
  @moduledoc "Opt-in source-launch Unix socket for submitting and reading editor tasks."

  use GenServer

  alias Minga.Project.Root
  alias MingaAgent.WorkingFolder
  alias MingaEditor.GenerationSupervisor
  alias MingaEditor.NativeIPC.RuntimeEntry

  @max_frame 131_072
  @timeout 2_000

  @type launch :: %{
          root: String.t(),
          selection: WorkingFolder.launch_selection(),
          runtime: String.t(),
          uid: non_neg_integer()
        }
  @type state :: %{listener: port(), descriptor: String.t(), socket: String.t()}
  @type identity :: %{checkout: String.t(), generation: String.t(), token: String.t()}

  @doc "Takes consent and scope from the source launcher, not project configuration or a client."
  @spec source_launch() :: launch() | nil
  def source_launch do
    if System.get_env("MINGA_TASK_MCP") == "1", do: opted_in_launch(System.get_env())
  end

  @spec opted_in_launch(map()) :: launch() | nil
  defp opted_in_launch(env) do
    with %{
           "MINGA_TASK_MCP" => "1",
           "MINGA_TASK_MCP_RUNTIME" => runtime,
           "MINGA_TASK_MCP_UID" => uid
         } <- env,
         true <- Minga.CLI.source_profile_env?(env),
         {uid, ""} when uid >= 0 <- Integer.parse(uid),
         :ok <- RuntimeEntry.validate_private(runtime, :directory, uid, 0o700),
         root when is_binary(root) <- Minga.CLI.startup_project_root(),
         {:ok, root} <- Root.canonical_path(root),
         {:project, ^root} = folder <- WorkingFolder.at(root),
         selection = WorkingFolder.pin_launch(folder),
         {:ok, ^folder} <- WorkingFolder.validate_launch(selection) do
      %{root: root, selection: selection, runtime: runtime, uid: uid}
    else
      _not_opted_in_or_unavailable -> nil
    end
  end

  @spec start_link({pid(), launch()}) :: GenServer.on_start()
  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  @spec init({pid(), launch()}) :: {:ok, nil, {:continue, {pid(), launch()}}}
  def init(args) do
    Process.flag(:trap_exit, true)
    {:ok, nil, {:continue, args}}
  end

  # After the child has acknowledged startup, the parent can answer which_children.
  # Resolve the PID once from this supervisor; never resolve a registered/latest Editor.
  @impl true
  @spec handle_continue({pid(), launch()}, nil) :: {:noreply, state()} | {:stop, :normal, nil}
  def handle_continue({generation, launch}, nil) do
    with {:ok, editor} <- GenerationSupervisor.editor_owner(generation),
         {:ok, state, identity} <- open(launch) do
      Process.monitor(editor)
      spawn_link(fn -> accept(state.listener, editor, launch.selection, identity) end)
      send(editor, {:task_mcp_ready, state.descriptor})
      {:noreply, state}
    else
      {:error, _reason} ->
        Minga.Log.warning(:agent, "Task MCP could not open its private launch socket.")
        {:stop, :normal, nil}
    end
  end

  @doc false
  @spec child_spec({pid(), launch()}) :: Supervisor.child_spec()
  def child_spec(args),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [args]}, restart: :transient}

  @impl true
  @spec handle_info(term(), state()) :: {:stop, :normal, state()}
  def handle_info({:DOWN, _, :process, _, _}, state), do: {:stop, :normal, state}
  def handle_info({:EXIT, _, _}, state), do: {:stop, :normal, state}

  @impl true
  @spec terminate(term(), state() | nil) :: :ok
  def terminate(_reason, nil), do: :ok

  def terminate(_reason, state) do
    :gen_tcp.close(state.listener)
    File.rm(state.descriptor)
    File.rm(state.socket)
    :ok
  end

  @spec open(launch()) :: {:ok, state(), identity()} | {:error, term()}
  defp open(launch) do
    generation = RuntimeEntry.random_secret(16)
    socket = Path.join(launch.runtime, generation <> ".sock")
    descriptor = Path.join(launch.runtime, generation <> ".json")
    temp = descriptor <> ".tmp"

    identity = %{
      checkout: launch.root,
      generation: generation,
      token: RuntimeEntry.random_secret(32)
    }

    contents = Map.merge(identity, %{version: 1, socket: socket})

    with :ok <- RuntimeEntry.validate_private(launch.runtime, :directory, launch.uid, 0o700),
         {:ok, listener} <- RuntimeEntry.listen(socket, @max_frame, 16) do
      state = %{listener: listener, descriptor: descriptor, socket: socket}

      with :ok <- :inet.setopts(listener, send_timeout: @timeout, send_timeout_close: true),
           :ok <- File.chmod(socket, 0o600),
           :ok <- RuntimeEntry.validate_private(socket, :other, launch.uid, 0o600),
           :ok <- RuntimeEntry.stage_descriptor(temp, contents, launch.uid),
           :ok <- File.rename(temp, descriptor) do
        {:ok, state, identity}
      else
        {:error, _reason} = error ->
          terminate(:open_failed, state)
          File.rm(temp)
          error
      end
    end
  end

  @spec accept(port(), pid(), WorkingFolder.launch_selection(), identity()) :: :ok
  defp accept(listener, editor, selection, identity) do
    case :gen_tcp.accept(listener) do
      {:ok, client} ->
        serve(client, editor, selection, identity)
        :gen_tcp.close(client)
        accept(listener, editor, selection, identity)

      {:error, _closed} ->
        :ok
    end
  end

  @spec serve(port(), pid(), WorkingFolder.launch_selection(), identity()) ::
          :ok | {:error, term()}
  defp serve(client, editor, selection, identity) do
    with {:ok, payload} <- :gen_tcp.recv(client, 0, @timeout) do
      response =
        with {:ok, request} <- JSON.decode(payload),
             :ok <- authenticate(request, identity) do
          dispatch(request, editor, selection)
        else
          {:error, reason} when is_atom(reason) -> {:error, reason}
          _malformed -> {:error, :invalid_request}
        end

      reply =
        case response do
          {:ok, result} -> %{result: result}
          {:error, reason} -> %{error: reason}
        end

      :gen_tcp.send(client, JSON.encode!(reply))
    end
  end

  @spec authenticate(term(), identity()) :: :ok | {:error, atom()}
  defp authenticate(%{"token" => token, "generation" => generation, "checkout" => root}, identity)
       when is_binary(token) and byte_size(token) == 43 do
    cond do
      not :crypto.hash_equals(token, identity.token) -> {:error, :invalid_token}
      generation != identity.generation -> {:error, :generation_mismatch}
      root != identity.checkout -> {:error, :checkout_mismatch}
      true -> :ok
    end
  end

  defp authenticate(_request, _identity), do: {:error, :invalid_token}

  @spec dispatch(map(), pid(), WorkingFolder.launch_selection()) ::
          {:ok, map()} | {:error, atom()}
  defp dispatch(
         %{"op" => "submit_task", "goal" => goal, "submission_id" => id} = request,
         editor,
         selection
       )
       when map_size(request) == 6 do
    deadline = System.monotonic_time(:millisecond) + 5_000
    call_editor(editor, {:task_mcp_submit, selection, goal, id, deadline}, :submission_unknown)
  end

  defp dispatch(%{"op" => "read_task", "handle" => handle} = request, editor, _selection)
       when map_size(request) == 5 and is_binary(handle) and byte_size(handle) == 32,
       do: call_editor(editor, {:task_mcp_read, handle}, :editor_unavailable)

  defp dispatch(%{"op" => "read_task"} = request, _editor, _selection)
       when map_size(request) == 5,
       do: {:error, :unknown_or_expired}

  defp dispatch(%{"op" => op}, _editor, _selection) when op in ["submit_task", "read_task"],
    do: {:error, :invalid_arguments}

  defp dispatch(_request, _editor, _selection), do: {:error, :unsupported_operation}

  @spec call_editor(pid(), term(), atom()) :: {:ok, map()} | {:error, atom()}
  defp call_editor(editor, message, lost_reply) do
    GenServer.call(editor, message, 5_000)
  catch
    :exit, {:noproc, _call} -> {:error, :editor_unavailable}
    :exit, _reason -> {:error, lost_reply}
  end
end
