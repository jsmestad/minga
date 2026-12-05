defmodule MingaAgent.SessionRecoveryTest do
  use ExUnit.Case, async: true

  alias Minga.Test.StubProvider
  alias MingaAgent.Config, as: AgentConfig
  alias MingaAgent.Credentials.Snapshot, as: CredentialSnapshot
  alias MingaAgent.Providers.Native
  alias MingaAgent.ModelResolver
  alias MingaAgent.Session
  alias MingaAgent.Session.ProviderLifecycle
  alias MingaAgent.SessionStore
  alias MingaAgent.TurnUsage

  # Provider startup runs synchronously inside the Session process
  # (`start_provider/1` -> `provider_module.start_link/1` -> `Native.init/1`).
  # That startup is only ~10ms idle, but under full-suite scheduler contention the
  # Session can stall well past the default 5s `GenServer.call` timeout, so any
  # call that triggers or waits behind startup times out (issue #2663). We wait for
  # startup to finish with `:sys.get_state/2` (a synchronization barrier that
  # drains the Session mailbox) and give startup-triggering calls a generous
  # ceiling, instead of racing the 5s default.
  @startup_timeout 30_000

  # Blocks until the Session has processed every message enqueued before this call,
  # including any `:start_provider` scheduled during `start_link/1` or a preceding
  # `refresh_credentials/1` cast. After it returns the Session is idle, so the
  # following assertions run against a settled provider without racing the timeout.
  defp await_provider_startup(session), do: :sys.get_state(session, @startup_timeout)

  defp start_credential_checker(initial_state) do
    checker =
      {Agent, fn -> initial_state end}
      |> Supervisor.child_spec(id: {:credential_checker, make_ref()})
      |> start_supervised!()

    {checker, fn -> Agent.get(checker, & &1) end}
  end

  defp start_session(opts, initial_credentials_state) do
    {checker, credentials_configured_fn} = start_credential_checker(initial_credentials_state)

    credentials_snapshot_fn = fn ->
      sources =
        if credentials_configured_fn.(),
          do: %{"anthropic" => :env},
          else: %{}

      CredentialSnapshot.new(sources, nil)
    end

    provider_opts =
      Keyword.get(opts, :provider_opts, [])
      |> Keyword.merge(skip_api_key_env: true)
      |> Keyword.put_new(:model_resolver_opts, recovery_model_opts())
      |> Keyword.put_new(:credential_opts, env: %{"ANTHROPIC_API_KEY" => "fixture-anthropic-key"})
      |> Keyword.put_new(:tool_allowlist, [])

    {:ok, session} =
      Session.start_link(
        opts
        |> Keyword.put(:provider_opts, provider_opts)
        |> Keyword.put(:credentials_configured_fn, credentials_configured_fn)
        |> Keyword.put(:credentials_snapshot_fn, credentials_snapshot_fn)
      )

    # `start_link/1` schedules `:start_provider` when credentials are already
    # configured; wait it out here so callers observe a settled session.
    await_provider_startup(session)

    {session, checker}
  end

  defmodule FailingProvider do
    @behaviour MingaAgent.Provider

    @impl MingaAgent.Provider
    def start_link(_opts), do: {:error, {:spawn_failed, "boom"}}

    @impl MingaAgent.Provider
    def send_prompt(_pid, _text), do: :ok

    @impl MingaAgent.Provider
    def abort(_pid, _request_id), do: :ok

    @impl MingaAgent.Provider
    def new_session(_pid), do: :ok

    @impl MingaAgent.Provider
    def get_state(_pid), do: {:ok, %{model: nil}}
  end

  defmodule FlakyStartProvider do
    @behaviour MingaAgent.Provider

    use GenServer

    @impl MingaAgent.Provider
    def start_link(opts) do
      test_pid = Keyword.fetch!(opts, :test_pid)
      tracker = Keyword.fetch!(opts, :tracker)

      attempt =
        Agent.get_and_update(tracker, fn state ->
          attempt = Map.get(state, :attempts, 0) + 1
          failures_remaining = Map.get(state, :failures_remaining, 0)

          next_failures =
            if failures_remaining == :always, do: :always, else: max(failures_remaining - 1, 0)

          next_state = %{state | attempts: attempt, failures_remaining: next_failures}
          {{attempt, failures_remaining}, next_state}
        end)

      send(test_pid, {:flaky_start_attempt, elem(attempt, 0)})

      case attempt do
        {_attempt, :always} ->
          {:error, {:spawn_failed, "boom"}}

        {_attempt, failures_remaining} when failures_remaining > 0 ->
          {:error, {:spawn_failed, "boom"}}

        _attempt ->
          GenServer.start_link(__MODULE__, opts)
      end
    end

    @impl MingaAgent.Provider
    def send_prompt(_pid, _text), do: :ok

    @impl MingaAgent.Provider
    def abort(_pid, _request_id), do: :ok

    @impl MingaAgent.Provider
    def new_session(_pid), do: :ok

    @impl MingaAgent.Provider
    def get_state(_pid), do: {:ok, %{model: nil}}

    @impl GenServer
    def init(opts) do
      test_pid = Keyword.fetch!(opts, :test_pid)
      send(test_pid, {:flaky_provider_started, self()})
      {:ok, %{test_pid: test_pid}}
    end
  end

  defmodule CrashableProvider do
    @behaviour MingaAgent.Provider

    use GenServer

    @impl MingaAgent.Provider
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl MingaAgent.Provider
    def send_prompt(_pid, _text), do: :ok

    @impl MingaAgent.Provider
    def abort(_pid, _request_id), do: :ok

    @impl MingaAgent.Provider
    def new_session(_pid), do: :ok

    @impl MingaAgent.Provider
    def get_state(_pid), do: {:ok, %{model: nil}}

    @impl GenServer
    def init(opts) do
      test_pid = Keyword.fetch!(opts, :test_pid)
      send(test_pid, {:crashable_provider_started, self()})
      {:ok, %{test_pid: test_pid}}
    end
  end

  defmodule PausedAttachmentProvider do
    @behaviour MingaAgent.Provider

    alias MingaAgent.SessionRecoveryTest.FlakyStartProvider

    @impl MingaAgent.Provider
    defdelegate start_link(opts), to: FlakyStartProvider
    @impl MingaAgent.Provider
    defdelegate send_prompt(pid, text), to: FlakyStartProvider
    @impl MingaAgent.Provider
    defdelegate abort(pid, request_id), to: FlakyStartProvider
    @impl MingaAgent.Provider
    defdelegate new_session(pid), to: FlakyStartProvider
    @impl MingaAgent.Provider
    defdelegate get_state(pid), to: FlakyStartProvider

    @impl MingaAgent.Provider
    def working_folder(pid) do
      %{test_pid: test_pid} = :sys.get_state(pid)
      send(test_pid, {:provider_attachment_paused, pid})

      receive do
        {:finish_provider_attachment, ^pid} -> {:unavailable, :not_recorded}
      after
        5_000 -> raise "test did not release the provider attachment"
      end
    end
  end

  defp empty_credential_snapshot do
    CredentialSnapshot.new(%{}, nil)
  end

  defp recovery_model_opts do
    remote_models =
      Enum.filter(LLMDB.models(), fn model ->
        model.provider == :anthropic and
          model.id in ["claude-sonnet-4-20250514", "claude-opus-4-20250514"]
      end)

    [models: remote_models]
  end

  @tag :tmp_dir
  test "a failed detached restore preserves the original provider retry", %{tmp_dir: dir} do
    tracker = start_supervised!({Agent, fn -> %{attempts: 0, failures_remaining: :always} end})

    session =
      start_supervised!(
        {Session,
         provider: FlakyStartProvider,
         provider_opts: [test_pid: self(), tracker: tracker],
         session_store_dir: dir,
         persist?: false,
         provider_restart_backoff_base_ms: 30_000,
         provider_restart_backoff_max_ms: 30_000,
         provider_restart_max_attempts: 3}
      )

    assert_receive {:flaky_start_attempt, 1}
    state = await_provider_startup(session)
    {timer_ref, token} = ProviderLifecycle.retry_timer(state.provider)
    original_id = Session.session_id(session)

    assert :ok =
             SessionStore.save(
               %{
                 id: "failed-detached-restore",
                 model_name: "custom-model",
                 provider_name: "custom",
                 messages: [],
                 continuation: MingaAgent.Session.Continuation.new(),
                 usage: %TurnUsage{}
               },
               dir
             )

    assert {:error, {:provider_model_restore_failed, _reason}} =
             Session.load_session(session, "failed-detached-restore")

    assert_receive {:flaky_start_attempt, 2}
    assert Session.session_id(session) == original_id
    assert is_integer(Process.read_timer(timer_ref))
    Agent.update(tracker, &%{&1 | failures_remaining: 0})
    send(session, {:start_provider, token})
    assert_receive {:flaky_start_attempt, 3}
    assert_receive {:flaky_provider_started, provider}
    await_provider_startup(session)
    assert Session.get_provider(session) == provider
  end

  test "an exact API profile must become available before its route can activate" do
    {session, checker} =
      start_session(
        [provider: Native, provider_opts: [model: AgentConfig.unconfigured_model()]],
        false
      )

    assert Session.get_provider(session) == nil
    assert {:error, :credentials_not_configured} = Session.send_prompt(session, "draft prompt")

    assert {:error, message} =
             Session.set_model(session, "anthropic:claude-sonnet-4-20250514")

    assert message =~ "Credential profile"
    assert Session.get_provider(session) == nil

    Agent.update(checker, fn _configured? -> true end)
    assert :ok = Session.set_model(session, "anthropic:claude-sonnet-4-20250514")
    assert Session.editor_snapshot(session).credential_readiness == :configured
    assert {:ok, selected} = Native.get_state(Session.get_provider(session))
    assert selected.model_selection.credential.provider == "anthropic"
    assert selected.model_selection.credential.source == :env
  end

  test "activation installs an exact route id before starting the provider" do
    snapshot = CredentialSnapshot.new(%{"openai" => :env}, nil)

    model = %{
      id: "startup-model",
      provider: :openai,
      provider_model_id: "startup-model",
      modalities: %{"output" => ["text"]},
      execution: %{
        text: %{
          supported: true,
          family: "openai_responses_compatible",
          wire_protocol: "openai_responses",
          transport: "http",
          provider_model_id: "startup-model",
          base_url: "https://api.openai.example/v1",
          path: "/responses"
        }
      },
      extra: %{"reasoning_options" => ["low", "high"]}
    }

    resolver_opts = [credential_snapshot: snapshot, models: [model]]
    [candidate] = ModelResolver.candidates(resolver_opts)
    selection = candidate.selection
    id = MingaAgent.ModelSelection.id(selection)

    for level <- [nil, "low", "unsupported"] do
      session =
        start_supervised!(
          Supervisor.child_spec(
            {Session,
             provider: Native,
             model_name: id,
             thinking_level: level,
             credentials_snapshot_fn: fn -> snapshot end,
             credentials_configured_fn: fn -> true end,
             provider_opts: [
               model: id,
               skip_api_key_env: true,
               model_resolver_opts: resolver_opts
             ]},
            id: {:activation, level}
          )
        )

      await_provider_startup(session)

      case level do
        "unsupported" ->
          assert Session.get_provider(session) == nil
          assert Session.model_selection(session) == nil

          assert {:resolution, {:incompatible_selection, message}} =
                   Session.editor_snapshot(session).connection.problem

          assert message =~ "unsupported"

        level ->
          assert Session.editor_snapshot(session).credential_readiness == :configured
          assert Session.model_selection(session).route == selection.route

          assert Session.model_selection(session).policy.reasoning.effort ==
                   (level || selection.policy.reasoning.effort)

          assert {:ok, provider_state} = Native.get_state(Session.get_provider(session))
          assert provider_state.model_selection == Session.model_selection(session)

          assert Session.editor_snapshot(session).model_selection ==
                   provider_state.model_selection
      end
    end
  end

  test "an invalid initial model can be corrected with an exact legacy selection" do
    {session, _checker} =
      start_session(
        [provider: Native, provider_opts: [model: "anthropic:missing-model"]],
        true
      )

    assert Session.get_provider(session) == nil
    # set_model/2 starts the provider synchronously in handle_call, so pass a
    # generous timeout rather than racing the default 5s under suite load.
    assert :ok = Session.set_model(session, "claude-opus-4-20250514@anthropic", @startup_timeout)
    assert is_pid(Session.get_provider(session))

    {:ok, provider_state} = Native.get_state(Session.get_provider(session))

    assert provider_state.model_selection.route.execution.provider_model_id ==
             "claude-opus-4-20250514"

    assert provider_state.model_selection.credential.provider == "anthropic"
    assert Session.subagent_context(session).provider_name == "anthropic"
  end

  test "subagent_context uses session provider metadata for native providers" do
    {session, _checker} =
      start_session(
        [provider: Native, provider_opts: [model: "claude-opus-4-20250514@anthropic"]],
        true
      )

    assert is_pid(Session.get_provider(session))
    assert Session.subagent_context(session).provider_name == "anthropic"
  end

  test "set_model/2 rejects non-Native providers before attempting provider start" do
    {_checker, credentials_configured_fn} = start_credential_checker(false)

    {:ok, session} =
      Session.start_link(
        provider: FailingProvider,
        provider_opts: [model: AgentConfig.unconfigured_model(), skip_api_key_env: true],
        credentials_configured_fn: credentials_configured_fn
      )

    assert {:error, message} = Session.set_model(session, "anthropic:claude-sonnet-4-20250514")
    assert message =~ "Native provider"
  end

  test "provider start failures retry with backoff and recover" do
    {:ok, tracker} = Agent.start_link(fn -> %{attempts: 0, failures_remaining: 1} end)

    {:ok, session} =
      Session.start_link(
        provider: FlakyStartProvider,
        provider_opts: [test_pid: self(), tracker: tracker],
        provider_restart_backoff_base_ms: 1,
        provider_restart_backoff_max_ms: 1,
        provider_restart_max_attempts: 3
      )

    on_exit(fn ->
      Process.exit(session, :kill)
      Process.exit(tracker, :kill)
    end)

    assert_receive {:flaky_start_attempt, 1}, 1_000
    assert_receive {:flaky_start_attempt, 2}, 1_000
    assert_receive {:flaky_provider_started, provider}, 1_000
    await_provider_startup(session)
    assert Session.get_provider(session) == provider
    assert Session.status(session) == :idle
  end

  test "composer sends and credential refresh respect backoff and exhaustion, but Retry recovers" do
    tracker = start_supervised!({Agent, fn -> %{attempts: 0, failures_remaining: :always} end})

    session =
      start_supervised!(
        {Session,
         provider: FlakyStartProvider,
         provider_opts: [test_pid: self(), tracker: tracker],
         persist?: false,
         hooks_enabled?: false,
         provider_restart_backoff_base_ms: 30_000,
         provider_restart_backoff_max_ms: 30_000,
         provider_restart_max_attempts: 1}
      )

    assert_receive {:flaky_start_attempt, 1}, 1_000
    waiting = Session.editor_snapshot(session)
    assert waiting.connection.provider_phase == :retrying
    assert waiting.error =~ "Retrying in 30.0s"
    {_timer_ref, token} = ProviderLifecycle.retry_timer(await_provider_startup(session).provider)

    request = Session.request_composer_send(session, :prompt, "ordinary send")
    assert {:reply, {:error, :provider_not_ready}} = :gen_server.wait_response(request, 1_000)
    assert :ok = Session.refresh_credentials(session)
    waiting_after_refresh = Session.editor_snapshot(session)
    assert waiting_after_refresh.connection.provider_phase == :retrying
    assert waiting_after_refresh.error == waiting.error
    refute_received {:flaky_start_attempt, _}

    send(session, {:start_provider, token})
    assert_receive {:flaky_start_attempt, 2}, 1_000
    exhausted = Session.editor_snapshot(session)
    assert exhausted.connection.provider_phase == :terminal_failure
    assert exhausted.error =~ "Automatic restart stopped"

    Agent.update(tracker, &%{&1 | failures_remaining: 0})
    send(session, {:start_provider, token})
    request = Session.request_composer_send(session, :prompt, "ordinary send after exhaustion")
    assert {:reply, {:error, :provider_not_ready}} = :gen_server.wait_response(request, 1_000)
    assert :ok = Session.refresh_credentials(session)
    still_exhausted = Session.editor_snapshot(session)
    assert still_exhausted.connection.provider_phase == :terminal_failure
    assert still_exhausted.error == exhausted.error
    refute_received {:flaky_start_attempt, _}

    assert :ok = Session.retry_connection(session, still_exhausted.connection.target)
    assert_receive {:flaky_start_attempt, 3}, 1_000
    assert_receive {:flaky_provider_started, provider}, 1_000
    assert Session.get_provider(session) == provider
  end

  test "timer-driven startup failures exhaust the budget even outside the healthy window" do
    tracker = start_supervised!({Agent, fn -> %{attempts: 0, failures_remaining: :always} end})

    session =
      start_supervised!(
        {Session,
         provider: FlakyStartProvider,
         provider_opts: [test_pid: self(), tracker: tracker],
         persist?: false,
         hooks_enabled?: false,
         provider_restart_backoff_base_ms: 1,
         provider_restart_backoff_max_ms: 1,
         provider_restart_max_attempts: 2,
         provider_restart_window_ms: 0}
      )

    assert_receive {:flaky_start_attempt, 1}, 1_000
    assert_receive {:flaky_start_attempt, 2}, 1_000
    assert_receive {:flaky_start_attempt, 3}, 1_000
    exhausted = Session.editor_snapshot(session)
    assert exhausted.connection.provider_phase == :terminal_failure
    assert exhausted.error =~ "Automatic restart stopped"
  end

  test "a provider that exits while Session is busy does not regain its retry budget" do
    tracker = start_supervised!({Agent, fn -> %{attempts: 0, failures_remaining: 1} end})
    window_ms = 50

    session =
      start_supervised!(
        {Session,
         provider: PausedAttachmentProvider,
         provider_opts: [test_pid: self(), tracker: tracker],
         subscribers: [{self(), []}],
         persist?: false,
         hooks_enabled?: false,
         provider_restart_backoff_base_ms: 1,
         provider_restart_backoff_max_ms: 1,
         provider_restart_max_attempts: 1,
         provider_restart_window_ms: window_ms}
      )

    assert_receive {:flaky_start_attempt, 1}, 1_000
    assert_receive {:flaky_start_attempt, 2}, 1_000
    assert_receive {:provider_attachment_paused, provider}, 1_000
    monitor_ref = Process.monitor(provider)
    Process.exit(provider, :kill)
    assert_receive {:DOWN, ^monitor_ref, :process, ^provider, :killed}

    # Session is still in the attachment callback. Cross the threshold with the
    # provider already dead, so handling its queued DOWN cannot show liveness.
    timer = :erlang.start_timer(window_ms + 1, self(), :past_health_window)
    assert_receive {:timeout, ^timer, :past_health_window}, 1_000
    send(session, {:finish_provider_attachment, provider})

    assert_snapshot_error(session, "Automatic restart stopped")
    assert Session.editor_snapshot(session).connection.provider_phase == :terminal_failure
    refute_received {:flaky_start_attempt, 3}
  end

  test "a matching health check restores retries only if its provider is still alive" do
    session =
      start_supervised!(
        {Session,
         provider: CrashableProvider,
         provider_opts: [test_pid: self()],
         subscribers: [{self(), []}],
         persist?: false,
         hooks_enabled?: false,
         provider_restart_backoff_base_ms: 1,
         provider_restart_backoff_max_ms: 1,
         provider_restart_max_attempts: 1,
         provider_restart_window_ms: 30_000}
      )

    assert_receive {:crashable_provider_started, first}, 1_000
    assert Session.get_provider(session) == first
    Process.exit(first, :kill)
    assert_receive {:crashable_provider_started, replacement}, 1_000

    timer = ProviderLifecycle.health_timer(await_provider_startup(session).provider)
    assert is_reference(timer)
    send(session, {:timeout, timer, :provider_health})
    assert Session.get_provider(session) == replacement
    Process.exit(replacement, :kill)

    assert_receive {:crashable_provider_started, recovered}, 1_000
    assert Session.get_provider(session) == recovered

    # The health message is ahead of DOWN in the suspended Session's mailbox,
    # but the matching provider has already exited when the check is handled.
    timer = ProviderLifecycle.health_timer(await_provider_startup(session).provider)
    assert is_reference(timer)
    monitor_ref = Process.monitor(recovered)
    :ok = :sys.suspend(session)

    try do
      send(session, {:timeout, timer, :provider_health})
      Process.exit(recovered, :kill)
      assert_receive {:DOWN, ^monitor_ref, :process, ^recovered, :killed}
    after
      :ok = :sys.resume(session)
    end

    assert_snapshot_error(session, "Automatic restart stopped")
    assert Session.editor_snapshot(session).connection.provider_phase == :terminal_failure
  end

  test "a due retry waits for missing credentials and starts on a later refresh" do
    {session, checker} =
      start_session(
        [
          provider: Native,
          provider_opts: [model: "anthropic:claude-sonnet-4-20250514"],
          persist?: false,
          hooks_enabled?: false,
          provider_restart_backoff_base_ms: 30_000,
          provider_restart_backoff_max_ms: 30_000
        ],
        true
      )

    assert :ok = Session.subscribe(session)
    provider = Session.get_provider(session)
    Process.exit(provider, :kill)
    assert_snapshot_error(session, "Retrying in 30.0s")
    {_timer_ref, token} = ProviderLifecycle.retry_timer(await_provider_startup(session).provider)

    Agent.update(checker, fn _ -> false end)
    send(session, {:start_provider, token})
    assert_snapshot_error(session, "is missing, invalid, or was revoked")
    snapshot = Session.editor_snapshot(session)
    assert snapshot.credential_readiness == :unconfigured
    assert snapshot.connection.provider_phase == :stopped
    assert snapshot.error =~ "Credential profile"
    refute snapshot.error =~ "Retrying in"
    assert Session.get_provider(session) == nil

    Agent.update(checker, fn _ -> true end)
    assert :ok = Session.refresh_credentials(session)
    await_provider_startup(session)
    assert is_pid(Session.get_provider(session))
    assert Session.editor_snapshot(session).error == nil
  end

  test "restarting early cancels the installed provider retry timer" do
    {:ok, tracker} = Agent.start_link(fn -> %{attempts: 0, failures_remaining: :always} end)

    {:ok, session} =
      Session.start_link(
        provider: FlakyStartProvider,
        provider_opts: [test_pid: self(), tracker: tracker],
        provider_restart_backoff_base_ms: 30_000,
        provider_restart_backoff_max_ms: 30_000,
        provider_restart_max_attempts: 3
      )

    on_exit(fn ->
      Process.exit(session, :kill)
      Process.exit(tracker, :kill)
    end)

    assert_receive {:flaky_start_attempt, 1}, 1_000
    state = await_provider_startup(session)
    assert {timer_ref, token} = ProviderLifecycle.retry_timer(state.provider)
    assert is_integer(Process.read_timer(timer_ref))

    assert {:error, _reason} = Session.restart_provider(session)

    assert_receive {:flaky_start_attempt, 2}, 1_000
    assert Process.read_timer(timer_ref) == false
    send(session, {:start_provider, token})
    assert Session.editor_snapshot(session).connection.provider_phase == :retrying
    refute_received {:flaky_start_attempt, _}
  end

  test "repeated provider crashes back off and stop after the configured cap" do
    {:ok, session} =
      Session.start_link(
        provider: CrashableProvider,
        provider_opts: [test_pid: self()],
        provider_restart_backoff_base_ms: 1,
        provider_restart_backoff_max_ms: 1,
        provider_restart_max_attempts: 2
      )

    on_exit(fn -> Process.exit(session, :kill) end)

    assert :ok = Session.subscribe(session)

    assert_receive {:crashable_provider_started, provider1}, 1_000
    Process.exit(provider1, :kill)
    assert_receive {:crashable_provider_started, provider2}, 1_000
    Process.exit(provider2, :kill)
    assert_receive {:crashable_provider_started, provider3}, 1_000
    Process.exit(provider3, :kill)

    assert_snapshot_error(session, "Automatic restart stopped")

    state = await_provider_startup(session)
    assert ProviderLifecycle.phase(state.provider) == :terminal_failure
    assert ProviderLifecycle.retry_timer(state.provider) == nil
  end

  test "the running lifecycle owns the provider's only Session monitor" do
    {:ok, session} =
      Session.start_link(
        provider: CrashableProvider,
        provider_opts: [test_pid: self()],
        provider_restart_backoff_base_ms: 30_000,
        provider_restart_backoff_max_ms: 30_000
      )

    on_exit(fn -> Process.exit(session, :kill) end)

    assert_receive {:crashable_provider_started, provider}, 1_000
    state = await_provider_startup(session)
    monitor_ref = ProviderLifecycle.monitor_ref(state.provider)

    assert is_reference(monitor_ref)
    assert ProviderLifecycle.pid(state.provider) == provider
    assert {:monitors, monitors} = Process.info(session, :monitors)
    assert Enum.count(monitors, &(&1 == {:process, provider})) == 1
  end

  test "a provider PID with the wrong monitor reference cannot change provider or subscriber ownership" do
    {:ok, session} =
      Session.start_link(
        provider: CrashableProvider,
        provider_opts: [test_pid: self()],
        provider_restart_backoff_base_ms: 30_000,
        provider_restart_backoff_max_ms: 30_000
      )

    on_exit(fn -> Process.exit(session, :kill) end)

    assert :ok = Session.subscribe(session)
    assert_receive {:crashable_provider_started, provider}, 1_000
    original = await_provider_startup(session).provider
    original_ref = ProviderLifecycle.monitor_ref(original)

    send(session, {:DOWN, make_ref(), :process, provider, :forged})
    assert Session.get_provider(session) == provider

    settled = await_provider_startup(session).provider
    assert ProviderLifecycle.monitor_ref(settled) == original_ref
    assert ProviderLifecycle.retry_attempts(settled) == 0
    assert Session.subscriber_role(session, self()) == :driver
  end

  test "a stale provider notification cannot stop its replacement or spend another retry" do
    {:ok, session} =
      Session.start_link(
        provider: CrashableProvider,
        provider_opts: [test_pid: self()],
        provider_restart_backoff_base_ms: 1,
        provider_restart_backoff_max_ms: 1
      )

    on_exit(fn -> Process.exit(session, :kill) end)

    assert :ok = Session.subscribe(session)
    assert_receive {:crashable_provider_started, old_provider}, 1_000
    old_lifecycle = await_provider_startup(session).provider
    old_ref = ProviderLifecycle.monitor_ref(old_lifecycle)

    Process.exit(old_provider, :kill)
    assert_receive {:crashable_provider_started, replacement}, 1_000
    replacement_lifecycle = await_provider_startup(session).provider
    replacement_ref = ProviderLifecycle.monitor_ref(replacement_lifecycle)

    send(session, {:DOWN, old_ref, :process, old_provider, :late})
    assert Session.get_provider(session) == replacement

    settled = await_provider_startup(session).provider
    assert ProviderLifecycle.monitor_ref(settled) == replacement_ref
    assert ProviderLifecycle.retry_attempts(settled) == 1
    assert Session.subscriber_role(session, self()) == :driver
  end

  for notification_order <- [:exit_first, :down_first] do
    test "linked startup notifications are handled once when #{notification_order}", %{} do
      order = unquote(notification_order)

      {:ok, session} =
        Session.start_link(
          provider: CrashableProvider,
          provider_opts: [test_pid: self()],
          provider_restart_backoff_base_ms: 30_000,
          provider_restart_backoff_max_ms: 30_000
        )

      on_exit(fn -> Process.exit(session, :kill) end)

      assert_receive {:crashable_provider_started, provider}, 1_000
      lifecycle = await_provider_startup(session).provider
      provider_ref = ProviderLifecycle.monitor_ref(lifecycle)
      test_ref = Process.monitor(provider)

      :ok = :sys.suspend(session)
      queue_provider_death_notifications(order, session, provider, test_ref)

      :ok = :sys.resume(session)
      assert Session.get_provider(session) == nil

      state = await_provider_startup(session)
      assert ProviderLifecycle.phase(state.provider) == :retrying
      assert ProviderLifecycle.retry_attempts(state.provider) == 1

      assert {:messages, messages} = Process.info(session, :messages)

      refute Enum.any?(messages, fn
               {:DOWN, ^provider_ref, :process, ^provider, _reason} -> true
               {:EXIT, ^provider, _reason} -> true
               _message -> false
             end)
    end
  end

  defp queue_provider_death_notifications(:exit_first, session, provider, test_ref) do
    send(session, {:EXIT, provider, :startup_crash})
    Process.exit(provider, :kill)
    assert_receive {:DOWN, ^test_ref, :process, ^provider, :killed}
    :ok
  end

  defp queue_provider_death_notifications(:down_first, session, provider, test_ref) do
    Process.exit(provider, :kill)
    assert_receive {:DOWN, ^test_ref, :process, ^provider, :killed}
    send(session, {:EXIT, provider, :startup_crash})
    :ok
  end

  test "restart_provider/1 recovers manually after automatic start retries are exhausted" do
    {:ok, tracker} = Agent.start_link(fn -> %{attempts: 0, failures_remaining: :always} end)

    {:ok, session} =
      Session.start_link(
        provider: FlakyStartProvider,
        provider_opts: [test_pid: self(), tracker: tracker],
        provider_restart_backoff_base_ms: 1,
        provider_restart_backoff_max_ms: 1,
        provider_restart_max_attempts: 1
      )

    on_exit(fn ->
      Process.exit(session, :kill)
      Process.exit(tracker, :kill)
    end)

    assert :ok = Session.subscribe(session)
    assert_receive {:flaky_start_attempt, 1}, 1_000
    assert_receive {:flaky_start_attempt, 2}, 1_000

    assert_snapshot_error(session, "Automatic restart stopped")

    Agent.update(tracker, &%{&1 | failures_remaining: 0})

    assert :ok = Session.restart_provider(session)
    assert_receive {:flaky_start_attempt, 3}, 1_000
    assert_receive {:flaky_provider_started, provider}, 1_000
    assert Session.get_provider(session) == provider
    assert Session.status(session) == :idle
  end

  test "custom providers still start when the top-level model name is unknown" do
    {session, _checker} =
      start_session(
        [provider: StubProvider, provider_opts: [model: AgentConfig.unconfigured_model()]],
        false
      )

    assert is_pid(Session.get_provider(session))
  end

  test "subscribe/2 sends the current credentials status to new subscribers" do
    {unconfigured_session, _checker} =
      start_session(
        [provider: Native, provider_opts: [model: AgentConfig.unconfigured_model()]],
        false
      )

    assert :ok = Session.subscribe(unconfigured_session, self())
    assert_receive {:agent_event, ^unconfigured_session, {:credentials_status, :unconfigured}}

    {configured_session, _checker} =
      start_session(
        [provider: Native, provider_opts: [model: "anthropic:claude-sonnet-4-20250514"]],
        true
      )

    assert :ok = Session.subscribe(configured_session, self())
    assert_receive {:agent_event, ^configured_session, {:credentials_status, :configured}}
  end

  @tag :tmp_dir
  test "validated remote restore starts a detached native provider", %{tmp_dir: dir} do
    ready_snapshot =
      CredentialSnapshot.new(%{"anthropic" => :env}, nil)

    resolver_opts =
      recovery_model_opts()
      |> Keyword.put(:credential_snapshot, ready_snapshot)

    assert {:ok, selection} =
             ModelResolver.resolve("anthropic:claude-sonnet-4-20250514", resolver_opts)

    assert :ok =
             SessionStore.save(
               %{
                 id: "remote-restore",
                 timestamp: "2026-09-16T00:00:00Z",
                 model_name: MingaAgent.ModelSelection.id(selection),
                 provider_name: "anthropic",
                 model_selection: selection,
                 messages: [{:system, "Remote restored", :info}],
                 continuation: MingaAgent.Session.Continuation.new(),
                 usage: %TurnUsage{}
               },
               dir
             )

    snapshot =
      {Agent, fn -> empty_credential_snapshot() end}
      |> Supervisor.child_spec(id: {:restore_snapshot, make_ref()})
      |> start_supervised!()

    session =
      start_supervised!(
        {Session,
         provider: Native,
         provider_opts: [
           model: "anthropic:claude-sonnet-4-20250514",
           skip_api_key_env: true,
           model_resolver_opts: recovery_model_opts()
         ],
         session_store_dir: dir,
         persist?: false,
         credentials_snapshot_fn: fn -> Agent.get(snapshot, & &1) end}
      )

    :sys.get_state(session)
    assert Session.get_provider(session) == nil
    Agent.update(snapshot, fn _old -> ready_snapshot end)

    assert :ok = Session.load_session(session, "remote-restore")
    assert is_pid(Session.get_provider(session))
    assert Session.model_selection(session) == selection
    assert Session.editor_snapshot(session).credential_readiness == :configured
  end

  defp ambiguous_sonnet_catalog do
    models =
      Enum.filter(LLMDB.models(), fn model ->
        model.provider in [:anthropic, :helicone] and
          "claude-sonnet-4" in ([model.id, model.provider_model_id] ++
                                  List.wrap(Map.get(model, :aliases)))
      end)

    [models: models]
  end

  defp save_unresolvable_record(dir, id, model_name) do
    assert :ok =
             SessionStore.save(
               %{
                 id: id,
                 timestamp: "2026-09-16T00:00:00Z",
                 model_name: model_name,
                 provider_name: "native",
                 messages: [{:user, "saved question"}, {:assistant, "saved answer"}],
                 continuation: MingaAgent.Session.Continuation.new(),
                 usage: %TurnUsage{}
               },
               dir
             )
  end

  # The editor starts a model-less session with an empty provider name.
  defp start_model_less_session(dir) do
    start_session(
      [
        provider: Native,
        persist?: true,
        session_store_dir: dir,
        provider_opts: [
          model: AgentConfig.unconfigured_model(),
          provider: "",
          model_resolver_opts: ambiguous_sonnet_catalog()
        ]
      ],
      false
    )
  end

  @tag :tmp_dir
  test "replacing a fresh session without a model saves it validly before restore", %{
    tmp_dir: dir
  } do
    {session, _checker} = start_model_less_session(dir)
    fresh_id = Session.session_id(session)
    save_unresolvable_record(dir, "saved-history", "claude-sonnet-4")

    assert :ok = Session.load_session(session, "saved-history")
    assert Session.session_id(session) == "saved-history"
    assert {:ok, fresh} = SessionStore.load(fresh_id, dir)
    assert fresh.model_name == AgentConfig.unconfigured_model()
    assert fresh.provider_name == "unknown"
  end

  @tag :tmp_dir
  test "a saved session whose route is ambiguous or lacks a credential opens as unavailable", %{
    tmp_dir: dir
  } do
    for {model_name, expected} <- [
          {"claude-sonnet-4", "ambiguous"},
          {"anthropic:claude-sonnet-4-20250514", "Credential profile"}
        ] do
      {session, checker} = start_model_less_session(dir)
      id = "saved-" <> Base.url_encode64(model_name, padding: false)
      save_unresolvable_record(dir, id, model_name)

      assert :ok = Session.load_session(session, id)
      assert Session.session_id(session) == id
      # No provider attached, so no onboarding notice or SessionStart work joins the history.
      assert Session.messages(session) == [
               {:user, "saved question"},
               {:assistant, "saved answer"}
             ]

      assert Session.model_selection(session) == nil
      assert Session.get_provider(session) == nil

      snapshot = Session.editor_snapshot(session)
      assert snapshot.credential_readiness == :unconfigured
      assert {:resolution, reason} = snapshot.connection.problem
      assert ModelResolver.message(reason) =~ expected
      assert {:error, :credentials_not_configured} = Session.send_prompt(session, "next")

      # The stored model intent stays on the session, so the remedy is to choose a route.
      assert Session.metadata(session).model_name == model_name

      Agent.update(checker, fn _configured? -> true end)

      assert :ok =
               Session.set_model(session, "anthropic:claude-sonnet-4-20250514", @startup_timeout)

      assert Session.editor_snapshot(session).connection.problem == nil
      assert Session.editor_snapshot(session).credential_readiness == :configured
      assert {:user, "saved question"} in Session.messages(session)
    end
  end

  @tag :tmp_dir
  test "a configured session that opens an ambiguous saved route refuses prompts until a route is chosen",
       %{tmp_dir: dir} do
    {session, _checker} =
      start_session(
        [
          provider: Native,
          persist?: true,
          session_store_dir: dir,
          provider_opts: [
            model: "anthropic:claude-sonnet-4-20250514",
            model_resolver_opts: ambiguous_sonnet_catalog()
          ]
        ],
        true
      )

    assert %MingaAgent.ModelSelection{} = Session.model_selection(session)
    save_unresolvable_record(dir, "ambiguous-history", "claude-sonnet-4")

    previous_provider = Session.get_provider(session)
    assert is_pid(previous_provider)
    provider_ref = Process.monitor(previous_provider)

    assert :ok = Session.load_session(session, "ambiguous-history")
    assert Session.messages(session) == [{:user, "saved question"}, {:assistant, "saved answer"}]
    assert Session.model_selection(session) == nil
    assert {:resolution, reason} = Session.editor_snapshot(session).connection.problem
    assert ModelResolver.message(reason) =~ "ambiguous"

    # The previous route's provider stops, so nothing can run the restored history on it.
    assert_receive {:DOWN, ^provider_ref, :process, ^previous_provider, _reason}
    assert Session.get_provider(session) == nil
    assert {:error, "No active provider"} = Session.compact(session)
    assert {:error, :credentials_not_configured} = Session.send_prompt(session, "next")
  end

  @tag :tmp_dir
  test "replacing an unavailable restored session saves its stored route and intent unchanged",
       %{tmp_dir: dir} do
    model = %{
      id: "reasoning-model",
      provider: :openai,
      provider_model_id: "reasoning-model",
      modalities: %{"output" => ["text"]},
      execution: %{
        text: %{
          supported: true,
          family: "openai_responses_compatible",
          wire_protocol: "openai_responses",
          transport: "http",
          provider_model_id: "reasoning-model",
          base_url: "https://api.openai.example/v1",
          path: "/responses"
        }
      },
      extra: %{"reasoning_options" => ["low", "high"]}
    }

    resolver_opts = [
      credential_snapshot: CredentialSnapshot.new(%{"openai" => :env}, nil),
      models: [model]
    ]

    {:ok, selection} = ModelResolver.resolve("openai:reasoning-model", resolver_opts)
    effort = Enum.find(["low", "high"], &(&1 != selection.policy.reasoning.effort))
    {:ok, selection} = MingaAgent.ModelSelection.with_reasoning(selection, effort)
    intent = %{"model" => "openai:reasoning-model", "reasoning" => effort}

    assert :ok =
             SessionStore.save(
               %{
                 id: "exact-route",
                 timestamp: "2026-09-16T00:00:00Z",
                 model_name: MingaAgent.ModelSelection.id(selection),
                 provider_name: "openai",
                 model_selection: selection,
                 selection_intent: intent,
                 messages: [{:user, "saved question"}],
                 continuation: MingaAgent.Session.Continuation.new(),
                 usage: %TurnUsage{}
               },
               dir
             )

    assert {:ok, original} = SessionStore.load("exact-route", dir)
    save_unresolvable_record(dir, "next-history", "claude-sonnet-4")

    {session, _checker} = start_model_less_session(dir)
    assert :ok = Session.load_session(session, "exact-route")
    assert {:resolution, _reason} = Session.editor_snapshot(session).connection.problem

    assert :ok = Session.load_session(session, "next-history")
    assert {:ok, resaved} = SessionStore.load("exact-route", dir)
    assert resaved.model_selection == original.model_selection
    assert resaved.model_selection.policy.reasoning.effort == effort
    assert resaved.selection_intent == intent
  end

  test "legacy provider options select the exact model and profile when top-level intent is absent or unconfigured" do
    for top_level_intent <- [nil, AgentConfig.unconfigured_model()] do
      opts = [
        provider: Native,
        provider_opts: [model: "anthropic:claude-sonnet-4-20250514"]
      ]

      opts =
        case top_level_intent do
          nil -> opts
          intent -> Keyword.put(opts, :model_name, intent)
        end

      {session, _checker} = start_session(opts, true)
      {:ok, provider_state} = Native.get_state(Session.get_provider(session))
      selection = provider_state.model_selection
      assert selection.route.execution.provider_model_id == "claude-sonnet-4-20250514"
      assert selection.credential.provider == "anthropic"
      assert selection.credential.source == :env
      assert Session.metadata(session).provider_name == "anthropic"
    end
  end

  # Checks the snapshot first, so an error set before the caller subscribed still counts, then re-checks after every
  # event the session broadcasts. The caller has subscribed, so any later change to the error arrives as an event.
  defp assert_snapshot_error(session, expected_text) do
    snapshot = Session.editor_snapshot(session)

    if is_binary(snapshot.error) and String.contains?(snapshot.error, expected_text) do
      :ok
    else
      receive do
        {:agent_event, ^session, _event} -> assert_snapshot_error(session, expected_text)
      after
        1_000 ->
          flunk(
            "session never reported #{inspect(expected_text)}; last error: #{inspect(snapshot.error)}"
          )
      end
    end
  end
end
