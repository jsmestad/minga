defmodule Minga.ClipboardTest do
  @moduledoc """
  Tests for `Minga.Clipboard` facade, including the async write path
  introduced to eliminate blocking the Editor GenServer on system
  clipboard writes.
  """
  use ExUnit.Case, async: true

  import Hammox

  alias Minga.Clipboard

  setup :verify_on_exit!

  setup do
    %{clipboard: Minga.Test.ClipboardFixture.start!()}
  end

  test "async admission and reads do not wait for the backend write", %{clipboard: clipboard} do
    test_pid = self()

    stub(Minga.Clipboard.Mock, :write, fn text ->
      send(test_pid, {:write_started, self(), text})

      receive do
        :release -> :ok
      end
    end)

    assert :ok = Clipboard.write_async("hello", clipboard)
    assert_receive {:write_started, worker, "hello"}
    assert Clipboard.read(clipboard) == "hello"
    send(worker, :release)
  end

  test "an empty pending write is a value", %{clipboard: clipboard} do
    test_pid = self()

    expect(Minga.Clipboard.Mock, :write, fn "" ->
      send(test_pid, {:write_started, self()})

      receive do
        :release -> :ok
      end
    end)

    assert :ok = Clipboard.write_async("", clipboard)
    assert_receive {:write_started, worker}
    assert Clipboard.read(clipboard) == ""
    send(worker, :release)
  end

  test "sync writes wait behind async writes and retain their own result", %{clipboard: clipboard} do
    test_pid = self()

    stub(Minga.Clipboard.Mock, :write, fn text ->
      send(test_pid, {:write_started, self(), text})

      receive do
        {:release, result} -> result
      end
    end)

    assert :ok = Clipboard.write_async("first", clipboard)
    assert_receive {:write_started, first, "first"}
    sync = Task.async(fn -> Clipboard.write("second", clipboard) end)
    send(first, {:release, :unavailable})
    assert_receive {:write_started, second, "second"}
    assert Clipboard.read(clipboard) == "second"
    send(second, {:release, {:error, :denied}})
    assert Task.await(sync) == {:error, :denied}
  end
end
