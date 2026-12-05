defmodule MingaEditor.MacroRecorder do
  @moduledoc """
  Records and replays named macros containing keys and input cancellations.

  The `phase` carries exactly one active lifecycle, while replay can preserve a post-replay recording phase that is restored after the outermost replay returns normally.
  """

  alias MingaEditor.Recorder.ReplayPhase

  defstruct phase: :idle,
            replay_aborted: false,
            registers: %{},
            last_register: nil

  @type key :: {non_neg_integer(), non_neg_integer()}
  @type step :: key() | :cancel_pending

  @type post_phase :: :idle | {:recording, String.t(), [step()]}
  @type phase ::
          :idle | {:recording, String.t(), [step()]} | {:replaying, pos_integer(), post_phase()}

  @type t :: %__MODULE__{
          phase: phase(),
          replay_aborted: boolean(),
          registers: %{String.t() => [step()]},
          last_register: String.t() | nil
        }

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @spec start_recording(t(), String.t()) :: t()
  def start_recording(%__MODULE__{phase: {:replaying, depth, _post}} = rec, register)
      when is_binary(register) do
    %{rec | phase: {:replaying, depth, {:recording, register, []}}, last_register: register}
  end

  def start_recording(%__MODULE__{} = rec, register) when is_binary(register) do
    %{rec | phase: {:recording, register, []}, last_register: register}
  end

  @spec record_step(t(), step()) :: t()
  def record_step(%__MODULE__{phase: {:recording, reg, steps}} = rec, step) do
    %{rec | phase: {:recording, reg, [step | steps]}}
  end

  def record_step(%__MODULE__{} = rec, _step), do: rec

  @spec stop_recording(t()) :: t()
  def stop_recording(%__MODULE__{phase: {:recording, reg, keys}} = rec) do
    %{rec | phase: :idle, registers: Map.put(rec.registers, reg, Enum.reverse(keys))}
  end

  def stop_recording(%__MODULE__{phase: {:replaying, depth, {:recording, reg, keys}}} = rec) do
    %{
      rec
      | phase: {:replaying, depth, :idle},
        registers: Map.put(rec.registers, reg, Enum.reverse(keys))
    }
  end

  def stop_recording(%__MODULE__{} = rec), do: rec

  @spec put_macro(t(), String.t(), [step()]) :: t()
  def put_macro(%__MODULE__{} = rec, register, keys) when is_binary(register) and is_list(keys) do
    %{rec | registers: Map.put(rec.registers, register, keys)}
  end

  @spec get_macro(t(), String.t()) :: [step()] | nil
  def get_macro(%__MODULE__{registers: regs}, register) do
    Map.get(regs, register)
  end

  @spec recording?(t()) :: {true, String.t()} | false
  def recording?(%__MODULE__{phase: {:recording, reg, _keys}}), do: {true, reg}

  def recording?(%__MODULE__{phase: {:replaying, _depth, {:recording, reg, _keys}}}),
    do: {true, reg}

  def recording?(%__MODULE__{}), do: false

  @spec replaying?(t()) :: boolean()
  def replaying?(%__MODULE__{phase: phase}), do: ReplayPhase.active?(phase)

  @spec start_replay(t()) :: t()
  def start_replay(%__MODULE__{phase: phase} = rec) do
    %{rec | phase: ReplayPhase.start(phase)}
  end

  @spec stop_replay(t()) :: t()
  def stop_replay(%__MODULE__{phase: phase} = rec) do
    phase = ReplayPhase.stop(phase)
    %{rec | phase: phase, replay_aborted: ReplayPhase.active?(phase) and rec.replay_aborted}
  end

  @doc "Stops the remaining steps of this replay and all enclosing replays."
  @spec abort_replay(t()) :: t()
  def abort_replay(%__MODULE__{phase: {:replaying, _, _}} = rec),
    do: %{rec | replay_aborted: true}

  def abort_replay(%__MODULE__{} = rec), do: rec

  @spec replay_aborted?(t()) :: boolean()
  def replay_aborted?(%__MODULE__{replay_aborted: aborted}), do: aborted

  @spec select_replay_register(t(), String.t()) :: t()
  def select_replay_register(%__MODULE__{} = rec, register) when is_binary(register) do
    %{rec | last_register: register}
  end

  @spec last_register(t()) :: String.t() | nil
  def last_register(%__MODULE__{last_register: register}), do: register
end
