defmodule MingaAgent.ToolCall do
  @moduledoc """
  A single tool call in the agent conversation.

  Tracks the tool's identity (id, name, args), its execution lifecycle
  (status, result, error state, timing), and display state (collapsed).

  Mutation methods live here so consumers don't scatter `%{tc | ...}`
  updates across 11 files. Each method encodes a domain transition:
  `complete/2` records success, while failure, denial, cancellation and approval
  expiry retain distinct terminal facts. Ordinary late events never reopen a call.
  """

  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.Tool.Output

  @typedoc "Tool call execution status."
  @type status :: :running | :complete | :denied | :cancelled | :error
  @type outcome :: :complete | :denied | :cancelled | :error
  @type terminal_reason :: :approval_timeout | :no_working_folder | nil

  @typedoc "Exact historical file receipt for a successfully committed tool occurrence."
  @type source :: %{identity: MingaAgent.Session.FileChange.identity(), path: String.t()}

  defguardp valid_terminal_outcome?(outcome, reason)
            when (is_nil(reason) and outcome in [:complete, :denied, :cancelled, :error]) or
                   (outcome == :error and reason == :approval_timeout) or
                   (outcome == :denied and reason == :no_working_folder)

  @typedoc "Scope that auto-approved this tool call."
  @type auto_approved_scope :: :session | :turn

  @typedoc "A tool call."
  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          args: map(),
          invocation_key: MingaAgent.Tool.Invocation.key() | nil,
          source: source() | nil,
          status: status(),
          terminal_reason: terminal_reason(),
          recovery_text: String.t() | nil,
          result: String.t(),
          output: Output.t() | nil,
          is_error: boolean(),
          collapsed: boolean(),
          auto_approved_scope: auto_approved_scope() | nil,
          preview: Preview.t() | nil,
          started_at: integer() | nil,
          duration_ms: non_neg_integer() | nil
        }

  @enforce_keys [:id, :name]
  defstruct id: nil,
            name: nil,
            args: %{},
            invocation_key: nil,
            source: nil,
            status: :running,
            terminal_reason: nil,
            recovery_text: nil,
            result: "",
            output: nil,
            is_error: false,
            collapsed: true,
            auto_approved_scope: nil,
            preview: nil,
            started_at: nil,
            duration_ms: nil

  @doc "Creates a running tool call, optionally linked to its live invocation."
  @spec new(String.t(), String.t(), map(), MingaAgent.Tool.Invocation.key() | nil) :: t()
  def new(id, name, args \\ %{}, invocation_key \\ nil) when is_binary(id) and is_binary(name) do
    %__MODULE__{
      id: id,
      name: name,
      args: args,
      invocation_key: invocation_key,
      started_at: System.monotonic_time(:millisecond)
    }
  end

  @doc false
  @spec restore(keyword()) :: t()
  def restore(attrs) when is_list(attrs), do: struct!(__MODULE__, attrs)

  @doc "Binds the admitted file receipt to its exact completed invocation."
  @spec bind_source(t(), source() | nil) :: t()
  def bind_source(
        %__MODULE__{status: :complete, invocation_key: identity, source: nil} = tc,
        %{identity: identity, path: path} = source
      )
      when is_tuple(identity) and is_binary(path) and byte_size(path) > 0,
      do: %{tc | source: source}

  def bind_source(%__MODULE__{} = tc, _source), do: tc

  @doc "Starts elapsed timing at the exact authorized approval decision, before work resumes."
  @spec approve_execution(t()) :: t()
  def approve_execution(%__MODULE__{status: :running} = tc),
    do: %{tc | started_at: System.monotonic_time(:millisecond)}

  def approve_execution(%__MODULE__{status: status} = tc)
      when status in [:complete, :denied, :cancelled, :error], do: tc

  @doc "Records successful completion without reopening a terminal call."
  @spec complete(t(), String.t(), Output.t() | nil) :: t()
  def complete(tc, result, output \\ nil), do: finish(tc, :complete, nil, result, output)

  @doc "Records an execution failure without inventing its cause."
  @spec error(t(), String.t(), Output.t() | nil) :: t()
  def error(tc, result, output \\ nil), do: finish(tc, :error, nil, result, output)

  @doc "Records a known pre-execution refusal."
  @spec deny(t(), String.t(), Output.t() | nil) :: t()
  def deny(tc, result, output \\ nil), do: finish(tc, :denied, nil, result, output)

  @doc "Records that a call could not start because the conversation has no working folder."
  @spec refuse_without_folder(t(), String.t(), Output.t() | nil, String.t() | nil) :: t()
  def refuse_without_folder(tc, result, output \\ nil, authored_text \\ nil),
    do: finish(tc, :denied, :no_working_folder, result, output, authored_text)

  @doc "Returns the exact authored text for this folder-blocked call, if known."
  @spec recovery_text(t()) :: String.t() | nil
  def recovery_text(%__MODULE__{status: :denied, terminal_reason: :no_working_folder} = tc),
    do: tc.recovery_text

  def recovery_text(%__MODULE__{}), do: nil

  @doc "Records known cancellation, not an indeterminate admitted effect."
  @spec cancel(t(), String.t(), Output.t() | nil) :: t()
  def cancel(tc, result, output \\ nil), do: finish(tc, :cancelled, nil, result, output)

  @doc "Records approval expiry as an error without an execution duration."
  @spec expire_approval(t(), String.t(), Output.t() | nil) :: t()
  def expire_approval(tc, result, output \\ nil),
    do: finish(tc, :error, :approval_timeout, result, output)

  @doc "Records uncertain result persistence, not an invented execution outcome or duration."
  @spec result_persistence_failed(t(), String.t(), Output.t() | nil) :: t()
  def result_persistence_failed(%__MODULE__{status: :running} = tc, explanation, output)
      when is_binary(explanation) and (is_struct(output, Output) or is_nil(output)) do
    %{
      tc
      | status: :error,
        terminal_reason: nil,
        result: explanation,
        output: output,
        is_error: true,
        collapsed: true,
        duration_ms: nil
    }
  end

  def result_persistence_failed(%__MODULE__{status: status} = tc, _explanation, _output)
      when status in [:complete, :denied, :cancelled, :error], do: tc

  @doc "Marks interrupted execution as uncertain, preserving captured output and expansion."
  @spec abort(t()) :: t()
  def abort(%__MODULE__{status: :running} = tc) do
    %{
      tc
      | status: :error,
        terminal_reason: nil,
        result: aborted_text(tc.result),
        is_error: true,
        duration_ms: terminal_duration(tc, :error, nil)
    }
  end

  def abort(%__MODULE__{status: status} = tc)
      when status in [:complete, :denied, :cancelled, :error],
      do: tc

  @doc """
  Marks a call the user stopped mid-run: it is cancelled, not failed, and keeps its captured output and expansion. Its outcome may still be uncertain; the transcript says it was stopped.
  """
  @spec stop(t()) :: t()
  def stop(%__MODULE__{status: :running} = tc) do
    %{
      tc
      | status: :cancelled,
        terminal_reason: nil,
        result: stopped_text(tc.result),
        is_error: true,
        duration_ms: terminal_duration(tc, :cancelled, nil)
    }
  end

  def stop(%__MODULE__{status: status} = tc)
      when status in [:complete, :denied, :cancelled, :error],
      do: tc

  @doc """
  Marks a running call the user stopped with the result it ends with, for a call whose outcome is certain: a file edit dropped while it waited for the user to save was never made.
  """
  @spec stop(t(), String.t()) :: t()
  def stop(%__MODULE__{status: :running} = tc, result) when is_binary(result) do
    %{
      tc
      | status: :cancelled,
        terminal_reason: nil,
        result: result,
        is_error: true,
        duration_ms: terminal_duration(tc, :cancelled, nil)
    }
  end

  def stop(%__MODULE__{} = tc, _result), do: stop(tc)

  defp stopped_text(""), do: "stopped"
  defp stopped_text(partial), do: "stopped\n\n" <> partial

  defp aborted_text(""), do: "aborted"
  defp aborted_text(partial), do: "aborted\n\n" <> partial

  @doc "Installs explicitly reconciled durable truth, preserving display state."
  @spec reconcile(t(), outcome(), terminal_reason(), String.t(), Output.t() | nil) :: t()
  @spec reconcile(
          t(),
          outcome(),
          terminal_reason(),
          String.t(),
          Output.t() | nil,
          String.t() | nil
        ) ::
          t()
  def reconcile(%__MODULE__{} = tc, outcome, reason, result, output, authored_text \\ nil)
      when valid_terminal_outcome?(outcome, reason) and
             is_binary(result) and (is_struct(output, Output) or is_nil(output)) do
    %{
      tc
      | status: outcome,
        source: if(outcome == :complete, do: tc.source),
        terminal_reason: reason,
        recovery_text: if(reason == :no_working_folder, do: authored_text || recovery_text(tc)),
        result: result,
        output: output,
        collapsed: terminal_collapsed(tc),
        is_error: outcome != :complete,
        duration_ms: terminal_duration(tc, outcome, reason)
    }
  end

  @doc "Reconciles proven non-execution without counting pre-execution waiting as execution."
  @spec reconcile_not_executed(t(), String.t(), Output.t() | nil) :: t()
  def reconcile_not_executed(%__MODULE__{} = tc, result, output)
      when is_binary(result) and (is_struct(output, Output) or is_nil(output)) do
    %{
      tc
      | status: :error,
        source: nil,
        terminal_reason: nil,
        recovery_text: nil,
        result: result,
        output: output,
        is_error: true,
        duration_ms: nil
    }
  end

  @doc "Reads canonical saved outcomes; legacy defaults belong only to the versioned reader."
  @spec saved_outcome(map()) ::
          {:ok, outcome(), terminal_reason()} | {:error, :invalid_tool_outcome}
  def saved_outcome(%{tool_outcome: outcome, is_error: is_error} = metadata)
      when is_error == (outcome != :complete) do
    reason = Map.get(metadata, :tool_outcome_reason)

    if valid_terminal_outcome?(outcome, reason),
      do: {:ok, outcome, reason},
      else: {:error, :invalid_tool_outcome}
  end

  def saved_outcome(%{}), do: {:error, :invalid_tool_outcome}

  defp finish(tc, outcome, reason, result, output, authored_text \\ nil)

  defp finish(%__MODULE__{status: :running} = tc, outcome, reason, result, output, authored_text)
       when is_binary(result) and (is_struct(output, Output) or is_nil(output)) do
    reconcile(tc, outcome, reason, result, output, authored_text)
  end

  # An immediate Deny can acquire its matching durable output exactly once.
  defp finish(
         %__MODULE__{status: :denied, result: result, output: nil} = tc,
         :denied,
         nil,
         result,
         %Output{} = output,
         nil
       ),
       do: %{tc | output: output}

  defp finish(
         %__MODULE__{status: status} = tc,
         _outcome,
         _reason,
         _result,
         _output,
         _authored_text
       )
       when status in [:complete, :denied, :cancelled, :error],
       do: tc

  defp terminal_collapsed(%__MODULE__{status: :running}), do: true

  defp terminal_collapsed(%__MODULE__{status: status, collapsed: collapsed})
       when status in [:complete, :denied, :cancelled, :error], do: collapsed

  defp terminal_duration(_tc, :denied, _reason), do: nil
  defp terminal_duration(_tc, :error, :approval_timeout), do: nil
  defp terminal_duration(%__MODULE__{status: :running}, :cancelled, nil), do: nil
  defp terminal_duration(%__MODULE__{status: :running} = tc, _outcome, _reason), do: elapsed(tc)

  defp terminal_duration(%__MODULE__{status: status, duration_ms: duration}, _outcome, _reason)
       when status in [:complete, :denied, :cancelled, :error], do: duration

  @doc "Updates only running output; late partials cannot erase terminal facts."
  @spec update_partial(t(), String.t()) :: t()
  def update_partial(%__MODULE__{status: :running} = tc, partial_result)
      when is_binary(partial_result) do
    %{tc | result: partial_result, output: nil, collapsed: false}
  end

  def update_partial(%__MODULE__{status: status} = tc, partial_result)
      when status in [:complete, :denied, :cancelled, :error] and is_binary(partial_result),
      do: tc

  @doc "Toggles the collapsed display state."
  @spec toggle_collapsed(t()) :: t()
  def toggle_collapsed(%__MODULE__{} = tc) do
    %{tc | collapsed: !tc.collapsed}
  end

  @doc "Sets the collapsed state to a specific value."
  @spec set_collapsed(t(), boolean()) :: t()
  def set_collapsed(%__MODULE__{} = tc, collapsed) when is_boolean(collapsed) do
    %{tc | collapsed: collapsed}
  end

  @doc "Records the trust scope that auto-approved this tool call."
  @spec set_auto_approved_scope(t(), auto_approved_scope() | nil) :: t()
  def set_auto_approved_scope(%__MODULE__{} = tc, scope) when scope in [:session, :turn, nil] do
    %{tc | auto_approved_scope: scope}
  end

  @doc "Records the transcript preview captured while the tool executed."
  @spec set_preview(t(), Preview.t()) :: t()
  def set_preview(%__MODULE__{} = tc, %Preview{} = preview) do
    %{tc | preview: preview}
  end

  @doc "Returns true when the tool call has a terminal outcome."
  @spec finished?(t()) :: boolean()
  def finished?(%__MODULE__{status: :running}), do: false

  def finished?(%__MODULE__{status: status})
      when status in [:complete, :denied, :cancelled, :error],
      do: true

  # Computes elapsed milliseconds from started_at, or nil if no start time.
  @spec elapsed(t()) :: non_neg_integer() | nil
  defp elapsed(%__MODULE__{started_at: nil}), do: nil

  defp elapsed(%__MODULE__{started_at: started_at}) do
    System.monotonic_time(:millisecond) - started_at
  end
end
