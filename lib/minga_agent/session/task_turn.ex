defmodule MingaAgent.Session.TaskTurn do
  @moduledoc "A bounded observation of one admitted task request, never a later turn."

  alias MingaAgent.WorkingFolder
  alias MingaAgent.Event.ToolEnd
  alias MingaAgent.Tool.Output

  @limit 16_384
  @max_checks 32
  @no_checks %{passed: 0, failed: 0, observations: []}

  @type target :: {pid(), String.t(), WorkingFolder.launch_selection()}
  @type tool_result :: %{name: String.t(), outcome: atom(), result: String.t()}
  @type checks :: %{
          passed: non_neg_integer(),
          failed: non_neg_integer(),
          observations: [%{outcome: atom(), exit_code: integer() | nil}]
        }
  @type result ::
          {:done, String.t(), [tool_result()], checks(), boolean()}
          | {:failed | :stopped, String.t(), boolean()}
  @type t :: %__MODULE__{
          recipient: pid(),
          handle: String.t(),
          request_id: String.t(),
          bytes: non_neg_integer(),
          chunks: [String.t()],
          tools: [tool_result()],
          checks: checks(),
          truncated: boolean()
        }
  @enforce_keys [:recipient, :handle, :request_id]
  defstruct @enforce_keys ++
              [bytes: 0, chunks: [], tools: [], checks: @no_checks, truncated: false]

  @spec accepted(target(), String.t()) :: t()
  def accepted({recipient, handle, _launch}, request_id) do
    send(recipient, {:task_turn_accepted, self(), handle, request_id})
    %__MODULE__{recipient: recipient, handle: handle, request_id: request_id}
  end

  @spec append(t(), binary()) :: t()
  def append(%__MODULE__{truncated: true} = turn, _delta), do: turn
  def append(%__MODULE__{} = turn, ""), do: turn

  def append(%__MODULE__{} = turn, delta) do
    {text, truncated} = clip(delta, @limit - turn.bytes)

    %{
      turn
      | chunks: [text | turn.chunks],
        bytes: turn.bytes + byte_size(text),
        truncated: truncated
    }
  end

  @doc "Keeps a tool owner's terminal result distinct from text written by the model."
  @spec observe_tool(t(), ToolEnd.t()) :: t()
  def observe_tool(%__MODULE__{} = turn, %ToolEnd{} = event) do
    turn
    |> observe_check(event)
    |> retain_tool_text(event.name, event.outcome, event.result)
  end

  @spec observe_check(t(), ToolEnd.t()) :: t()
  defp observe_check(
         %{checks: checks} = turn,
         %ToolEnd{name: "shell", output: %Output{job_verdict: {outcome, code}}}
       ) do
    bucket = if outcome == :completed and code == 0, do: :passed, else: :failed

    observations =
      if checks.passed + checks.failed < @max_checks,
        do: [%{outcome: outcome, exit_code: code} | checks.observations],
        else: checks.observations

    checks = checks |> Map.update!(bucket, &(&1 + 1)) |> Map.put(:observations, observations)
    %{turn | checks: checks}
  end

  defp observe_check(turn, _event), do: turn

  @spec retain_tool_text(t(), String.t(), atom(), String.t()) :: t()
  defp retain_tool_text(%{truncated: true} = turn, _name, _outcome, _result), do: turn

  defp retain_tool_text(turn, name, outcome, result) do
    # Charge metadata too, so many small or empty tool results cannot evade the bound.
    overhead = byte_size(name) + 32
    remaining = @limit - turn.bytes - overhead

    if remaining < 0 do
      %{turn | truncated: true}
    else
      {text, truncated} = clip(result, remaining)
      tool = %{name: name, outcome: outcome, result: text}

      %{
        turn
        | tools: [tool | turn.tools],
          bytes: turn.bytes + overhead + byte_size(text),
          truncated: truncated
      }
    end
  end

  @spec settle(t(), :done | :failed | :stopped, String.t() | nil) :: :ok
  def settle(%__MODULE__{} = turn, state, reason) do
    result =
      if state == :done do
        checks = Map.update!(turn.checks, :observations, &Enum.reverse/1)

        {:done, turn.chunks |> Enum.reverse() |> IO.iodata_to_binary(), Enum.reverse(turn.tools),
         checks, turn.truncated}
      else
        failure(state, reason)
      end

    send(turn.recipient, {:task_turn_completed, self(), turn.handle, turn.request_id, result})
    :ok
  end

  @spec failure(:failed | :stopped, String.t()) :: result()
  def failure(state, reason) do
    {text, truncated} = clip(reason, @limit)
    {state, text, truncated}
  end

  @spec clip(binary(), non_neg_integer()) :: {String.t(), boolean()}
  defp clip(text, limit) do
    # Limit before repairing provider bytes, then limit again if replacement characters grew it.
    prefix = if byte_size(text) > limit, do: String.byte_slice(text, 0, limit), else: text
    valid = if String.valid?(prefix), do: prefix, else: String.replace_invalid(prefix)
    kept = if byte_size(valid) > limit, do: String.byte_slice(valid, 0, limit), else: valid
    truncated = byte_size(text) > limit or byte_size(valid) > limit

    {if(:binary.referenced_byte_size(kept) > @limit, do: :binary.copy(kept), else: kept),
     truncated}
  end
end
