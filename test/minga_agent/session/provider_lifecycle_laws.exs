defmodule MingaAgent.ProviderLifecycleLaws do
  # Lynx invokes Lake in an external process to check the laws.
  use ExUnit.Case, async: false
  use Lynx.Case
  @moduletag timeout: 120_000

  alias MingaAgent.Session.ProviderLifecycle

  laws "provider startup authority and failure budget" do
    # All constructor inputs below include the required keys.
    cutoff(&KeyError.exception/1)

    law(ordinary_start_cannot_skip_backoff(),
      expects: start_while_retrying() === :unchanged,
      proof: ~LEAN"rfl"
    )

    law(only_explicit_reset_reopens_exhaustion(),
      expects: start_after_exhaustion() === {:unchanged, :starting},
      proof: ~LEAN"rfl"
    )

    law(late_startup_failure_still_exhausts(timer_ref, token),
      requires: is_reference(timer_ref) and is_reference(token),
      expects: retry_after_late_failure(timer_ref, token) === {:terminal_failure, 1},
      proof: ~LEAN"""
      cases timer_ref <;> cases token <;>
        simp_all [«late_startup_failure_still_exhausts:requires/2»,
          Erlang.erlang.«is_reference/1», Lynx.Except.andAlso]
      rename_i _timer_id token_id
      cbv
      cases token_id with
      | nil => rfl
      | cons _ tail =>
        have same_tail : tail.beq tail = true := by
          change (tail == tail) = true
          simp
        simp [same_tail] <;> rfl
      """
    )
  end

  defp start_while_retrying do
    {:retry, waiting, _delay_ms} = retry_startup_failure(new(1), 0)
    ProviderLifecycle.start(waiting)
  end

  defp start_after_exhaustion do
    {:terminal_failure, terminal} = retry_startup_failure(new(0), 0)
    ordinary = ProviderLifecycle.start(terminal)
    {:reset, reset, nil} = ProviderLifecycle.reset_retry(terminal)
    {:start, starting} = ProviderLifecycle.start(reset)
    {ordinary, ProviderLifecycle.phase(starting)}
  end

  defp retry_after_late_failure(timer_ref, token) do
    {:retry, waiting, _delay_ms} = retry_startup_failure(new(1), -60_000)
    {:ok, waiting} = ProviderLifecycle.install_retry_timer(waiting, timer_ref, token)
    {:ready, ready} = ProviderLifecycle.retry_due(waiting, token)
    {:terminal_failure, terminal} = retry_startup_failure(ready, 1)
    {ProviderLifecycle.phase(terminal), ProviderLifecycle.retry_attempts(terminal)}
  end

  defp retry_startup_failure(lifecycle, now_ms) do
    {:start, starting} = ProviderLifecycle.start(lifecycle)
    {:failed, stopped, nil} = ProviderLifecycle.failure(starting, :startup_failed)
    ProviderLifecycle.retry(stopped, :startup_failed, now_ms)
  end

  defp new(attempts) do
    ProviderLifecycle.new(
      module: Minga.Test.StubProvider,
      id: "test",
      source: :config,
      provider_opts: [],
      model_name: "test",
      provider_name: "test",
      restart: [max_attempts: attempts]
    )
  end
end
