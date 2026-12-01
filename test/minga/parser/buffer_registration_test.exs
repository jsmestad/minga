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

  test "a registration waiting for its full parse is not synchronized, even for an unedited buffer" do
    registration = BufferRegistration.new(1, %BufferConfig{language: "elixir"}, make_ref())

    refute BufferRegistration.synchronized?(registration, 0)

    {:ok, parsed} =
      registration
      |> BufferRegistration.await_snapshot(make_ref())
      |> BufferRegistration.begin_parse(1, 0, true)
      |> BufferRegistration.complete_parse(1)

    assert BufferRegistration.synchronized?(parsed, 0)
    refute BufferRegistration.synchronized?(BufferRegistration.restart(parsed), 0)
  end

  describe "syntax off across every phase" do
    # Every registration has parsed and seen changes through sequence 6. An idle registration that is synchronized is
    # not pumpable; its next change makes it pumpable (`mark_dirty`).
    @phases [:idle, :awaiting_snapshot, :parsing, :syntax_off]

    # Expected outcomes per phase, in @phases order. `:same` means the transition leaves the phase unchanged.
    @expectations %{
      pumpable?: [false, false, false, false],
      syntax_off?: [false, false, false, true],
      synchronized?: [true, false, false, false],
      mark_dirty: [:idle, :same, :same, :syntax_off],
      turn_syntax_off: [:syntax_off, :syntax_off, :syntax_off, :syntax_off],
      turn_syntax_on: [:same, :same, :same, :idle],
      restart: [:idle, :idle, :idle, :syntax_off],
      accepts_requests?: [true, true, true, false],
      complete_parse: [:stale, :stale, :idle, :stale],
      abandon_parse: [:stale, :stale, {:retry, :idle}, :stale],
      exceed_budget: [:stale, :stale, :syntax_off, :stale]
    }

    for {transition, outcomes} <- @expectations,
        {phase, expected} <- Enum.zip(@phases, outcomes) do
      @tag transition: transition, phase: phase, expected: expected
      test "#{transition} from #{phase}", %{
        transition: transition,
        phase: phase,
        expected: expected
      } do
        registration = registration_in(phase)

        assert outcome(transition, registration) == resolve(expected, registration),
               inspect(registration)
      end
    end

    test "an edit does not turn syntax back on; turning it on requires a full parse" do
      off = BufferRegistration.turn_syntax_off(registration_in(:parsing))

      edited = BufferRegistration.mark_dirty(off, 1_000)
      assert BufferRegistration.syntax_off?(edited)
      refute BufferRegistration.pumpable?(edited)

      on = BufferRegistration.turn_syntax_on(edited)
      refute BufferRegistration.syntax_off?(on)
      assert BufferRegistration.snapshot_cursor(on) == :full
      assert BufferRegistration.pumpable?(on)
      assert BufferRegistration.accepts_requests?(on)
    end

    test "the #{BufferRegistration.max_abandons()}th parse in a row ended without completion turns syntax off" do
      parse = fn registration, version ->
        registration
        |> BufferRegistration.await_snapshot(make_ref())
        |> BufferRegistration.begin_parse(version, 6, true)
      end

      {:retry, once} = registration_in(:idle) |> parse.(3) |> BufferRegistration.abandon_parse(3)
      assert once.phase == :idle
      {:syntax_off, twice} = once |> parse.(4) |> BufferRegistration.abandon_parse(4)
      assert twice.phase == :syntax_off

      {:ok, completed} = once |> parse.(4) |> BufferRegistration.complete_parse(4)
      assert completed.abandons == 0

      # Turning syntax on forgets the abandons, so the next abandon is retried.
      on = BufferRegistration.turn_syntax_on(twice)
      assert on.abandons == 0
      assert {:retry, _again} = on |> parse.(5) |> BufferRegistration.abandon_parse(5)
    end
  end

  describe "time budgets" do
    test "a parse over its budget turns syntax off at once" do
      {:ok, stopped} =
        registration_in(:idle)
        |> BufferRegistration.mark_dirty(7)
        |> BufferRegistration.await_snapshot(make_ref())
        |> BufferRegistration.begin_parse(11, 7, true)
        |> BufferRegistration.exceed_budget(11)

      assert BufferRegistration.syntax_off?(stopped)
      refute BufferRegistration.pumpable?(stopped)
      refute BufferRegistration.accepts_requests?(stopped)
    end

    test "only the parse in flight can run out of budget" do
      parsing = registration_in(:parsing)
      assert BufferRegistration.exceed_budget(parsing, 4) == :stale
      assert {:ok, _stopped} = BufferRegistration.exceed_budget(parsing, 3)
    end
  end

  defp registration_in(phase) do
    idle =
      BufferRegistration.new(1, %BufferConfig{language: "elixir"}, make_ref())
      |> BufferRegistration.await_snapshot(make_ref())
      |> BufferRegistration.begin_parse(2, 6, true)
      |> BufferRegistration.mark_dirty(6)
      |> BufferRegistration.complete_parse(2)
      |> elem(1)

    case phase do
      :idle ->
        idle

      :awaiting_snapshot ->
        BufferRegistration.await_snapshot(idle, make_ref())

      :parsing ->
        idle
        |> BufferRegistration.await_snapshot(make_ref())
        |> BufferRegistration.begin_parse(3, 6, false)

      :syntax_off ->
        BufferRegistration.turn_syntax_off(idle)
    end
  end

  defp outcome(:pumpable?, registration), do: BufferRegistration.pumpable?(registration)
  defp outcome(:syntax_off?, registration), do: BufferRegistration.syntax_off?(registration)

  defp outcome(:synchronized?, registration),
    do: BufferRegistration.synchronized?(registration, 6)

  defp outcome(:mark_dirty, registration),
    do: BufferRegistration.mark_dirty(registration, 7).phase

  defp outcome(:turn_syntax_off, registration),
    do: BufferRegistration.turn_syntax_off(registration).phase

  defp outcome(:turn_syntax_on, registration),
    do: BufferRegistration.turn_syntax_on(registration).phase

  defp outcome(:restart, registration), do: BufferRegistration.restart(registration).phase

  defp outcome(:accepts_requests?, registration),
    do: BufferRegistration.accepts_requests?(registration)

  defp outcome(:complete_parse, registration) do
    case BufferRegistration.complete_parse(registration, 3) do
      {:ok, completed} -> completed.phase
      :stale -> :stale
    end
  end

  defp outcome(:abandon_parse, registration) do
    case BufferRegistration.abandon_parse(registration, 3) do
      {outcome, abandoned} -> {outcome, abandoned.phase}
      :stale -> :stale
    end
  end

  defp outcome(:exceed_budget, registration) do
    case BufferRegistration.exceed_budget(registration, 3) do
      {:ok, stopped} -> stopped.phase
      :stale -> :stale
    end
  end

  defp resolve(:same, registration), do: registration.phase
  defp resolve(expected, _registration), do: expected
end
