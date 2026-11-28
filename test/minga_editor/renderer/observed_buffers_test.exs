defmodule MingaEditor.Renderer.ObservedBuffersTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Renderer.ObservedBuffers

  test "reconcile keeps existing monitor references and removes retired monitors" do
    first = start_supervised!({Agent, fn -> :first end}, id: :observed_first)
    second = start_supervised!({Agent, fn -> :second end}, id: :observed_second)

    observed = ObservedBuffers.reconcile(ObservedBuffers.new(), MapSet.new([first, second]))
    first_ref = observed.monitors[first]
    second_ref = observed.monitors[second]

    assert is_reference(first_ref)
    assert is_reference(second_ref)
    assert monitored?(first)
    assert monitored?(second)

    observed = ObservedBuffers.reconcile(observed, MapSet.new([second]))

    refute Map.has_key?(observed.monitors, first)
    refute monitored?(first)
    assert observed.monitors[second] == second_ref
  end

  test "intent versions are constrained to monitored buffers" do
    monitored = start_supervised!({Agent, fn -> :monitored end}, id: :observed_monitored)
    unmonitored = start_supervised!({Agent, fn -> :unmonitored end}, id: :observed_unmonitored)

    observed = ObservedBuffers.reconcile(ObservedBuffers.new(), MapSet.new([monitored]))

    assert ObservedBuffers.monitored_versions(observed, %{monitored => 5, unmonitored => 6}) == %{
             monitored => 5
           }
  end

  test "drop_down ignores stale messages and removes only exact pid and ref matches" do
    first = start_supervised!({Agent, fn -> :first_down end}, id: :observed_first_down)
    second = start_supervised!({Agent, fn -> :second_down end}, id: :observed_second_down)

    observed = ObservedBuffers.reconcile(ObservedBuffers.new(), MapSet.new([first, second]))

    first_ref = observed.monitors[first]
    second_ref = observed.monitors[second]

    wrong_ref =
      Process.monitor(start_supervised!({Agent, fn -> :wrong end}, id: :observed_wrong_down))

    assert {^observed, false} = ObservedBuffers.drop_down(observed, wrong_ref, first)
    assert {^observed, false} = ObservedBuffers.drop_down(observed, first_ref, second)

    assert {dropped, true} = ObservedBuffers.drop_down(observed, second_ref, second)
    refute Map.has_key?(dropped.monitors, second)
    assert dropped.monitors == %{first => first_ref}

    Process.demonitor(wrong_ref, [:flush])
  end

  defp monitored?(pid) do
    {:monitors, monitors} = Process.info(self(), :monitors)
    {:process, pid} in monitors
  end
end
