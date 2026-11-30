defmodule Minga.Parser.BufferRegistry do
  @moduledoc """
  Pure identity and lifecycle registry owned by `Minga.Parser.Manager`.
  """

  alias Minga.Parser.BufferConfig
  alias Minga.Parser.BufferRegistration

  @type meta :: BufferRegistration.t()
  @type register_status :: :new | :existing | {:replaced, pos_integer()}
  @type t :: %__MODULE__{
          entries: %{pid() => meta()},
          pids: %{pos_integer() => pid()},
          next_id: pos_integer(),
          parse_version: non_neg_integer(),
          last_active_at: %{pid() => integer()},
          monitors: %{pid() => reference()}
        }

  defstruct entries: %{},
            pids: %{},
            next_id: 1,
            parse_version: 0,
            last_active_at: %{},
            monitors: %{}

  @doc "Creates an empty editor-buffer registry."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Registers a buffer, preserving identity only while its inert configuration is unchanged.

  `label` names the buffer in user-visible messages. It is not part of the identity: a new label on an unchanged configuration only renames the existing registration. A registration is a file event, so it always has syntax on: an existing registration with syntax off has it turned back on (`BufferRegistration.turn_syntax_on/1`).
  """
  @spec register(t(), pid(), BufferConfig.t(), integer(), String.t() | nil) ::
          {pos_integer(), register_status(), t()}
  def register(%__MODULE__{} = registry, buffer_pid, %BufferConfig{} = config, now, label \\ nil) do
    case Map.fetch(registry.entries, buffer_pid) do
      {:ok, %BufferRegistration{config: ^config} = existing} ->
        updated = %{
          registry
          | entries: %{
              registry.entries
              | buffer_pid =>
                  existing
                  |> BufferRegistration.relabel(label)
                  |> BufferRegistration.turn_syntax_on()
            },
            last_active_at: Map.put(registry.last_active_at, buffer_pid, now)
        }

        {existing.id, :existing, updated}

      {:ok, %BufferRegistration{id: old_id}} ->
        replace_registration(registry, buffer_pid, config, old_id, now, label)

      :error ->
        insert_registration(registry, buffer_pid, config, now, label)
    end
  end

  @doc "Records the process monitor owned by the parser manager."
  @spec put_monitor(t(), pid(), reference()) :: t()
  def put_monitor(%__MODULE__{} = registry, buffer_pid, monitor_ref) do
    %{registry | monitors: Map.put(registry.monitors, buffer_pid, monitor_ref)}
  end

  @doc "Returns whether a DOWN message belongs to the current monitor."
  @spec monitored?(t(), pid(), reference()) :: boolean()
  def monitored?(%__MODULE__{monitors: monitors}, buffer_pid, ref),
    do: Map.get(monitors, buffer_pid) == ref

  @doc "Returns a registration by PID."
  @spec fetch(t(), pid()) :: {:ok, meta()} | :error
  def fetch(%__MODULE__{entries: entries}, buffer_pid), do: Map.fetch(entries, buffer_pid)

  @doc "Installs synchronization state only for the current registration identity."
  @spec put(t(), pid(), meta()) :: t()
  def put(
        %__MODULE__{entries: entries} = registry,
        buffer_pid,
        %BufferRegistration{id: id, generation: generation, config: config} = registration
      ) do
    case entries do
      %{^buffer_pid => %BufferRegistration{id: ^id, generation: ^generation, config: ^config}} ->
        %{registry | entries: %{entries | buffer_pid => registration}}

      _ ->
        registry
    end
  end

  @doc "Returns the parser ID for a buffer PID."
  @spec buffer_id(t(), pid()) :: pos_integer() | nil
  def buffer_id(%__MODULE__{entries: entries}, buffer_pid) do
    case entries do
      %{^buffer_pid => %BufferRegistration{id: id}} -> id
      _ -> nil
    end
  end

  @doc "Returns the buffer PID for a parser ID."
  @spec resolve(t(), non_neg_integer()) :: pid() | nil
  def resolve(%__MODULE__{pids: pids}, buffer_id), do: Map.get(pids, buffer_id)

  @doc "Returns whether a parser ID belongs to an editor buffer."
  @spec registered_id?(t(), non_neg_integer()) :: boolean()
  def registered_id?(%__MODULE__{pids: pids}, buffer_id), do: Map.has_key?(pids, buffer_id)

  @doc "Allocates the next manager-owned parser version."
  @spec next_parse_version(t()) :: {pos_integer(), t()}
  def next_parse_version(%__MODULE__{} = registry) do
    version = registry.parse_version + 1
    {version, %{registry | parse_version: version}}
  end

  @doc "Refreshes activity for a registered buffer."
  @spec touch(t(), pid(), integer()) :: t()
  def touch(%__MODULE__{} = registry, buffer_pid, now) do
    if Map.has_key?(registry.entries, buffer_pid) do
      %{registry | last_active_at: Map.put(registry.last_active_at, buffer_pid, now)}
    else
      registry
    end
  end

  @doc "Unregisters a buffer and returns its former parser ID and monitor."
  @spec unregister(t(), pid()) :: {pos_integer() | nil, reference() | nil, t()}
  def unregister(%__MODULE__{} = registry, buffer_pid) do
    {registration, entries} = Map.pop(registry.entries, buffer_pid)
    buffer_id = registration_id(registration)
    {monitor_ref, monitors} = Map.pop(registry.monitors, buffer_pid)

    updated = %{
      registry
      | entries: entries,
        pids: delete_reverse_id(registry.pids, buffer_id),
        last_active_at: Map.delete(registry.last_active_at, buffer_pid),
        monitors: monitors
    }

    {buffer_id, monitor_ref, updated}
  end

  @doc """
  Evicts stale unprotected buffers and returns their identities.

  A registration with syntax off is evicted like any other. The editor registers the buffer again only on a file event, which turns syntax on in any case.
  """
  @spec evict_inactive(t(), [pid()], non_neg_integer(), integer()) ::
          {[{pid(), pos_integer(), reference() | nil}], t()}
  def evict_inactive(%__MODULE__{} = registry, protected_pids, ttl_ms, now) do
    protected = MapSet.new(protected_pids)

    stale_pids =
      registry.last_active_at
      |> Enum.filter(fn {pid, active_at} ->
        now - active_at > ttl_ms and not MapSet.member?(protected, pid)
      end)
      |> Enum.map(&elem(&1, 0))

    Enum.reduce(stale_pids, {[], registry}, fn pid, {evicted, acc} ->
      {id, ref, acc} = unregister(acc, pid)
      {[{pid, id, ref} | evicted], acc}
    end)
    |> then(fn {evicted, updated} -> {Enum.reverse(evicted), updated} end)
  end

  @doc "Returns all registrations."
  @spec entries(t()) :: %{pid() => meta()}
  def entries(%__MODULE__{entries: entries}), do: entries

  @doc "Returns the number of registrations."
  @spec count(t()) :: non_neg_integer()
  def count(%__MODULE__{entries: entries}), do: map_size(entries)

  @doc "Returns the registrations with syntax off."
  @spec syntax_off(t()) :: [{pid(), meta()}]
  def syntax_off(%__MODULE__{entries: entries}) do
    Enum.filter(entries, fn {_pid, registration} ->
      BufferRegistration.syntax_off?(registration)
    end)
  end

  @doc "Turns syntax back on for every registration, for a manual parser restart."
  @spec turn_syntax_on(t()) :: t()
  def turn_syntax_on(%__MODULE__{} = registry) do
    entries =
      Map.new(registry.entries, fn {pid, registration} ->
        {pid, BufferRegistration.turn_syntax_on(registration)}
      end)

    %{registry | entries: entries}
  end

  @doc "Resets parser versions and marks every registration for full resync."
  @spec restart_all(t()) :: t()
  def restart_all(%__MODULE__{} = registry) do
    entries =
      Map.new(registry.entries, fn {pid, registration} ->
        {pid, BufferRegistration.restart(registration)}
      end)

    %{registry | entries: entries, parse_version: 0}
  end

  @spec registration_id(meta() | nil) :: pos_integer() | nil
  defp registration_id(%BufferRegistration{id: id}), do: id
  defp registration_id(nil), do: nil

  @spec delete_reverse_id(%{pos_integer() => pid()}, pos_integer() | nil) :: %{
          pos_integer() => pid()
        }
  defp delete_reverse_id(pids, nil), do: pids
  defp delete_reverse_id(pids, buffer_id), do: Map.delete(pids, buffer_id)

  @spec insert_registration(t(), pid(), BufferConfig.t(), integer(), String.t() | nil) ::
          {pos_integer(), :new, t()}
  defp insert_registration(registry, buffer_pid, config, now, label) do
    buffer_id = registry.next_id
    registration = BufferRegistration.new(buffer_id, config, make_ref(), label)

    updated = %{
      registry
      | entries: Map.put(registry.entries, buffer_pid, registration),
        pids: Map.put(registry.pids, buffer_id, buffer_pid),
        next_id: buffer_id + 1,
        last_active_at: Map.put(registry.last_active_at, buffer_pid, now)
    }

    {buffer_id, :new, updated}
  end

  @spec replace_registration(
          t(),
          pid(),
          BufferConfig.t(),
          pos_integer(),
          integer(),
          String.t() | nil
        ) :: {pos_integer(), {:replaced, pos_integer()}, t()}
  defp replace_registration(registry, buffer_pid, config, old_id, now, label) do
    buffer_id = registry.next_id
    %BufferRegistration{label: old_label} = Map.fetch!(registry.entries, buffer_pid)
    registration = BufferRegistration.new(buffer_id, config, make_ref(), label || old_label)

    updated = %{
      registry
      | entries: Map.put(registry.entries, buffer_pid, registration),
        pids: registry.pids |> Map.delete(old_id) |> Map.put(buffer_id, buffer_pid),
        next_id: buffer_id + 1,
        last_active_at: Map.put(registry.last_active_at, buffer_pid, now)
    }

    {buffer_id, {:replaced, old_id}, updated}
  end
end
