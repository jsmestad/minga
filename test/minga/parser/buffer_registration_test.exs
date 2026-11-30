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

  describe "quarantine across every phase" do
    # Every registration has parsed and seen changes through sequence 6; the quarantined ones were quarantined at 6.
    # An idle registration that is synchronized is not pumpable; its next change makes it pumpable (`mark_dirty`).
    @phases [:idle, :awaiting_snapshot, :parsing, :quarantined, :quarantined_until_restart]

    # Expected outcomes per phase, in @phases order. `:same` means the transition leaves the phase unchanged.
    @expectations %{
      pumpable?: [false, false, false, false, false],
      quarantined?: [false, false, false, true, true],
      synchronized?: [true, false, false, false, false],
      mark_dirty_past_release: [:idle, :same, :same, :idle, :same],
      mark_dirty_at_release: [:idle, :same, :same, :same, :same],
      quarantine: [
        {:quarantined, 6},
        {:quarantined, 6},
        {:quarantined, 6},
        {:quarantined, 6},
        :held
      ],
      restart: [:idle, :idle, :idle, :same, :same],
      release_holds: [:same, :same, :same, :idle, :idle],
      accepts_requests?: [true, true, true, false, false],
      held?: [false, false, false, true, true],
      refuse_requests: [:idle, :idle, :idle, :same, :same],
      complete_parse: [:stale, :stale, :idle, :stale, :stale],
      abandon_parse: [:stale, :stale, {:retry, :idle}, :stale, :stale],
      exceed_budget: [:stale, :stale, {:quarantined, 6}, :stale, :stale],
      exceed_request_budget: [:counted, :counted, :counted, :counted, :counted],
      answer_request: [:same, :same, :same, :same, :same]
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

    test "a quarantined registration does not release on the change it was quarantined behind" do
      quarantined =
        registration_in(:parsing)
        |> BufferRegistration.mark_dirty(9)
        |> BufferRegistration.quarantine(6)

      assert quarantined.phase == {:quarantined, 9}
      assert BufferRegistration.mark_dirty(quarantined, 9).phase == {:quarantined, 9}

      released = BufferRegistration.mark_dirty(quarantined, 10)
      assert released.phase == :idle
      assert released.force_full?
      assert BufferRegistration.snapshot_cursor(released) == :full
      assert BufferRegistration.pumpable?(released)
    end

    test "strikes accumulate until a parse completes, and the last one holds the buffer until a restart" do
      max = BufferRegistration.max_strikes()

      held =
        Enum.reduce(1..max, registration_in(:idle), fn strike, registration ->
          quarantined = BufferRegistration.quarantine(registration, 6 + strike)
          assert quarantined.strikes == strike
          BufferRegistration.mark_dirty(quarantined, 7 + strike)
        end)

      assert held.phase == {:quarantined, :until_restart}
      assert BufferRegistration.mark_dirty(held, 1_000).phase == {:quarantined, :until_restart}

      released = BufferRegistration.release_holds(held)
      assert released.phase == :idle
      assert released.strikes == max

      assert BufferRegistration.quarantine(released, 2_000).phase ==
               {:quarantined, :until_restart}

      {:ok, completed} =
        released
        |> BufferRegistration.await_snapshot(make_ref())
        |> BufferRegistration.begin_parse(1, 1_000, true)
        |> BufferRegistration.complete_parse(1)

      assert completed.strikes == 0
      assert BufferRegistration.quarantine(completed, 1_001).phase == {:quarantined, 1_001}
    end

    test "a request death refuses requests until the holds are released, and a completed parse does not clear it" do
      refused = BufferRegistration.refuse_requests(registration_in(:idle))

      refute BufferRegistration.accepts_requests?(refused)
      assert BufferRegistration.held?(refused)
      refute BufferRegistration.quarantined?(refused)
      assert BufferRegistration.pumpable?(refused)
      assert refused.strikes == 0

      {:ok, parsed} =
        refused
        |> BufferRegistration.await_snapshot(make_ref())
        |> BufferRegistration.begin_parse(4, 7, true)
        |> BufferRegistration.complete_parse(4)

      refute BufferRegistration.accepts_requests?(parsed)
      assert BufferRegistration.accepts_requests?(BufferRegistration.release_holds(parsed))
    end

    test "the #{BufferRegistration.max_abandons()}th parse in a row ended without completion quarantines the buffer" do
      parse = fn registration, version ->
        registration
        |> BufferRegistration.await_snapshot(make_ref())
        |> BufferRegistration.begin_parse(version, 6, true)
      end

      {:retry, once} = registration_in(:idle) |> parse.(3) |> BufferRegistration.abandon_parse(3)
      assert once.phase == :idle
      {:quarantined, twice} = once |> parse.(4) |> BufferRegistration.abandon_parse(4)
      assert twice.phase == {:quarantined, 6}
      assert twice.strikes == 0

      {:ok, completed} = once |> parse.(4) |> BufferRegistration.complete_parse(4)
      assert completed.abandons == 0
    end
  end

  describe "time budgets" do
    test "a parse over its budget is a strike, and the strike that reaches the limit holds the buffer until a restart" do
      max = BufferRegistration.max_strikes()

      held =
        Enum.reduce(1..max, registration_in(:idle), fn strike, registration ->
          version = 10 + strike

          {:ok, stopped} =
            registration
            |> BufferRegistration.mark_dirty(6 + strike)
            |> BufferRegistration.await_snapshot(make_ref())
            |> BufferRegistration.begin_parse(version, 6 + strike, true)
            |> BufferRegistration.exceed_budget(version)

          assert stopped.strikes == strike
          assert BufferRegistration.quarantined?(stopped)
          refute BufferRegistration.pumpable?(stopped)

          if strike < max do
            assert stopped.phase == {:quarantined, 6 + strike}
            released = BufferRegistration.mark_dirty(stopped, 7 + strike)
            assert released.phase == :idle
            assert BufferRegistration.snapshot_cursor(released) == :full
            released
          else
            stopped
          end
        end)

      assert held.phase == {:quarantined, :until_restart}
      assert BufferRegistration.mark_dirty(held, 1_000).phase == {:quarantined, :until_restart}
    end

    test "only the parse in flight can run out of budget" do
      parsing = registration_in(:parsing)
      assert BufferRegistration.exceed_budget(parsing, 4) == :stale
      assert {:ok, _stopped} = BufferRegistration.exceed_budget(parsing, 3)
    end

    test "#{BufferRegistration.max_slow_requests()} slow requests in a row refuse requests, and an answer in between clears the count" do
      max = BufferRegistration.max_slow_requests()
      idle = registration_in(:idle)

      almost =
        Enum.reduce(1..(max - 1), idle, fn _slow, registration ->
          {:counted, counted} = BufferRegistration.exceed_request_budget(registration)
          counted
        end)

      assert almost.slow_requests == max - 1
      assert BufferRegistration.accepts_requests?(almost)

      answered = BufferRegistration.answer_request(almost)
      assert answered.slow_requests == 0
      {:counted, _again} = BufferRegistration.exceed_request_budget(answered)

      {:refused, refused} = BufferRegistration.exceed_request_budget(almost)
      refute BufferRegistration.accepts_requests?(refused)
      refute BufferRegistration.quarantined?(refused)

      # The parser lives on, so the buffer's parse state is kept, unlike a request death's restart.
      assert refused.synced_sequence == idle.synced_sequence
      refute refused.force_full?

      assert {:counted, ^refused} = BufferRegistration.exceed_request_budget(refused)

      released = BufferRegistration.release_holds(refused)
      assert BufferRegistration.accepts_requests?(released)
      assert released.slow_requests == 0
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

      :quarantined ->
        BufferRegistration.quarantine(idle, 6)

      :quarantined_until_restart ->
        held(idle)
    end
  end

  defp held(registration) do
    Enum.reduce(1..BufferRegistration.max_strikes(), registration, fn _strike, registration ->
      BufferRegistration.quarantine(registration, 6)
    end)
  end

  defp outcome(:pumpable?, registration), do: BufferRegistration.pumpable?(registration)
  defp outcome(:quarantined?, registration), do: BufferRegistration.quarantined?(registration)

  defp outcome(:synchronized?, registration),
    do: BufferRegistration.synchronized?(registration, 6)

  defp outcome(:mark_dirty_past_release, registration),
    do: BufferRegistration.mark_dirty(registration, 7).phase

  defp outcome(:mark_dirty_at_release, registration),
    do: BufferRegistration.mark_dirty(registration, 6).phase

  defp outcome(:quarantine, registration),
    do: BufferRegistration.quarantine(registration, 6).phase

  defp outcome(:restart, registration), do: BufferRegistration.restart(registration).phase

  defp outcome(:release_holds, registration),
    do: BufferRegistration.release_holds(registration).phase

  defp outcome(:accepts_requests?, registration),
    do: BufferRegistration.accepts_requests?(registration)

  defp outcome(:held?, registration), do: BufferRegistration.held?(registration)

  defp outcome(:refuse_requests, registration),
    do: BufferRegistration.refuse_requests(registration).phase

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

  defp outcome(:exceed_request_budget, registration) do
    {outcome, counted} = BufferRegistration.exceed_request_budget(registration)
    assert counted.phase == registration.phase
    outcome
  end

  defp outcome(:answer_request, registration),
    do: BufferRegistration.answer_request(registration).phase

  defp resolve(:same, registration), do: registration.phase
  defp resolve(:held, _registration), do: {:quarantined, :until_restart}
  defp resolve(expected, _registration), do: expected
end
