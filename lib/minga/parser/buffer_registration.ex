defmodule Minga.Parser.BufferRegistration do
  @moduledoc """
  Parser synchronization state for one registered editor buffer.

  All transitions live here so the manager remains the sole process owner while registration invariants stay explicit and independently testable.

  ## Quarantine

  When the parser dies or stalls on this buffer's parse, the buffer is quarantined: it is not parsed, it answers no requests, and it shows no highlights. The parser restarts for every other buffer, and the death does not count toward the limit that disables highlighting for the session. A quarantined buffer is parsed again on its next edit, a change newer than any the manager knew of when the buffer was quarantined, so repeating the work that killed the parser always needs the user to change the text.

  When the parser dies or stalls on a request for this buffer (indent, text objects, structural motions, symbols), the buffer's parses were fine, so it keeps its highlighting and is parsed again after the restart, but its requests are refused, answered `nil` without reaching the parser.

  ## The restart bound

  A hold lasts until the user runs `:parser-restart`, the buffer is registered again with another language, or it is closed; eviction never drops a held registration. Within one registration and between manual restarts:

    * its requests cause at most one restart, because the first request death refuses every later request;
    * its parses cause at most `max_strikes/0` restarts in a row: each parse death is a strike, only a completed parse clears the strikes, and the strike that reaches `max_strikes/0` holds the buffer out of parsing.

  So however fast the user types, one buffer's text can cost at most `max_strikes/0` restarts per run of fatal edits, plus one for its requests.

  A parse that the parser ends without a `parse_complete` is abandoned and parsed again from a full snapshot; `max_abandons/0` abandons in a row quarantine the buffer until its next edit, so that loop is bounded too.
  """

  alias Minga.Buffer.ChangeLog
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.EventCorrelation

  @max_strikes 3
  @max_abandons 2

  @typedoc """
  The synchronization phase.

    * `:idle`: nothing in flight; pumpable when dirty or when a full parse is required.
    * `{:awaiting_snapshot, token}`: a buffer snapshot was requested.
    * `{:parsing, version, sequence}`: the parse of `version`, reading through `sequence`, was written.
    * `{:quarantined, sequence}`: the parser died on this buffer's work; parsed again after a change past `sequence`.
    * `{:quarantined, :until_restart}`: the buffer reached `max_strikes/0`; parsed again only after a manual parser restart.
  """
  @type phase ::
          :idle
          | {:awaiting_snapshot, reference()}
          | {:parsing, pos_integer(), ChangeLog.sequence()}
          | {:quarantined, ChangeLog.sequence() | :until_restart}

  @enforce_keys [:id, :config, :generation]
  defstruct [
    :id,
    :config,
    :generation,
    label: nil,
    synced_sequence: 0,
    latest_dirty_sequence: 0,
    last_completed_version: 0,
    phase: :idle,
    force_full?: true,
    strikes: 0,
    abandons: 0,
    requests: :allowed
  ]

  @type t :: %__MODULE__{
          id: pos_integer(),
          config: BufferConfig.t(),
          generation: reference(),
          label: String.t() | nil,
          synced_sequence: ChangeLog.sequence(),
          latest_dirty_sequence: ChangeLog.sequence(),
          last_completed_version: non_neg_integer(),
          phase: phase(),
          force_full?: boolean(),
          strikes: non_neg_integer(),
          abandons: non_neg_integer(),
          requests: :allowed | :refused
        }

  @doc "Creates a registration that requires an initial full parse."
  @spec new(pos_integer(), BufferConfig.t(), reference(), String.t() | nil) :: t()
  def new(id, %BufferConfig{} = config, generation, label \\ nil) when is_reference(generation) do
    %__MODULE__{id: id, config: config, generation: generation, label: label}
  end

  @doc "Returns how many deaths in a row hold a buffer in quarantine until a manual restart."
  @spec max_strikes() :: pos_integer()
  def max_strikes, do: @max_strikes

  @doc "Returns how many parses in a row the parser may end without `parse_complete` before the buffer is quarantined."
  @spec max_abandons() :: pos_integer()
  def max_abandons, do: @max_abandons

  @doc "Replaces the name messages use for the buffer; a `nil` label keeps the current one."
  @spec relabel(t(), String.t() | nil) :: t()
  def relabel(%__MODULE__{} = registration, nil), do: registration
  def relabel(%__MODULE__{} = registration, label), do: %{registration | label: label}

  @doc "Records the newest observed buffer change sequence, releasing a quarantine the change passes."
  @spec mark_dirty(t(), ChangeLog.sequence()) :: t()
  def mark_dirty(%__MODULE__{phase: {:quarantined, threshold}} = registration, sequence)
      when is_integer(threshold) and sequence > threshold do
    %{
      registration
      | phase: :idle,
        force_full?: true,
        latest_dirty_sequence: max(sequence, registration.latest_dirty_sequence)
    }
  end

  def mark_dirty(%__MODULE__{} = registration, sequence) when sequence >= 0 do
    %{registration | latest_dirty_sequence: max(sequence, registration.latest_dirty_sequence)}
  end

  @doc "Returns whether an idle registration has synchronization work."
  @spec pumpable?(t()) :: boolean()
  def pumpable?(%__MODULE__{phase: :idle, force_full?: true}), do: true

  def pumpable?(%__MODULE__{phase: :idle} = registration) do
    registration.latest_dirty_sequence > registration.synced_sequence
  end

  def pumpable?(%__MODULE__{}), do: false

  @doc "Returns whether the parser died on this buffer's parse and the buffer is held out of parsing."
  @spec quarantined?(t()) :: boolean()
  def quarantined?(%__MODULE__{phase: {:quarantined, _release}}), do: true
  def quarantined?(%__MODULE__{}), do: false

  @doc "Returns whether a request for this buffer may reach the parser."
  @spec accepts_requests?(t()) :: boolean()
  def accepts_requests?(%__MODULE__{phase: {:quarantined, _release}}), do: false
  def accepts_requests?(%__MODULE__{requests: :refused}), do: false
  def accepts_requests?(%__MODULE__{requests: :allowed}), do: true

  @doc "Returns whether a parser death holds the buffer: quarantined, or its requests refused."
  @spec held?(t()) :: boolean()
  def held?(%__MODULE__{} = registration),
    do: quarantined?(registration) or registration.requests == :refused

  @doc "Refuses the buffer's requests after the parser died on one; its parses and highlighting are kept."
  @spec refuse_requests(t()) :: t()
  def refuse_requests(%__MODULE__{} = registration),
    do: %{restart(registration) | requests: :refused}

  @doc "Returns the cursor to request from the buffer."
  @spec snapshot_cursor(t()) :: :full | ChangeLog.sequence()
  def snapshot_cursor(%__MODULE__{force_full?: true}), do: :full
  def snapshot_cursor(%__MODULE__{synced_sequence: sequence}), do: sequence

  @doc "Marks an asynchronous snapshot request as in flight."
  @spec await_snapshot(t(), reference()) :: t()
  def await_snapshot(%__MODULE__{phase: :idle} = registration, token) when is_reference(token) do
    %{registration | phase: {:awaiting_snapshot, token}}
  end

  @doc "Marks a parser version and snapshot target as in flight."
  @spec begin_parse(t(), pos_integer(), ChangeLog.sequence(), boolean()) :: t()
  def begin_parse(%__MODULE__{} = registration, version, target_sequence, full?) do
    %{
      registration
      | phase: {:parsing, version, target_sequence},
        force_full?: registration.force_full? and not full?
    }
  end

  @doc "Completes an unchanged snapshot without parser emission."
  @spec complete_unchanged(t(), ChangeLog.sequence()) :: t()
  def complete_unchanged(%__MODULE__{} = registration, sequence) do
    %{registration | phase: :idle, synced_sequence: sequence}
  end

  @doc "Completes only the matching parser version and clears the buffer's strikes."
  @spec complete_parse(t(), pos_integer()) :: {:ok, t()} | :stale
  def complete_parse(%__MODULE__{phase: {:parsing, version, target}} = registration, version) do
    {:ok,
     %{
       registration
       | phase: :idle,
         synced_sequence: target,
         last_completed_version: version,
         force_full?: false,
         strikes: 0,
         abandons: 0
     }}
  end

  def complete_parse(%__MODULE__{}, _version), do: :stale

  @doc """
  Ends the parse of `version` that the parser finished without a `parse_complete`, such as an edit it could not decode.

  The registration requires a fresh full parse, which always completes. The `max_abandons/0`-th abandon in a row quarantines the buffer until its next edit instead, so a parser that keeps ending parses early cannot loop.
  """
  @spec abandon_parse(t(), pos_integer()) :: {:ok, t()} | :stale
  def abandon_parse(%__MODULE__{phase: {:parsing, version, _target}} = registration, version) do
    abandons = registration.abandons + 1
    restarted = %{restart(registration) | abandons: abandons}

    if abandons >= @max_abandons,
      do: {:ok, %{restarted | phase: {:quarantined, registration.latest_dirty_sequence}}},
      else: {:ok, restarted}
  end

  def abandon_parse(%__MODULE__{}, _version), do: :stale

  @doc """
  Quarantines the registration after the parser died on its work, which read the buffer through `sequence`.

  The release threshold is the newest change the manager knows of, so an edit made while the fatal parse ran does not release it: only a later edit does.
  """
  @spec quarantine(t(), ChangeLog.sequence()) :: t()
  def quarantine(%__MODULE__{} = registration, sequence) when sequence >= 0 do
    strikes = registration.strikes + 1

    release =
      if strikes >= @max_strikes,
        do: :until_restart,
        else: max(sequence, registration.latest_dirty_sequence)

    %{
      restart(registration)
      | phase: {:quarantined, release},
        strikes: strikes
    }
  end

  @doc """
  Releases every hold for a manual parser restart: a quarantine and a refusal of requests.

  Strikes are kept, so another parse death holds the buffer again at once.
  """
  @spec release_holds(t()) :: t()
  def release_holds(%__MODULE__{phase: {:quarantined, _release}} = registration),
    do: %{restart(registration) | phase: :idle, requests: :allowed, abandons: 0}

  def release_holds(%__MODULE__{} = registration), do: %{registration | requests: :allowed}

  @doc "Returns whether the parser is synchronized through the required buffer sequence."
  @spec synchronized?(t(), ChangeLog.sequence()) :: boolean()
  def synchronized?(%__MODULE__{phase: :idle, synced_sequence: synced}, required_sequence) do
    synced >= required_sequence
  end

  def synchronized?(%__MODULE__{}, _required_sequence), do: false

  @doc "Returns the correlation to publish for an admitted parser event."
  @spec correlation_for(t(), pos_integer() | :unversioned) :: {:ok, EventCorrelation.t()} | :stale
  def correlation_for(
        %__MODULE__{phase: {:parsing, version, target}, generation: gen},
        :unversioned
      ) do
    {:ok, EventCorrelation.new(gen, version, target)}
  end

  def correlation_for(%__MODULE__{} = registration, :unversioned) do
    {:ok, completed_correlation(registration)}
  end

  def correlation_for(
        %__MODULE__{phase: {:parsing, version, target}, generation: gen},
        version
      ) do
    {:ok, EventCorrelation.new(gen, version, target)}
  end

  def correlation_for(%__MODULE__{last_completed_version: version} = registration, version)
      when version > 0 do
    {:ok, completed_correlation(registration)}
  end

  def correlation_for(%__MODULE__{}, _version), do: :stale

  @doc "Returns the correlation of the most recently completed parse, which read the buffer through `synced_sequence`."
  @spec completed_correlation(t()) :: EventCorrelation.t()
  def completed_correlation(%__MODULE__{} = registration) do
    EventCorrelation.new(
      registration.generation,
      registration.last_completed_version,
      registration.synced_sequence
    )
  end

  @doc """
  Returns the correlation of the empty highlight a quarantined buffer shows.

  Its version is 0, which a restarted parser's presentation accepts, and its sequence is the newest change the manager knows of, so the empty highlight is not older than the text on screen.
  """
  @spec quarantine_correlation(t()) :: EventCorrelation.t()
  def quarantine_correlation(%__MODULE__{} = registration) do
    EventCorrelation.new(registration.generation, 0, registration.latest_dirty_sequence)
  end

  @doc "Resets volatile parser state and requires a fresh full snapshot; a quarantine stays in place."
  @spec restart(t()) :: t()
  def restart(%__MODULE__{phase: {:quarantined, _release} = phase} = registration),
    do: %{reset_parser_state(registration) | phase: phase}

  def restart(%__MODULE__{} = registration),
    do: %{reset_parser_state(registration) | phase: :idle}

  @spec reset_parser_state(t()) :: t()
  defp reset_parser_state(registration) do
    %{registration | synced_sequence: 0, last_completed_version: 0, force_full?: true}
  end
end
