defmodule MingaAgent.Session.ProviderLifecycle do
  @moduledoc """
  Owns provider identity, configuration, process attachment, and retry state for one agent session.

  Transitions are pure. `MingaAgent.Session` remains responsible for provider calls, process monitoring, timers, and code lease effects.
  """

  alias Minga.Extension.CodeLease

  @default_base_delay_ms 2_000
  @default_max_delay_ms 30_000
  @default_max_attempts 5
  @default_window_ms 60_000

  @typedoc "Provider restart policy; the window is how long an attached provider must stay up to restore the retry budget."
  @type restart_policy :: %{
          base_delay_ms: pos_integer(),
          max_attempts: non_neg_integer(),
          max_delay_ms: pos_integer(),
          window_ms: non_neg_integer()
        }

  @typedoc "Provider retry history retained across process replacements."
  @type retry_state :: %{
          attempts: non_neg_integer(),
          last_delay_ms: pos_integer() | nil,
          health_timer: reference() | nil,
          failure_reason: term()
        }

  @typedoc "Retry timer identity installed by the Session process."
  @type retry_timer :: {timer_ref :: reference(), token :: reference()}

  @typedoc "Current provider lifecycle phase with phase-specific state."
  @type phase ::
          {:stopped, CodeLease.t() | nil, retry_state()}
          | {:starting, CodeLease.t() | nil, retry_state()}
          | {:running, pid(), reference(), CodeLease.t() | nil, retry_state()}
          | {:retrying, retry_state(), retry_timer() | nil}
          | {:terminal_failure, retry_state()}

  @typedoc "Provider lifecycle state owned by a session."
  @type t :: %__MODULE__{
          module: module(),
          id: String.t(),
          source: Minga.Extension.ContributionCleanup.contribution_source(),
          opts: keyword(),
          model_name: String.t(),
          provider_name: String.t(),
          restart_policy: restart_policy(),
          phase: phase()
        }

  @enforce_keys [
    :module,
    :id,
    :source,
    :opts,
    :model_name,
    :provider_name,
    :restart_policy,
    :phase
  ]
  defstruct [
    :module,
    :id,
    :source,
    :model_name,
    :provider_name,
    :phase,
    opts: [],
    restart_policy: %{}
  ]

  @doc "Builds the initial lifecycle value from resolved provider configuration."
  @spec new(keyword()) :: t()
  def new(opts) when is_list(opts) do
    %__MODULE__{
      module: Keyword.fetch!(opts, :module),
      id: Keyword.fetch!(opts, :id),
      source: Keyword.fetch!(opts, :source),
      opts: Keyword.fetch!(opts, :provider_opts),
      model_name: Keyword.fetch!(opts, :model_name),
      provider_name: Keyword.fetch!(opts, :provider_name),
      restart_policy: restart_policy(Keyword.get(opts, :restart, [])),
      phase: {:stopped, Keyword.get(opts, :lease), initial_retry_state()}
    }
  end

  @doc "Returns true in guards when no provider process is attached."
  defguard is_detached(lifecycle)
           when is_struct(lifecycle, __MODULE__) and elem(lifecycle.phase, 0) != :running

  @doc "Returns the active provider process, or nil when no provider is attached."
  @spec pid(t()) :: pid() | nil
  def pid(%__MODULE__{phase: {:running, pid, _monitor_ref, _lease, _retry}}), do: pid
  def pid(%__MODULE__{}), do: nil

  @doc "Returns the active provider monitor reference, or nil when no provider is attached."
  @spec monitor_ref(t()) :: reference() | nil
  def monitor_ref(%__MODULE__{phase: {:running, _pid, monitor_ref, _lease, _retry}}),
    do: monitor_ref

  def monitor_ref(%__MODULE__{}), do: nil

  @doc "Returns the active provider code lease, or nil when no provider is attached."
  @spec lease(t()) :: CodeLease.t() | nil
  def lease(%__MODULE__{phase: {:running, _pid, _monitor_ref, lease, _retry}}), do: lease
  def lease(%__MODULE__{phase: {:stopped, lease, _retry}}), do: lease
  def lease(%__MODULE__{phase: {:starting, lease, _retry}}), do: lease
  def lease(%__MODULE__{}), do: nil

  @doc "Returns the installed retry timer identity, if a retry is scheduled."
  @spec retry_timer(t()) :: retry_timer() | nil
  def retry_timer(%__MODULE__{phase: {:retrying, _retry, timer}}), do: timer
  def retry_timer(%__MODULE__{}), do: nil

  @doc "Returns the number of retries spent in the current failure sequence."
  @spec retry_attempts(t()) :: non_neg_integer()
  def retry_attempts(%__MODULE__{} = lifecycle), do: retry_state(lifecycle).attempts

  @doc "Returns the current lifecycle phase name."
  @spec phase(t()) :: :stopped | :starting | :running | :retrying | :terminal_failure
  def phase(%__MODULE__{phase: {phase, _retry}}), do: phase
  def phase(%__MODULE__{phase: {phase, _retry, _timer}}), do: phase
  def phase(%__MODULE__{phase: {phase, _pid, _monitor_ref, _lease, _retry}}), do: phase

  @doc "Returns the most recent provider failure reason."
  @spec failure_reason(t()) :: term()
  def failure_reason(%__MODULE__{} = lifecycle), do: retry_state(lifecycle).failure_reason

  @doc "Begins startup when no provider is attached and no retry decision is outstanding."
  @spec start(t()) :: {:start, t()} | :unchanged
  def start(%__MODULE__{phase: {:stopped, lease, retry}} = lifecycle),
    do: {:start, %{lifecycle | phase: {:starting, lease, retry}}}

  def start(%__MODULE__{}), do: :unchanged

  @doc "Installs a source-code lease acquired while provider startup is in progress."
  @spec install_lease(t(), CodeLease.t()) :: {:ok, t()} | {:invalid_phase, t()}
  def install_lease(
        %__MODULE__{phase: {:starting, _lease, retry}} = lifecycle,
        %CodeLease{} = lease
      ) do
    {:ok, %{lifecycle | phase: {:starting, lease, retry}}}
  end

  def install_lease(%__MODULE__{} = lifecycle, %CodeLease{}), do: {:invalid_phase, lifecycle}

  @doc "Attaches a started provider process and its Session-owned monitor."
  @spec attach(t(), pid(), reference()) :: {:ok, t()} | {:invalid_phase, t()}
  def attach(
        %__MODULE__{phase: {:starting, lease, current_retry}} = lifecycle,
        pid,
        monitor_ref
      )
      when is_pid(pid) and is_reference(monitor_ref) do
    retry = %{current_retry | failure_reason: nil}
    {:ok, %{lifecycle | phase: {:running, pid, monitor_ref, lease, retry}}}
  end

  def attach(%__MODULE__{} = lifecycle, pid, monitor_ref)
      when is_pid(pid) and is_reference(monitor_ref),
      do: {:invalid_phase, lifecycle}

  @doc "Records startup or attached-provider failure and returns its lease for ordered release."
  @spec failure(t(), term()) :: {:failed, t(), CodeLease.t() | nil} | {:invalid_phase, t()}
  def failure(%__MODULE__{phase: {:starting, lease, current_retry}} = lifecycle, reason) do
    retry = %{current_retry | failure_reason: reason}
    next = %{lifecycle | phase: {:stopped, nil, retry}}
    {:failed, next, lease}
  end

  def failure(
        %__MODULE__{phase: {:running, _pid, _monitor_ref, lease, current_retry}} = lifecycle,
        reason
      ) do
    retry = %{current_retry | failure_reason: reason, health_timer: nil}
    next = %{lifecycle | phase: {:stopped, nil, retry}}
    {:failed, next, lease}
  end

  def failure(%__MODULE__{} = lifecycle, _reason), do: {:invalid_phase, lifecycle}

  @doc "Plans the next retry without replenishing budget during downtime."
  @spec retry(t()) ::
          {:retry, t(), pos_integer()} | {:terminal_failure, t()} | {:invalid_phase, t()}
  def retry(%__MODULE__{phase: {:stopped, _lease, retry}} = lifecycle) do
    policy = lifecycle.restart_policy

    if retry.attempts >= policy.max_attempts do
      {:terminal_failure, %{lifecycle | phase: {:terminal_failure, retry}}}
    else
      delay_ms = next_delay_ms(policy, retry.last_delay_ms)
      retry = %{retry | attempts: retry.attempts + 1, last_delay_ms: delay_ms}
      {:retry, %{lifecycle | phase: {:retrying, retry, nil}}, delay_ms}
    end
  end

  def retry(%__MODULE__{} = lifecycle), do: {:invalid_phase, lifecycle}

  @doc "Returns when a replacement with a spent retry budget should be checked for health."
  @spec health_check_delay(t()) :: pos_integer() | nil
  def health_check_delay(
        %__MODULE__{phase: {:running, _, _, _, %{attempts: attempts}}} = lifecycle
      )
      when attempts > 0,
      do: lifecycle.restart_policy.window_ms + 1

  def health_check_delay(%__MODULE__{}), do: nil

  @doc "Installs the one-shot health timer for the current attachment."
  @spec install_health_timer(t(), reference()) :: t()
  def install_health_timer(
        %__MODULE__{phase: {:running, pid, monitor_ref, lease, retry}} = lifecycle,
        timer_ref
      )
      when is_reference(timer_ref) do
    %{lifecycle | phase: {:running, pid, monitor_ref, lease, %{retry | health_timer: timer_ref}}}
  end

  @doc "Returns the current attachment's health timer for cancellation."
  @spec health_timer(t()) :: reference() | nil
  def health_timer(%__MODULE__{phase: {:running, _, _, _, retry}}), do: retry.health_timer
  def health_timer(%__MODULE__{}), do: nil

  @doc "Consumes the current health timer and identifies the process whose liveness must be verified."
  @spec health_check_due(t(), reference()) :: {:check, pid(), t()} | :stale
  def health_check_due(
        %__MODULE__{
          phase: {:running, pid, monitor_ref, lease, %{health_timer: timer_ref} = retry}
        } =
          lifecycle,
        timer_ref
      )
      when is_reference(timer_ref) do
    next = %{lifecycle | phase: {:running, pid, monitor_ref, lease, %{retry | health_timer: nil}}}
    {:check, pid, next}
  end

  def health_check_due(%__MODULE__{}, _timer_ref), do: :stale

  @doc "Installs the timer identity created by the Session process for a scheduled retry."
  @spec install_retry_timer(t(), reference(), reference()) :: {:ok, t()} | {:invalid_phase, t()}
  def install_retry_timer(
        %__MODULE__{phase: {:retrying, retry, _timer}} = lifecycle,
        timer_ref,
        token
      )
      when is_reference(timer_ref) and is_reference(token) do
    {:ok, %{lifecycle | phase: {:retrying, retry, {timer_ref, token}}}}
  end

  def install_retry_timer(%__MODULE__{} = lifecycle, _timer_ref, _token),
    do: {:invalid_phase, lifecycle}

  @doc "Authorizes startup after the matching timer expires, even if credentials must wait."
  @spec retry_due(t(), reference()) :: {:ready, t()} | {:stale, t()}
  def retry_due(
        %__MODULE__{phase: {:retrying, retry, {_timer_ref, token}}} = lifecycle,
        token
      ) do
    {:ready, %{lifecycle | phase: {:stopped, nil, retry}}}
  end

  def retry_due(%__MODULE__{} = lifecycle, _token), do: {:stale, lifecycle}

  @doc "Clears the failure sequence on explicit Retry or after a verified health milestone."
  @spec reset_retry(t()) :: {:reset, t(), retry_timer() | reference() | nil}
  def reset_retry(%__MODULE__{phase: {:running, pid, monitor_ref, lease, retry}} = lifecycle) do
    next = %{lifecycle | phase: {:running, pid, monitor_ref, lease, initial_retry_state()}}
    {:reset, next, retry.health_timer}
  end

  def reset_retry(%__MODULE__{} = lifecycle) do
    next = %{lifecycle | phase: {:stopped, lease(lifecycle), initial_retry_state()}}
    {:reset, next, retry_timer(lifecycle)}
  end

  @doc "Replaces the model configuration while preserving process and retry identity."
  @spec replace(t(), String.t(), String.t(), keyword()) :: t()
  def replace(%__MODULE__{} = lifecycle, model_name, provider_name, provider_opts)
      when is_binary(model_name) and is_binary(provider_name) and is_list(provider_opts) do
    %{
      lifecycle
      | model_name: model_name,
        provider_name: provider_name,
        opts: provider_opts
    }
  end

  @doc "Stops the lifecycle and clears attached process, lease, retry, and failure state."
  @spec stop(t()) ::
          {:stop_provider, t(), pid(), reference(), CodeLease.t() | nil}
          | {:stop_detached, t(), CodeLease.t() | nil, retry_timer() | nil}
  def stop(%__MODULE__{phase: {:running, pid, monitor_ref, lease, _retry}} = lifecycle) do
    next = %{lifecycle | phase: {:stopped, nil, initial_retry_state()}}
    {:stop_provider, next, pid, monitor_ref, lease}
  end

  def stop(%__MODULE__{} = lifecycle) do
    next = %{lifecycle | phase: {:stopped, nil, initial_retry_state()}}
    {:stop_detached, next, lease(lifecycle), retry_timer(lifecycle)}
  end

  @doc "Returns true when automatic retries are exhausted."
  @spec terminal_failure?(t()) :: boolean()
  def terminal_failure?(%__MODULE__{phase: {:terminal_failure, _retry}}), do: true
  def terminal_failure?(%__MODULE__{}), do: false

  @spec initial_retry_state() :: retry_state()
  defp initial_retry_state do
    %{attempts: 0, last_delay_ms: nil, health_timer: nil, failure_reason: nil}
  end

  @spec retry_state(t()) :: retry_state()
  defp retry_state(%__MODULE__{phase: {:stopped, _lease, retry}}), do: retry
  defp retry_state(%__MODULE__{phase: {:starting, _lease, retry}}), do: retry
  defp retry_state(%__MODULE__{phase: {:running, _pid, _monitor_ref, _lease, retry}}), do: retry
  defp retry_state(%__MODULE__{phase: {:retrying, retry, _timer}}), do: retry
  defp retry_state(%__MODULE__{phase: {:terminal_failure, retry}}), do: retry

  @spec restart_policy(keyword()) :: restart_policy()
  defp restart_policy(opts) do
    %{
      base_delay_ms: Keyword.get(opts, :base_delay_ms, @default_base_delay_ms),
      max_attempts: Keyword.get(opts, :max_attempts, @default_max_attempts),
      max_delay_ms: Keyword.get(opts, :max_delay_ms, @default_max_delay_ms),
      window_ms: Keyword.get(opts, :window_ms, @default_window_ms)
    }
  end

  @spec next_delay_ms(restart_policy(), pos_integer() | nil) :: pos_integer()
  defp next_delay_ms(%{base_delay_ms: base, max_delay_ms: cap}, nil), do: min(base, cap)
  defp next_delay_ms(%{max_delay_ms: cap}, previous) when previous == cap, do: cap
  defp next_delay_ms(%{max_delay_ms: cap}, previous), do: min(previous * 2, cap)
end
