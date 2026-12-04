defmodule MingaEditor.State.Remote do
  @moduledoc "State for remote agent sessions and remote file buffers."

  @typedoc "Explicit metadata availability for a discovered remote session."
  @type session_details :: MingaAgent.RemoteAPI.SessionInfo.details()
  @type remote_session_entry :: {String.t(), pid(), session_details()}
  @type remote_connection_status :: :connected | :disconnected | :ended | :unavailable
  @type remote_file_key :: {String.t(), String.t()}

  @type attach_request :: {term(), reference()}
  @type pending_endpoint ::
          {String.t(), String.t(), pid(), MingaEditor.Remote.SessionClient.Attachment.t()}

  @type open_intent :: %{
          key: {String.t(), String.t()},
          expected_session: pid() | nil,
          origin: {MingaEditor.Window.id(), MingaEditor.Window.Content.t()},
          tool_call: String.t() | nil,
          source: MingaEditor.Agent.ProvenanceJump.origin() | nil
        }

  @type attachment_key :: {String.t(), String.t()}
  @type withdrawal ::
          {reference(), MingaEditor.Remote.SessionClient.Attachment.t(),
           :attaching | :uncertain | reference()}
  @type withdrawals :: %{attachment_key() => withdrawal()}

  @type t :: %__MODULE__{
          sessions: %{String.t() => [remote_session_entry()]},
          server_status: %{String.t() => remote_connection_status()},
          buffers: %{remote_file_key() => pid()},
          pending_attachments: %{term() => {reference(), [pending_endpoint()]}},
          pending_open: {attach_request(), open_intent()} | nil,
          withdrawing: withdrawals()
        }

  defstruct sessions: %{},
            server_status: %{},
            buffers: %{},
            pending_attachments: %{},
            pending_open: nil,
            withdrawing: %{}

  @doc "Starts a request and returns the endpoints its same-lane predecessor had not committed."
  @spec begin_attach(t(), attach_request()) :: {t(), [pending_endpoint()]}
  def begin_attach(%__MODULE__{} = remote, {lane, request}) do
    {old, pending} = Map.get_and_update(remote.pending_attachments, lane, &{&1, {request, []}})
    {%{remote | pending_attachments: pending}, endpoints(old)}
  end

  @doc "Replaces presentation for an equivalent driver selection without opening another endpoint."
  @spec join_open(t(), open_intent()) :: {:ok, t()} | :different
  def join_open(%__MODULE__{pending_open: {ref, previous}} = remote, intent)
      when previous.key == intent.key and previous.expected_session == intent.expected_session and
             previous.origin == intent.origin,
      do: {:ok, put_open(remote, ref, intent)}

  def join_open(%__MODULE__{}, _intent), do: :different

  @spec put_open(t(), attach_request(), open_intent()) :: t()
  def put_open(%__MODULE__{} = remote, key, intent),
    do: %{remote | pending_open: {key, intent}}

  @spec requested_open(t(), attach_request()) :: open_intent() | nil
  def requested_open(%__MODULE__{pending_open: {key, intent}}, key), do: intent
  def requested_open(%__MODULE__{}, _key), do: nil

  @spec open_request(t(), {String.t(), String.t()}) :: attach_request() | nil
  def open_request(%__MODULE__{pending_open: {request, %{key: key}}}, key), do: request
  def open_request(%__MODULE__{}, _key), do: nil

  @doc "Discards navigation immediately but reserves the broker seat until cleanup is known."
  @spec withdraw_open(t()) :: t()
  def withdraw_open(%__MODULE__{pending_open: {request, %{key: key}}} = remote) do
    {_lane, ref} = request

    case staged_driver(remote, request, key) do
      nil ->
        # An unstaged worker cannot call the broker. Invalidate its admission
        # now so that delayed workers and new selections do not share a seat.
        {remote, []} = finish_attach(remote, request)
        remote

      driver ->
        %{
          remote
          | pending_open: nil,
            withdrawing: Map.put(remote.withdrawing, key, {ref, driver, :attaching})
        }
    end
  end

  def withdraw_open(%__MODULE__{} = remote), do: remote

  @spec blocked?(t(), attachment_key(), pid() | nil) :: boolean()
  def blocked?(%__MODULE__{} = remote, key, session) do
    case Map.fetch(remote.withdrawing, key) do
      {:ok, {_ref, %{session: old}, :uncertain}} -> old == session
      {:ok, _pending_or_unidentified} -> true
      :error -> false
    end
  end

  @doc "Returns the exact retired endpoint a same-Session open must fence."
  @spec recovery_fence(withdrawals(), attachment_key(), pid() | nil) ::
          MingaEditor.Remote.SessionClient.Attachment.t() | nil
  def recovery_fence(withdrawing, key, session) do
    case withdrawing do
      %{^key => {_ref, %{session: ^session} = driver, :uncertain}} -> driver
      _other -> nil
    end
  end

  @spec withdrawn?(t(), {String.t(), String.t()}, reference()) :: boolean()
  def withdrawn?(%__MODULE__{} = remote, key, ref),
    do: match?({^ref, _, :attaching}, Map.get(remote.withdrawing, key))

  @spec settling_open(t(), attachment_key(), reference(), reference()) :: t()
  def settling_open(%__MODULE__{} = remote, key, ref, monitor) do
    {^ref, driver, :attaching} = Map.fetch!(remote.withdrawing, key)
    %{remote | withdrawing: Map.put(remote.withdrawing, key, {ref, driver, monitor})}
  end

  @spec withdrawal_result(t(), {String.t(), String.t()}, reference(), :detached | :uncertain) ::
          t()
  def withdrawal_result(%__MODULE__{} = remote, key, ref, result) do
    case Map.fetch(remote.withdrawing, key) do
      {:ok, {^ref, driver, _phase}} ->
        next =
          case result do
            :detached -> Map.delete(remote.withdrawing, key)
            :uncertain -> Map.put(remote.withdrawing, key, {ref, driver, :uncertain})
          end

        %{remote | withdrawing: next}

      _stale ->
        remote
    end
  end

  @spec released(t(), attachment_key(), pid(), reference(), :detached | :uncertain) ::
          {:ok, t()} | :stale
  def released(%__MODULE__{} = remote, key, endpoint, monitor, result) do
    case Map.fetch(remote.withdrawing, key) do
      {:ok, {ref, %{pid: ^endpoint}, ^monitor}} ->
        {:ok, withdrawal_result(remote, key, ref, result)}

      _stale ->
        :stale
    end
  end

  @spec releasing?(t(), {String.t(), String.t()}, pid()) :: boolean()
  def releasing?(%__MODULE__{} = remote, key, endpoint),
    do:
      match?(
        {_ref, %{pid: ^endpoint}, monitor} when is_reference(monitor),
        Map.get(remote.withdrawing, key)
      )

  @spec release_down(t(), pid(), reference()) :: {:ok, t()} | :unrelated
  def release_down(%__MODULE__{} = remote, endpoint, monitor) do
    Enum.find_value(remote.withdrawing, :unrelated, fn
      {key, {ref, %{pid: ^endpoint}, ^monitor}} ->
        {:ok, withdrawal_result(remote, key, ref, :uncertain)}

      _other ->
        false
    end)
  end

  @spec confirm_replacement(t(), attachment_key(), pid()) :: t()
  def confirm_replacement(%__MODULE__{} = remote, key, session) do
    case Map.fetch(remote.withdrawing, key) do
      {:ok, {_ref, %{session: previous}, :uncertain}} when previous != session ->
        %{remote | withdrawing: Map.delete(remote.withdrawing, key)}

      _unchanged ->
        remote
    end
  end

  @spec staged_driver(t(), attach_request(), attachment_key()) ::
          MingaEditor.Remote.SessionClient.Attachment.t() | nil
  def staged_driver(%__MODULE__{} = remote, {lane, ref}, {id, server}) do
    case Map.fetch(remote.pending_attachments, lane) do
      {:ok, {^ref, staged}} ->
        Enum.find_value(staged, fn
          {^server, ^id, _session, driver} -> driver
          _other -> nil
        end)

      _stale ->
        nil
    end
  end

  @spec pending_request(t(), term()) :: attach_request() | nil
  def pending_request(%__MODULE__{} = remote, lane) do
    case Map.fetch(remote.pending_attachments, lane) do
      {:ok, {ref, _endpoints}} -> {lane, ref}
      :error -> nil
    end
  end

  @doc "Registers an endpoint only with the exact still-admitted attach request."
  @spec stage_attach(
          t(),
          attach_request(),
          pending_endpoint(),
          MingaEditor.Remote.SessionClient.Attachment.t() | nil
        ) :: {:ok, t()} | :stale
  def stage_attach(
        %__MODULE__{} = remote,
        {lane, request},
        {server, id, session, _endpoint} = handle,
        fenced \\ nil
      ) do
    case Map.fetch(remote.pending_attachments, lane) do
      {:ok, {^request, endpoints}} ->
        remote = confirm_fence(remote, {id, server}, session, fenced)

        if blocked?(remote, {id, server}, session) or staged_elsewhere?(remote, server, id) do
          :stale
        else
          {:ok,
           %{
             remote
             | pending_attachments:
                 Map.put(remote.pending_attachments, lane, {request, [handle | endpoints]})
           }}
        end

      _stale ->
        :stale
    end
  end

  @spec staged_elsewhere?(t(), String.t(), String.t()) :: boolean()
  defp staged_elsewhere?(remote, server, id) do
    Enum.any?(remote.pending_attachments, fn {_lane, {_request, staged}} ->
      Enum.any?(staged, &match?({^server, ^id, _, _}, &1))
    end)
  end

  @spec confirm_fence(
          t(),
          attachment_key(),
          pid(),
          MingaEditor.Remote.SessionClient.Attachment.t() | nil
        ) :: t()
  defp confirm_fence(remote, key, session, %{session: session} = fenced) do
    if recovery_fence(remote.withdrawing, key, session) == fenced,
      do: %{remote | withdrawing: Map.delete(remote.withdrawing, key)},
      else: remote
  end

  defp confirm_fence(remote, _key, _session, _fenced), do: remote

  @doc "Checks that the returned driver is the one prepared for this request."
  @spec staged?(t(), attach_request(), pending_endpoint()) :: boolean()
  def staged?(%__MODULE__{} = remote, {lane, request}, endpoint) do
    case Map.fetch(remote.pending_attachments, lane) do
      {:ok, {^request, staged}} -> endpoint in staged
      _stale -> false
    end
  end

  @doc "Discards one finished request without affecting its successor."
  @spec finish_attach(t(), attach_request()) :: {t(), [pending_endpoint()]}
  def finish_attach(%__MODULE__{} = remote, {lane, request}) do
    case Map.fetch(remote.pending_attachments, lane) do
      {:ok, {^request, staged}} ->
        remote = %{remote | pending_attachments: Map.delete(remote.pending_attachments, lane)}
        remote = clear_open(remote, {lane, request})
        {remote, staged}

      _stale ->
        {remote, []}
    end
  end

  @doc "Retires staged endpoints for a server that disconnected, invalidating those exact attempts."
  @spec disconnect_attaches(t(), String.t()) :: {t(), [pending_endpoint()]}
  def disconnect_attaches(%__MODULE__{} = remote, server) do
    remote =
      case remote.pending_open do
        {_request, %{key: {_id, ^server}}} ->
          withdraw_open(remote)

        _other ->
          remote
      end

    {pending, retired} =
      Enum.reduce(remote.pending_attachments, {%{}, []}, fn {lane, {req, staged}}, {kept, all} ->
        {stopped, others} =
          Enum.split_with(staged, fn
            {^server, id, _session, _endpoint} -> not withdrawn?(remote, {id, server}, req)
            _other -> false
          end)

        {Map.put(kept, lane, {req, others}), stopped ++ all}
      end)

    {%{remote | pending_attachments: pending}, retired}
  end

  @spec clear_open(t(), attach_request()) :: t()
  defp clear_open(%__MODULE__{pending_open: {key, _intent}} = remote, key),
    do: %{remote | pending_open: nil}

  defp clear_open(remote, _key), do: remote

  defp endpoints(nil), do: []
  defp endpoints({_request, endpoints}), do: endpoints

  @doc "Stores the latest discovered remote sessions for a server."
  @spec put_sessions(t(), String.t(), [remote_session_entry()]) :: t()
  def put_sessions(%__MODULE__{} = remote, server_name, sessions)
      when is_binary(server_name) and is_list(sessions) do
    %{remote | sessions: Map.put(remote.sessions, server_name, sessions)}
  end

  @doc "Returns all discovered remote sessions grouped by server name."
  @spec sessions(t()) :: %{String.t() => [remote_session_entry()]}
  def sessions(%__MODULE__{} = remote), do: remote.sessions

  @doc "Marks a server's connection status."
  @spec put_server_status(t(), String.t(), remote_connection_status()) :: t()
  def put_server_status(%__MODULE__{} = remote, server_name, status)
      when is_binary(server_name) and status in [:connected, :disconnected, :ended, :unavailable] do
    %{remote | server_status: Map.put(remote.server_status, server_name, status)}
  end

  @doc "Returns a server's known connection status."
  @spec server_status(t(), String.t()) :: remote_connection_status()
  def server_status(%__MODULE__{} = remote, server_name) when is_binary(server_name) do
    Map.get(remote.server_status, server_name, :disconnected)
  end

  @doc "Tracks the buffer pid used to display a remote file."
  @spec put_buffer(t(), String.t(), String.t(), pid()) :: t()
  def put_buffer(%__MODULE__{} = remote, server_name, path, buffer)
      when is_binary(server_name) and is_binary(path) and is_pid(buffer) do
    %{remote | buffers: Map.put(remote.buffers, {server_name, path}, buffer)}
  end

  @doc "Retires every remote file registration that points at `buffer`."
  @spec retire_buffer(t(), pid()) :: t()
  def retire_buffer(%__MODULE__{} = remote, buffer) when is_pid(buffer) do
    %{remote | buffers: Map.reject(remote.buffers, fn {_key, pid} -> pid == buffer end)}
  end

  @doc "Finds an open buffer for a remote file."
  @spec buffer(t(), String.t(), String.t()) :: pid() | nil
  def buffer(%__MODULE__{} = remote, server_name, path)
      when is_binary(server_name) and is_binary(path) do
    Map.get(remote.buffers, {server_name, path})
  end

  @doc "Returns all tracked remote buffers for `path`, across servers."
  @spec buffers_for_path(t(), String.t()) :: [{String.t(), pid()}]
  def buffers_for_path(%__MODULE__{} = remote, path) when is_binary(path) do
    remote.buffers
    |> Enum.filter(fn {{_server_name, remote_path}, _buffer} -> remote_path == path end)
    |> Enum.map(fn {{server_name, _remote_path}, buffer} -> {server_name, buffer} end)
  end

  @doc "Returns all tracked remote buffers with their server names and paths."
  @spec all_buffers(t()) :: [{String.t(), String.t(), pid()}]
  def all_buffers(%__MODULE__{} = remote) do
    Enum.map(remote.buffers, fn {{server_name, remote_path}, buffer} ->
      {server_name, remote_path, buffer}
    end)
  end
end
