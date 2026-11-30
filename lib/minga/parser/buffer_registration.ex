defmodule Minga.Parser.BufferRegistration do
  @moduledoc """
  Parser synchronization state for one registered editor buffer.

  All transitions live here so the manager remains the sole process owner while registration invariants stay explicit and independently testable.

  ## Syntax off

  A buffer the parser cannot handle loses only its own syntax colors: its registration turns syntax off. Three things do that, and one is enough evidence that the parser cannot handle the file:

    * a parse that runs past its time budget (`Minga.Parser.Budgets`), which the parser stops while it stays alive;
    * a parser death or stall while it parses the buffer;
    * the `max_abandons/0`-th parse in a row that the parser ends without a `parse_complete`.

  A buffer with syntax off is not parsed and answers no requests, so repeating the work that failed never costs another budget or another restart. An edit does not turn syntax back on: every edit of a huge file would hold the parser for its full budget again. A new registration does, because it starts with syntax on, and so does a manual parser restart (`turn_syntax_on/1`). The editor registers a buffer only on file events: opening it, `:reload-highlights`, a file type change, or a new path.
  """

  alias Minga.Buffer.ChangeLog
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.EventCorrelation

  @max_abandons 2

  @typedoc """
  The synchronization phase.

    * `:idle`: nothing in flight; pumpable when dirty or when a full parse is required.
    * `{:awaiting_snapshot, token}`: a buffer snapshot was requested.
    * `{:parsing, version, sequence}`: the parse of `version`, reading through `sequence`, was written.
    * `:syntax_off`: the parser could not handle this buffer; it is not parsed until it is registered again or the parser is restarted by hand.
  """
  @type phase ::
          :idle
          | {:awaiting_snapshot, reference()}
          | {:parsing, pos_integer(), ChangeLog.sequence()}
          | :syntax_off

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
    abandons: 0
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
          abandons: non_neg_integer()
        }

  @typedoc "What ending a parse without `parse_complete` did: parse again from a full snapshot, or turn syntax off."
  @type abandon_outcome :: {:retry, t()} | {:syntax_off, t()} | :stale

  @doc "Creates a registration that requires an initial full parse."
  @spec new(pos_integer(), BufferConfig.t(), reference(), String.t() | nil) :: t()
  def new(id, %BufferConfig{} = config, generation, label \\ nil) when is_reference(generation) do
    %__MODULE__{id: id, config: config, generation: generation, label: label}
  end

  @doc "Returns how many parses in a row the parser may end without `parse_complete` before the buffer's syntax is turned off."
  @spec max_abandons() :: pos_integer()
  def max_abandons, do: @max_abandons

  @doc "Replaces the name messages use for the buffer; a `nil` label keeps the current one."
  @spec relabel(t(), String.t() | nil) :: t()
  def relabel(%__MODULE__{} = registration, nil), do: registration
  def relabel(%__MODULE__{} = registration, label), do: %{registration | label: label}

  @doc "Records the newest observed buffer change sequence. It does not turn syntax back on."
  @spec mark_dirty(t(), ChangeLog.sequence()) :: t()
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

  @doc "Returns whether the parser could not handle this buffer, so it is not parsed and shows no syntax colors."
  @spec syntax_off?(t()) :: boolean()
  def syntax_off?(%__MODULE__{phase: :syntax_off}), do: true
  def syntax_off?(%__MODULE__{}), do: false

  @doc """
  Returns whether a request for this buffer may reach the parser.

  A buffer with syntax off has no tree in the parser. Every other request waits for the parse that synchronizes it.
  """
  @spec accepts_requests?(t()) :: boolean()
  def accepts_requests?(%__MODULE__{phase: :syntax_off}), do: false
  def accepts_requests?(%__MODULE__{}), do: true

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

  @doc "Completes only the matching parser version and clears the count of abandoned parses."
  @spec complete_parse(t(), pos_integer()) :: {:ok, t()} | :stale
  def complete_parse(%__MODULE__{phase: {:parsing, version, target}} = registration, version) do
    {:ok,
     %{
       registration
       | phase: :idle,
         synced_sequence: target,
         last_completed_version: version,
         force_full?: false,
         abandons: 0
     }}
  end

  def complete_parse(%__MODULE__{}, _version), do: :stale

  @doc """
  Ends the parse of `version` that the parser finished without a `parse_complete`, such as an edit it could not decode.

  The registration requires a fresh full parse, which always completes. The `max_abandons/0`-th abandon in a row turns syntax off instead, so a parser that keeps ending parses early cannot loop.
  """
  @spec abandon_parse(t(), pos_integer()) :: abandon_outcome()
  def abandon_parse(%__MODULE__{phase: {:parsing, version, _target}} = registration, version) do
    abandons = registration.abandons + 1
    restarted = %{restart(registration) | abandons: abandons}

    if abandons >= @max_abandons,
      do: {:syntax_off, %{restarted | phase: :syntax_off}},
      else: {:retry, restarted}
  end

  def abandon_parse(%__MODULE__{}, _version), do: :stale

  @doc """
  Turns syntax off after the parser stopped its parse of `version` for running past the time budget.

  Only the parse in flight can be stopped; any other version is stale.
  """
  @spec exceed_budget(t(), pos_integer()) :: {:ok, t()} | :stale
  def exceed_budget(%__MODULE__{phase: {:parsing, version, _target}} = registration, version),
    do: {:ok, turn_syntax_off(registration)}

  def exceed_budget(%__MODULE__{}, _version), do: :stale

  @doc "Turns syntax off after the parser died or stalled on this buffer's parse, from any phase."
  @spec turn_syntax_off(t()) :: t()
  def turn_syntax_off(%__MODULE__{} = registration),
    do: %{reset_parser_state(registration) | phase: :syntax_off}

  @doc """
  Turns syntax back on for a new registration with the same configuration, or a manual parser restart.

  The registration requires a fresh full parse and forgets its abandoned parses, as a new registration does. A registration with syntax on is unchanged.
  """
  @spec turn_syntax_on(t()) :: t()
  def turn_syntax_on(%__MODULE__{phase: :syntax_off} = registration),
    do: %{reset_parser_state(registration) | phase: :idle, abandons: 0}

  def turn_syntax_on(%__MODULE__{} = registration), do: registration

  @doc """
  Returns whether the parser is synchronized through the required buffer sequence.

  A registration that still needs its full parse is not synchronized at any sequence. A new registration, one registered again, and one restarted have no tree in the parser until that parse completes, so a request must wait for it. Without this, `synced_sequence` 0 satisfies a request on an unedited buffer, and while another buffer holds parse admission the request reaches the parser before the buffer's tree does and is answered `nil`.
  """
  @spec synchronized?(t(), ChangeLog.sequence()) :: boolean()
  def synchronized?(
        %__MODULE__{phase: :idle, force_full?: false, synced_sequence: synced},
        required_sequence
      ) do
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

  @doc "Resets volatile parser state and requires a fresh full snapshot; syntax off stays in place."
  @spec restart(t()) :: t()
  def restart(%__MODULE__{phase: :syntax_off} = registration),
    do: reset_parser_state(registration)

  def restart(%__MODULE__{} = registration),
    do: %{reset_parser_state(registration) | phase: :idle}

  @spec reset_parser_state(t()) :: t()
  defp reset_parser_state(registration) do
    %{registration | synced_sequence: 0, last_completed_version: 0, force_full?: true}
  end
end
