defmodule MingaAgent.ProviderPacks.StandInTest do
  use ExUnit.Case, async: true

  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ProviderPacks.StandIn

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    suffix = System.unique_integer([:positive])
    registry = :"stand_in_routes_#{suffix}"
    start_supervised!({InferenceRouteRegistry, name: registry})
    script = Path.join(dir, "agent.json")
    File.write!(script, ~s([{"reply": "Hello."}]))

    %{
      registry: registry,
      script: script,
      name: :"stand_in_#{suffix}",
      env: %{
        "MINGA_DRIVER_SOCKET" => Path.join(dir, "driver.sock"),
        "MINGA_DRIVE_AGENT_SCRIPT" => script
      }
    }
  end

  defp start(ctx, overrides) do
    opts =
      Keyword.merge(
        [env: ctx.env, enabled?: true, registry: ctx.registry, name: ctx.name],
        overrides
      )

    start_supervised(%{id: make_ref(), start: {StandIn, :start_link, [opts]}})
  end

  test "with the driver socket and a script, it registers the route and holds the script", ctx do
    assert {:ok, pid} = start(ctx, [])
    assert {:ok, [%{reply: "Hello.", edits: [], done: nil}]} = StandIn.script(pid)

    assert {:ok, entry} = InferenceRouteRegistry.lookup(ctx.registry, "minga-drive")
    assert entry.spec.source == {:bundle, :stand_in_agent}
    assert StandIn.model_reference() == "minga-drive:stand-in"
  end

  test "it does not start without the driver socket, without a script, or in a build without it",
       ctx do
    assert {:ok, :undefined} = start(ctx, env: Map.delete(ctx.env, "MINGA_DRIVER_SOCKET"))
    assert {:ok, :undefined} = start(ctx, env: Map.delete(ctx.env, "MINGA_DRIVE_AGENT_SCRIPT"))
    assert {:ok, :undefined} = start(ctx, env: %{ctx.env | "MINGA_DRIVER_SOCKET" => ""})
    assert {:ok, :undefined} = start(ctx, enabled?: false)

    assert {:error, :not_found} = InferenceRouteRegistry.lookup(ctx.registry, "minga-drive")
    assert {:error, :not_running} = StandIn.script(ctx.name)
  end

  test "a script it cannot parse stops startup with the reason", ctx do
    File.write!(ctx.script, ~s([{"edits": [{"rename": "a.ex"}]}]))

    assert {:error, {{:stand_in_agent_script, path, "turn 1: edit 1: " <> _}, _child}} =
             start(ctx, [])

    assert path == ctx.script
    assert {:error, :not_found} = InferenceRouteRegistry.lookup(ctx.registry, "minga-drive")
  end
end
