defmodule Minga.Parser.ParseScheduler do
  @moduledoc """
  Pure global admission state for editor-buffer parser synchronization.

  The parser Port is single-threaded, so the worker admits one buffer snapshot or parse at a time. Repeated readiness signals coalesce by buffer PID. Only the snapshot request carries a timeout; a parse that never answers is caught by the stall timer of `Minga.Parser.InFlight`.

  Buffers some window shows are admitted first. The scheduler keeps the shown set and two queues, one for shown buffers and one for the rest, each in arrival order. `set_visible/2` replaces the shown set and moves queued buffers between the queues, so a buffer queued before the windows were known (a session restore) is still admitted first once they are. The shown set survives `reset/1`, so a restarted parser parses shown buffers first too.
  """

  # The queues are `:queue.queue(pid())` and the sets `MapSet.t(pid())`, both opaque. The struct defaults are built at
  # compile time, so Dialyzer sees them as plain literals, and the fields are typed `term()` as the queue was before.
  @type t :: %__MODULE__{
          active: pid() | nil,
          visible_queue: term(),
          hidden_queue: term(),
          queued: term(),
          visible: term(),
          timeout_token: term() | nil,
          timeout_ref: reference() | nil
        }

  defstruct active: nil,
            visible_queue: :queue.new(),
            hidden_queue: :queue.new(),
            queued: MapSet.new(),
            visible: MapSet.new(),
            timeout_token: nil,
            timeout_ref: nil

  @doc "Creates an empty scheduler."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Queues a buffer once unless it is already active or queued; a shown buffer goes to the shown queue."
  @spec enqueue(t(), pid()) :: t()
  def enqueue(%__MODULE__{active: buffer_pid} = scheduler, buffer_pid), do: scheduler

  def enqueue(%__MODULE__{} = scheduler, buffer_pid) when is_pid(buffer_pid) do
    cond do
      MapSet.member?(scheduler.queued, buffer_pid) ->
        scheduler

      MapSet.member?(scheduler.visible, buffer_pid) ->
        %{
          scheduler
          | visible_queue: :queue.in(buffer_pid, scheduler.visible_queue),
            queued: MapSet.put(scheduler.queued, buffer_pid)
        }

      true ->
        %{
          scheduler
          | hidden_queue: :queue.in(buffer_pid, scheduler.hidden_queue),
            queued: MapSet.put(scheduler.queued, buffer_pid)
        }
    end
  end

  @doc """
  Replaces the set of shown buffers and moves queued buffers to the queue that matches it.

  Each queue keeps its arrival order. A buffer that stops being shown goes ahead of the buffers that were never shown.
  """
  @spec set_visible(t(), [pid()]) :: t()
  def set_visible(%__MODULE__{} = scheduler, buffer_pids) when is_list(buffer_pids) do
    visible = MapSet.new(buffer_pids)
    shown? = &MapSet.member?(visible, &1)
    queued = :queue.join(scheduler.visible_queue, scheduler.hidden_queue)

    %{
      scheduler
      | visible: visible,
        visible_queue: :queue.filter(shown?, queued),
        hidden_queue: :queue.filter(&(not shown?.(&1)), queued)
    }
  end

  @doc "Activates the next queued buffer when no work is active, taking shown buffers first."
  @spec activate_next(t()) :: {:ok, pid(), t()} | :busy | :empty
  def activate_next(%__MODULE__{active: active}) when is_pid(active), do: :busy

  def activate_next(%__MODULE__{} = scheduler) do
    case :queue.out(scheduler.visible_queue) do
      {{:value, buffer_pid}, queue} ->
        {:ok, buffer_pid, activate(%{scheduler | visible_queue: queue}, buffer_pid)}

      {:empty, _visible} ->
        activate_hidden(scheduler)
    end
  end

  @spec activate_hidden(t()) :: {:ok, pid(), t()} | :empty
  defp activate_hidden(scheduler) do
    case :queue.out(scheduler.hidden_queue) do
      {{:value, buffer_pid}, queue} ->
        {:ok, buffer_pid, activate(%{scheduler | hidden_queue: queue}, buffer_pid)}

      {:empty, _hidden} ->
        :empty
    end
  end

  @spec activate(t(), pid()) :: t()
  defp activate(scheduler, buffer_pid),
    do: %{scheduler | active: buffer_pid, queued: MapSet.delete(scheduler.queued, buffer_pid)}

  @doc "Returns whether the supplied buffer owns the active admission."
  @spec active?(t(), pid()) :: boolean()
  def active?(%__MODULE__{active: buffer_pid}, buffer_pid), do: true
  def active?(%__MODULE__{}, _buffer_pid), do: false

  @doc "Associates a timeout token and timer with the active admission."
  @spec arm_timeout(t(), term(), reference()) :: t()
  def arm_timeout(%__MODULE__{active: active} = scheduler, token, timer_ref)
      when is_pid(active) and is_reference(timer_ref) do
    %{scheduler | timeout_token: token, timeout_ref: timer_ref}
  end

  @doc "Forgets the timeout of the active admission, whose timer the caller cancelled."
  @spec disarm_timeout(t()) :: t()
  def disarm_timeout(%__MODULE__{} = scheduler),
    do: %{scheduler | timeout_token: nil, timeout_ref: nil}

  @doc "Returns whether a timeout belongs to the current active admission."
  @spec timeout?(t(), pid(), term()) :: boolean()
  def timeout?(%__MODULE__{active: buffer_pid, timeout_token: token}, buffer_pid, token), do: true
  def timeout?(%__MODULE__{}, _buffer_pid, _token), do: false

  @doc "Returns the current admission timer reference."
  @spec timeout_ref(t()) :: reference() | nil
  def timeout_ref(%__MODULE__{timeout_ref: timeout_ref}), do: timeout_ref

  @doc "Releases the matching active buffer."
  @spec release(t(), pid()) :: t()
  def release(%__MODULE__{active: buffer_pid} = scheduler, buffer_pid),
    do: %{scheduler | active: nil, timeout_token: nil, timeout_ref: nil}

  def release(%__MODULE__{} = scheduler, _buffer_pid), do: scheduler

  @doc "Drops all active and queued admission state, keeping the set of shown buffers."
  @spec reset(t()) :: t()
  def reset(%__MODULE__{visible: visible}), do: %{new() | visible: visible}
end
