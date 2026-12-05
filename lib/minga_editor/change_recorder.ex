defmodule MingaEditor.ChangeRecorder do
  @moduledoc """
  Records editing keys or a resolved editing action for dot repeat.

  The `phase` carries exactly one active lifecycle, while replay can preserve a post-replay recording phase that is restored after the outermost replay returns normally.
  """

  alias MingaEditor.Recorder.ReplayPhase

  defstruct phase: :idle,
            replay_aborted: false,
            pending_keys: [],
            last_change: nil,
            revision: 0

  @type key :: {non_neg_integer(), non_neg_integer()}
  @type shift_direction :: :indent | :dedent
  @type change ::
          [key()]
          | {:review, :keep | :reject, pos_integer()}
          | {:visual_shift, shift_direction(), pos_integer()}

  @type post_phase :: :idle | {:recording, [key()]}
  @type phase :: :idle | {:recording, [key()]} | {:replaying, pos_integer(), post_phase()}

  @type t :: %__MODULE__{
          phase: phase(),
          replay_aborted: boolean(),
          pending_keys: [key()],
          last_change: change() | nil,
          revision: non_neg_integer()
        }

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @spec start_recording(t()) :: t()
  def start_recording(%__MODULE__{phase: {:replaying, depth, _post}, pending_keys: pending} = rec) do
    %{rec | phase: {:replaying, depth, {:recording, pending}}, pending_keys: []}
  end

  def start_recording(%__MODULE__{pending_keys: pending} = rec) do
    %{rec | phase: {:recording, pending}, pending_keys: []}
  end

  @spec start_recording_if_not(t()) :: t()
  def start_recording_if_not(%__MODULE__{phase: {:recording, _keys}} = rec), do: rec

  def start_recording_if_not(%__MODULE__{phase: {:replaying, _depth, {:recording, _keys}}} = rec),
    do: rec

  def start_recording_if_not(%__MODULE__{} = rec), do: start_recording(rec)

  @spec buffer_pending_key(t(), key()) :: t()
  def buffer_pending_key(%__MODULE__{} = rec, key) do
    %{rec | pending_keys: [key | rec.pending_keys]}
  end

  @spec clear_pending(t()) :: t()
  def clear_pending(%__MODULE__{} = rec) do
    %{rec | pending_keys: []}
  end

  @spec record_key(t(), key()) :: t()
  def record_key(%__MODULE__{phase: {:recording, keys}} = rec, key) do
    %{rec | phase: {:recording, [key | keys]}}
  end

  def record_key(%__MODULE__{} = rec, _key), do: rec

  @spec stop_recording(t()) :: t()
  def stop_recording(%__MODULE__{phase: {:recording, keys}} = rec) do
    put_change(%{rec | phase: :idle}, :lists.reverse(keys, []))
  end

  def stop_recording(%__MODULE__{phase: {:replaying, depth, {:recording, keys}}} = rec) do
    put_change(%{rec | phase: {:replaying, depth, :idle}}, :lists.reverse(keys, []))
  end

  def stop_recording(%__MODULE__{} = rec), do: rec

  @spec cancel_recording(t()) :: t()
  def cancel_recording(%__MODULE__{phase: {:replaying, depth, _post}} = rec) do
    %{rec | phase: {:replaying, depth, :idle}, pending_keys: []}
  end

  def cancel_recording(%__MODULE__{} = rec) do
    %{rec | phase: :idle, pending_keys: []}
  end

  @spec get_last_change(t()) :: change() | nil
  def get_last_change(%__MODULE__{last_change: lc}), do: lc

  @spec record_review(t(), :keep | :reject, pos_integer()) :: t()
  def record_review(%__MODULE__{} = rec, decision, count) do
    settled = cancel_recording(rec)
    put_change(%{settled | pending_keys: rec.pending_keys}, {:review, decision, count})
  end

  @doc "Records a completed visual shift by its resolved number of lines, not its motions."
  @spec record_visual_shift(t(), shift_direction(), pos_integer()) :: t()
  def record_visual_shift(%__MODULE__{} = rec, direction, line_count) do
    rec
    |> cancel_recording()
    |> put_change({:visual_shift, direction, line_count})
  end

  @spec put_change(t(), change()) :: t()
  defp put_change(rec, change),
    do: %{rec | last_change: change, revision: rec.revision + 1}

  @spec start_replay(t()) :: t()
  # Each recorder remains the sole writer of its struct after sharing the phase calculation.
  # ex_dna:disable-for-next-line
  def start_replay(%__MODULE__{phase: phase} = rec) do
    %{rec | phase: ReplayPhase.start(phase)}
  end

  @spec stop_replay(t()) :: t()
  def stop_replay(%__MODULE__{phase: phase} = rec) do
    phase = ReplayPhase.stop(phase)
    %{rec | phase: phase, replay_aborted: ReplayPhase.active?(phase) and rec.replay_aborted}
  end

  @doc "Stops the remaining keys in this replay and all enclosing dot replays."
  @spec abort_replay(t()) :: t()
  def abort_replay(%__MODULE__{} = rec), do: %{rec | replay_aborted: replaying?(rec)}

  @spec replay_aborted?(t()) :: boolean()
  def replay_aborted?(%__MODULE__{replay_aborted: aborted}), do: aborted

  @spec recording?(t()) :: boolean()
  def recording?(%__MODULE__{phase: {:recording, _keys}}), do: true
  def recording?(%__MODULE__{phase: {:replaying, _depth, {:recording, _keys}}}), do: true
  def recording?(%__MODULE__{}), do: false

  @spec replaying?(t()) :: boolean()
  def replaying?(%__MODULE__{phase: phase}), do: ReplayPhase.active?(phase)

  @spec replace_count([key()], non_neg_integer() | nil) :: [key()]
  def replace_count(keys, nil), do: keys
  def replace_count(keys, 1), do: strip_count(keys)

  def replace_count(keys, new_count) when is_integer(new_count) and new_count > 0 do
    stripped = strip_count(keys)
    digit_keys = count_to_digit_keys(new_count)
    digit_keys ++ stripped
  end

  @spec strip_count([key()]) :: [key()]
  defp strip_count(keys) do
    case strip_leading_digits(keys) do
      [{?", 0} = quote, register | rest] ->
        [quote, register | strip_count(rest)]

      rest ->
        rest
    end
  end

  defp strip_leading_digits([{digit, 0} | rest]) when digit in ?0..?9 do
    strip_leading_digits(rest)
  end

  defp strip_leading_digits(keys), do: keys

  defp count_to_digit_keys(n) when is_integer(n) and n > 0 do
    n
    |> Integer.to_string()
    |> String.to_charlist()
    |> Enum.map(fn digit_char -> {digit_char, 0} end)
  end
end
