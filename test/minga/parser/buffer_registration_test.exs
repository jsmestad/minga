defmodule Minga.Parser.BufferRegistrationTest do
  use ExUnit.Case, async: true

  alias Minga.Parser.BufferConfig
  alias Minga.Parser.BufferRegistration
  alias Minga.Parser.EventCorrelation

  test "coalesces changes during one parse into a trailing pump" do
    registration = BufferRegistration.new(1, %BufferConfig{language: "elixir"}, make_ref())
    token = make_ref()

    assert BufferRegistration.pumpable?(registration)
    refute BufferRegistration.synchronized?(registration, 3)

    awaiting = BufferRegistration.await_snapshot(registration, token)
    refute BufferRegistration.pumpable?(awaiting)
    assert %BufferRegistration{phase: {:awaiting_snapshot, ^token}} = awaiting

    parsing = BufferRegistration.begin_parse(awaiting, 1, 3, true)
    dirty = BufferRegistration.mark_dirty(parsing, 5)
    refute BufferRegistration.pumpable?(dirty)

    assert {:ok, completed} = BufferRegistration.complete_parse(dirty, 1)
    assert completed.synced_sequence == 3
    assert BufferRegistration.synchronized?(completed, 3)

    assert {:ok, %EventCorrelation{version: 1, sequence: 3}} =
             BufferRegistration.correlation_for(completed, 1)

    assert :stale = BufferRegistration.correlation_for(completed, 2)
    assert BufferRegistration.pumpable?(completed)
  end

  test "stale completion cannot finish a newer parse" do
    registration =
      BufferRegistration.new(1, %BufferConfig{language: "elixir"}, make_ref())
      |> BufferRegistration.await_snapshot(make_ref())
      |> BufferRegistration.begin_parse(4, 7, true)

    assert BufferRegistration.complete_parse(registration, 3) == :stale
    assert {:ok, completed} = BufferRegistration.complete_parse(registration, 4)
    assert completed.synced_sequence == 7
    refute BufferRegistration.pumpable?(completed)
  end

  test "correlates an admitted event with the version that produced it" do
    generation = make_ref()
    initial = BufferRegistration.new(1, %BufferConfig{language: "elixir"}, generation)

    assert {:ok, %EventCorrelation{generation: ^generation, version: 0}} =
             BufferRegistration.correlation_for(initial, :unversioned)

    parsing =
      initial
      |> BufferRegistration.await_snapshot(make_ref())
      |> BufferRegistration.begin_parse(3, 7, true)

    assert {:ok, completed} = BufferRegistration.complete_parse(parsing, 3)

    next =
      completed
      |> BufferRegistration.await_snapshot(make_ref())
      |> BufferRegistration.begin_parse(4, 8, true)

    for {version, expected} <- [{3, 3}, {4, 4}, {:unversioned, 4}] do
      assert {:ok, %EventCorrelation{generation: ^generation, version: ^expected}} =
               BufferRegistration.correlation_for(next, version)
    end

    assert :stale = BufferRegistration.correlation_for(next, 2)
  end

  test "a correlation names the buffer sequence its parse read" do
    initial = BufferRegistration.new(1, %BufferConfig{language: "elixir"}, make_ref())

    assert {:ok, %EventCorrelation{sequence: 0}} =
             BufferRegistration.correlation_for(initial, :unversioned)

    parsing =
      initial
      |> BufferRegistration.await_snapshot(make_ref())
      |> BufferRegistration.begin_parse(3, 7, true)

    for version <- [3, :unversioned] do
      assert {:ok, %EventCorrelation{version: 3, sequence: 7}} =
               BufferRegistration.correlation_for(parsing, version)
    end

    {:ok, completed} = BufferRegistration.complete_parse(parsing, 3)

    assert %EventCorrelation{version: 3, sequence: 7} =
             BufferRegistration.completed_correlation(completed)

    # While parse 4 reads sequence 9, a late event of parse 3 still names sequence 7.
    next =
      completed
      |> BufferRegistration.await_snapshot(make_ref())
      |> BufferRegistration.begin_parse(4, 9, false)

    assert {:ok, %EventCorrelation{version: 3, sequence: 7}} =
             BufferRegistration.correlation_for(next, 3)

    assert {:ok, %EventCorrelation{version: 4, sequence: 9}} =
             BufferRegistration.correlation_for(next, 4)
  end

  test "restart discards in-flight work and requires a full snapshot" do
    registration =
      BufferRegistration.new(1, %BufferConfig{language: "elixir"}, make_ref())
      |> BufferRegistration.await_snapshot(make_ref())
      |> BufferRegistration.begin_parse(2, 4, true)
      |> BufferRegistration.restart()

    assert registration.phase == :idle
    assert registration.synced_sequence == 0
    assert registration.force_full?
    assert BufferRegistration.snapshot_cursor(registration) == :full
    assert BufferRegistration.pumpable?(registration)
  end
end
