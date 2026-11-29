defmodule Minga.Parser.InFlightTest do
  use ExUnit.Case, async: true

  alias Minga.Parser.InFlight
  alias Minga.Parser.Protocol

  test "the head is the oldest unanswered unit, and only it can be answered" do
    parse = {:parse, self(), make_ref(), 1, 4}
    request = {:request, self(), make_ref(), 4}

    in_flight =
      InFlight.new(1_000)
      |> InFlight.record(1, parse)
      |> InFlight.record(2, request)

    assert InFlight.head(in_flight) == {1, parse}
    assert InFlight.answer(in_flight, 2) == :unknown

    assert {:ok, ^parse, in_flight} = InFlight.answer(in_flight, 1)
    assert InFlight.head(in_flight) == {2, request}
    assert {:ok, ^request, in_flight} = InFlight.answer(in_flight, 2)
    assert InFlight.head(in_flight) == :idle
    refute InFlight.busy?(in_flight)
    assert InFlight.answer(in_flight, 3) == :unknown
  end

  test "a stall timeout counts only while it watches the head" do
    timer = make_ref()
    in_flight = InFlight.new(1_000) |> InFlight.record(1, :command)

    refute InFlight.stalled?(in_flight, 1)
    watched = InFlight.watch(in_flight, 1, timer)
    assert InFlight.stalled?(watched, 1)
    refute InFlight.stalled?(watched, 2)

    {:ok, :command, answered} = InFlight.answer(watched, 1)
    refute InFlight.stalled?(answered, 1)
  end

  test "barrier IDs wrap within 32 bits and the barrier asks about a buffer no one registers" do
    in_flight = InFlight.new(1_000) |> InFlight.at_id(0xFFFFFFFF)
    assert InFlight.next_id(in_flight) == 0xFFFFFFFF

    in_flight = InFlight.record(in_flight, 0xFFFFFFFF, :command)
    assert InFlight.next_id(in_flight) == 1

    assert InFlight.barrier_command(7) == Protocol.encode_query_language_at(0xFFFFFFFF, 7, 0)
  end

  test "a reset keeps the stall timeout and forgets every unit" do
    in_flight = InFlight.new(250) |> InFlight.record(1, :command) |> InFlight.reset()
    assert InFlight.head(in_flight) == :idle
    assert InFlight.stall_timeout_ms(in_flight) == 250
  end
end
