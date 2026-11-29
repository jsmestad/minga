defmodule Minga.Parser.BufferRegistryTest do
  use ExUnit.Case, async: true

  alias Minga.Parser.BufferConfig
  alias Minga.Parser.BufferRegistration
  alias Minga.Parser.BufferRegistry

  test "a stale synchronization update cannot replace current identity or remove its monitor" do
    buffer = self()
    monitor = make_ref()
    config = %BufferConfig{language: "elixir"}
    {first_id, :new, registry} = BufferRegistry.register(BufferRegistry.new(), buffer, config, 0)
    {:ok, stale} = BufferRegistry.fetch(registry, buffer)
    registry = BufferRegistry.put_monitor(registry, buffer, monitor)
    replacement = %{config | highlight_query: "(identifier) @variable"}

    {new_id, {:replaced, ^first_id}, registry} =
      BufferRegistry.register(registry, buffer, replacement, 1)

    {:ok, current} = BufferRegistry.fetch(registry, buffer)
    updated = BufferRegistration.mark_dirty(current, 7)

    registry = BufferRegistry.put(registry, buffer, updated)

    for mismatched <- [
          stale,
          %{updated | id: first_id},
          %{updated | generation: stale.generation},
          %{updated | config: config}
        ] do
      result = registry |> BufferRegistry.put(buffer, mismatched) |> BufferRegistry.fetch(buffer)
      assert {:ok, ^updated} = result
    end

    assert BufferRegistry.buffer_id(registry, buffer) == new_id
    assert BufferRegistry.resolve(registry, first_id) == nil
    assert BufferRegistry.resolve(registry, new_id) == buffer
    assert {^new_id, ^monitor, registry} = BufferRegistry.unregister(registry, buffer)
    assert BufferRegistry.resolve(registry, new_id) == nil
  end

  test "eviction keeps held registrations, with their holds and strikes, and evicts the rest" do
    config = %BufferConfig{language: "elixir"}
    [quarantined, refused, idle] = for _ <- 1..3, do: spawn(fn -> :ok end)

    registry =
      Enum.reduce([quarantined, refused, idle], BufferRegistry.new(), fn pid, registry ->
        {_id, :new, registry} = BufferRegistry.register(registry, pid, config, 0)
        registry
      end)

    registry = update(registry, quarantined, &held/1)
    registry = update(registry, refused, &BufferRegistration.refuse_requests/1)

    {evicted, registry} = BufferRegistry.evict_inactive(registry, [], 10, 1_000)

    assert [{^idle, _id, nil}] = evicted

    assert {:ok, %BufferRegistration{phase: {:quarantined, :until_restart}} = kept} =
             BufferRegistry.fetch(registry, quarantined)

    assert kept.strikes == BufferRegistration.max_strikes()

    assert {:ok, %BufferRegistration{requests: :refused}} =
             BufferRegistry.fetch(registry, refused)
  end

  defp update(registry, pid, transition) do
    {:ok, registration} = BufferRegistry.fetch(registry, pid)
    BufferRegistry.put(registry, pid, transition.(registration))
  end

  defp held(registration) do
    Enum.reduce(1..BufferRegistration.max_strikes(), registration, fn strike, registration ->
      BufferRegistration.quarantine(registration, strike)
    end)
  end
end
