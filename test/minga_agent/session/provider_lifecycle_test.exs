defmodule MingaAgent.Session.ProviderLifecycleTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.CodeLease
  alias MingaAgent.Session.ProviderLifecycle

  test "normal lifecycle keeps provider identity, monitor, lease, and retry state together" do
    lease = lease()
    monitor_ref = make_ref()
    lifecycle = lifecycle(lease: lease)

    assert {:start, starting} = ProviderLifecycle.start(lifecycle)
    assert {:ok, running} = ProviderLifecycle.attach(starting, self(), monitor_ref, 0)

    assert ProviderLifecycle.phase(running) == :running
    assert ProviderLifecycle.pid(running) == self()
    assert ProviderLifecycle.monitor_ref(running) == monitor_ref
    assert ProviderLifecycle.lease(running) == lease

    replaced =
      ProviderLifecycle.replace(
        running,
        "openai:gpt-5",
        "openai",
        model: "openai:gpt-5",
        provider: "openai"
      )

    assert ProviderLifecycle.pid(replaced) == self()
    assert ProviderLifecycle.monitor_ref(replaced) == monitor_ref
    assert ProviderLifecycle.lease(replaced) == lease
    assert replaced.model_name == "openai:gpt-5"
    assert replaced.provider_name == "openai"
    assert replaced.opts[:model] == "openai:gpt-5"

    assert {:stop_provider, stopped, pid, ^monitor_ref, ^lease} =
             ProviderLifecycle.stop(replaced)

    assert pid == self()
    assert_stopped(stopped)
  end

  test "ordinary startup is allowed only when stopped" do
    phases = lifecycle_phases()
    assert {:start, starting} = ProviderLifecycle.start(phases.stopped)
    assert ProviderLifecycle.phase(starting) == :starting

    for {_name, lifecycle} <- Map.delete(phases, :stopped) do
      assert :unchanged = ProviderLifecycle.start(lifecycle)
    end
  end

  test "lease installation and provider attachment accept only the starting phase" do
    phases = lifecycle_phases()
    lease = lease()

    assert {:ok, leased} = ProviderLifecycle.install_lease(phases.starting, lease)
    assert ProviderLifecycle.lease(leased) == lease

    monitor_ref = make_ref()
    assert {:ok, running} = ProviderLifecycle.attach(leased, self(), monitor_ref, 0)
    assert ProviderLifecycle.monitor_ref(running) == monitor_ref

    for {_name, lifecycle} <- Map.drop(phases, [:starting]) do
      assert {:invalid_phase, ^lifecycle} = ProviderLifecycle.install_lease(lifecycle, lease)

      assert {:invalid_phase, ^lifecycle} =
               ProviderLifecycle.attach(lifecycle, self(), make_ref(), 0)
    end
  end

  test "failure accepts startup and running phases and rejects every detached phase" do
    phases = lifecycle_phases()

    for name <- [:starting, :running] do
      lifecycle = Map.fetch!(phases, name)
      expected_lease = ProviderLifecycle.lease(lifecycle)

      assert {:failed, failed, ^expected_lease} = ProviderLifecycle.failure(lifecycle, :crashed)
      assert ProviderLifecycle.phase(failed) == :stopped
      assert ProviderLifecycle.failure_reason(failed) == :crashed
      assert ProviderLifecycle.lease(failed) == nil
    end

    for name <- [:stopped, :retrying, :terminal_failure] do
      lifecycle = Map.fetch!(phases, name)
      assert {:invalid_phase, ^lifecycle} = ProviderLifecycle.failure(lifecycle, :crashed)
    end
  end

  test "repeated startup failures exhaust retries even beyond the healthy window" do
    phases = lifecycle_phases()
    stopped = failed_starting(phases.starting, :first)

    assert {:retry, first_retry, 10} = ProviderLifecycle.retry(stopped, :first, 1_000)
    assert ProviderLifecycle.retry_attempts(first_retry) == 1

    starting_again = retry_due(first_retry)
    stopped_again = failed_starting(starting_again, :second)
    assert {:retry, second_retry, 20} = ProviderLifecycle.retry(stopped_again, :second, 2_500)
    assert ProviderLifecycle.retry_attempts(second_retry) == 2

    starting_last = retry_due(second_retry)
    stopped_last = failed_starting(starting_last, :permanent)

    assert {:terminal_failure, terminal} =
             ProviderLifecycle.retry(stopped_last, :permanent, 4_000)

    assert ProviderLifecycle.terminal_failure?(terminal)
    assert ProviderLifecycle.failure_reason(terminal) == :permanent

    for name <- [:starting, :running, :retrying, :terminal_failure] do
      lifecycle = Map.fetch!(phases, name)
      assert {:invalid_phase, ^lifecycle} = ProviderLifecycle.retry(lifecycle, :failure, 1_000)
    end
  end

  test "only a sustained attachment restores the budget and base delay" do
    {:start, starting} = ProviderLifecycle.start(lifecycle())
    stopped = failed_starting(starting, :first)
    assert {:retry, first_retry, 10} = ProviderLifecycle.retry(stopped, :first, 0)

    starting = retry_due(first_retry)
    {:ok, running} = ProviderLifecycle.attach(starting, self(), make_ref(), 10_000)
    {:failed, crashed, nil} = ProviderLifecycle.failure(running, :crashed)

    assert {:retry, continued, 20} = ProviderLifecycle.retry(crashed, :crashed, 11_000)
    assert ProviderLifecycle.retry_attempts(continued) == 2

    assert {:retry, reset, 10} = ProviderLifecycle.retry(crashed, :crashed, 11_001)
    assert ProviderLifecycle.retry_attempts(reset) == 1
  end

  test "capped backoff handles an attempt index beyond the floating point exponent range" do
    lifecycle = lifecycle(restart: [base_delay_ms: 5, max_delay_ms: 7, max_attempts: 1_025])
    {:start, starting} = ProviderLifecycle.start(lifecycle)
    stopped = failed_starting(starting, :failure)
    assert {:retry, first_retry, 5} = ProviderLifecycle.retry(stopped, :failure, 0)

    stopped =
      Enum.reduce(2..1_025, first_retry, fn now_ms, waiting ->
        stopped = waiting |> retry_due() |> failed_starting(:failure)
        assert {:retry, next_retry, 7} = ProviderLifecycle.retry(stopped, :failure, now_ms)
        next_retry
      end)
      |> retry_due()
      |> failed_starting(:failure)

    assert {:terminal_failure, terminal} = ProviderLifecycle.retry(stopped, :failure, 1_026)
    assert ProviderLifecycle.retry_attempts(terminal) == 1_025
  end

  test "retry timer installation and token consumption reject invalid and stale inputs" do
    phases = lifecycle_phases()
    timer_ref = make_ref()
    token = make_ref()

    assert {:ok, waiting} =
             ProviderLifecycle.install_retry_timer(phases.retrying, timer_ref, token)

    assert {:stale, ^waiting} = ProviderLifecycle.retry_due(waiting, make_ref())
    assert {:ready, ready} = ProviderLifecycle.retry_due(waiting, token)
    assert ProviderLifecycle.retry_timer(ready) == nil
    assert {:stale, ^ready} = ProviderLifecycle.retry_due(ready, token)
    assert {:start, starting} = ProviderLifecycle.start(ready)
    assert ProviderLifecycle.phase(starting) == :starting

    for {_name, lifecycle} <- Map.drop(phases, [:retrying]) do
      assert {:invalid_phase, ^lifecycle} =
               ProviderLifecycle.install_retry_timer(lifecycle, make_ref(), make_ref())

      assert {:stale, ^lifecycle} = ProviderLifecycle.retry_due(lifecycle, make_ref())
    end
  end

  test "retry reset is exhaustive, preserves a running attachment, and exposes timer cancellation" do
    phases = lifecycle_phases()
    running = phases.running

    assert {:reset, reset_running, nil} = ProviderLifecycle.reset_retry(running)
    assert ProviderLifecycle.pid(reset_running) == ProviderLifecycle.pid(running)
    assert ProviderLifecycle.monitor_ref(reset_running) == ProviderLifecycle.monitor_ref(running)
    assert ProviderLifecycle.lease(reset_running) == ProviderLifecycle.lease(running)

    assert {:reset, reset_retrying, retry_timer} = ProviderLifecycle.reset_retry(phases.retrying)
    assert retry_timer == ProviderLifecycle.retry_timer(phases.retrying)
    assert_stopped(reset_retrying)

    for name <- [:stopped, :starting, :terminal_failure] do
      lifecycle = Map.fetch!(phases, name)
      expected_lease = ProviderLifecycle.lease(lifecycle)

      assert {:reset, reset, nil} = ProviderLifecycle.reset_retry(lifecycle)
      assert ProviderLifecycle.phase(reset) == :stopped
      assert ProviderLifecycle.lease(reset) == expected_lease
      assert ProviderLifecycle.retry_attempts(reset) == 0
      assert ProviderLifecycle.failure_reason(reset) == nil
    end
  end

  test "replace and stop are exhaustive across every phase" do
    for {name, lifecycle} <- lifecycle_phases() do
      replaced =
        ProviderLifecycle.replace(lifecycle, "new-model", "new-provider", model: "new-model")

      assert ProviderLifecycle.phase(replaced) == ProviderLifecycle.phase(lifecycle)
      assert replaced.model_name == "new-model"
      assert replaced.provider_name == "new-provider"

      case {name, ProviderLifecycle.stop(lifecycle)} do
        {:running, {:stop_provider, stopped, pid, monitor_ref, lease}} ->
          assert pid == ProviderLifecycle.pid(lifecycle)
          assert monitor_ref == ProviderLifecycle.monitor_ref(lifecycle)
          assert lease == ProviderLifecycle.lease(lifecycle)
          assert_stopped(stopped)

        {_detached, {:stop_detached, stopped, lease, retry_timer}} ->
          assert lease == ProviderLifecycle.lease(lifecycle)
          assert retry_timer == ProviderLifecycle.retry_timer(lifecycle)
          assert_stopped(stopped)
      end
    end
  end

  defp lifecycle(overrides \\ []) do
    [
      module: Minga.Test.StubProvider,
      id: "test",
      source: :config,
      provider_opts: [model: "anthropic:test"],
      model_name: "anthropic:test",
      provider_name: "anthropic",
      restart: [
        base_delay_ms: 10,
        max_delay_ms: 100,
        max_attempts: 2,
        window_ms: 1_000
      ]
    ]
    |> Keyword.merge(overrides)
    |> ProviderLifecycle.new()
  end

  defp lifecycle_phases do
    initial = lifecycle(lease: lease())
    {:start, starting} = ProviderLifecycle.start(initial)
    {:ok, running} = ProviderLifecycle.attach(starting, self(), make_ref(), 0)
    stopped = failed_starting(starting, :failure)
    {:retry, retrying, _delay_ms} = ProviderLifecycle.retry(stopped, :failure, 1_000)
    {:ok, retrying} = ProviderLifecycle.install_retry_timer(retrying, make_ref(), make_ref())

    starting_again = retry_due(retrying)
    stopped_again = failed_starting(starting_again, :failure)
    {:retry, retrying_again, _delay_ms} = ProviderLifecycle.retry(stopped_again, :failure, 1_001)
    starting_last = retry_due(retrying_again)
    stopped_last = failed_starting(starting_last, :failure)
    {:terminal_failure, terminal} = ProviderLifecycle.retry(stopped_last, :failure, 1_002)

    %{
      stopped: initial,
      starting: starting,
      running: running,
      retrying: retrying,
      terminal_failure: terminal
    }
  end

  defp retry_due(retrying) do
    timer_ref = make_ref()
    token = make_ref()
    {:ok, waiting} = ProviderLifecycle.install_retry_timer(retrying, timer_ref, token)
    {:ready, ready} = ProviderLifecycle.retry_due(waiting, token)
    {:start, starting} = ProviderLifecycle.start(ready)
    starting
  end

  defp failed_starting(starting, reason) do
    {:failed, stopped, _lease} = ProviderLifecycle.failure(starting, reason)
    stopped
  end

  defp assert_stopped(lifecycle) do
    assert ProviderLifecycle.phase(lifecycle) == :stopped
    assert ProviderLifecycle.pid(lifecycle) == nil
    assert ProviderLifecycle.monitor_ref(lifecycle) == nil
    assert ProviderLifecycle.lease(lifecycle) == nil
    assert ProviderLifecycle.retry_attempts(lifecycle) == 0
    assert ProviderLifecycle.retry_timer(lifecycle) == nil
    assert ProviderLifecycle.failure_reason(lifecycle) == nil
  end

  defp lease do
    %CodeLease{
      id: make_ref(),
      server: self(),
      source: :config,
      module: Minga.Test.StubProvider,
      owner: self(),
      reason: :provider,
      started_at: 0
    }
  end
end
