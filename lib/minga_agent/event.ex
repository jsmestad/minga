defmodule MingaAgent.Event do
  @moduledoc """
  Provider-agnostic event types for agent communication.

  These structs represent the events that flow from a provider backend
  to the `Agent.Session`. The session uses them to update conversation
  state, status, and UI without knowing anything about the underlying
  provider protocol.
  """

  @typedoc "Token usage statistics from a completed response."
  @type token_usage :: MingaAgent.TurnUsage.t()

  @typedoc "Union of all agent event types."
  @type t ::
          agent_start()
          | agent_end()
          | text_delta()
          | retry_scheduled()
          | thinking_delta()
          | tool_start()
          | tool_update()
          | tool_waiting_for_save()
          | tool_end()
          | tool_approval()
          | tool_file_changed()
          | system_message()
          | todo_plan()
          | context_usage()
          | turn_limit_reached()
          | error()

  @typedoc "Agent has started processing a prompt."
  @type agent_start :: %__MODULE__.AgentStart{}

  @type agent_end :: %__MODULE__.AgentEnd{
          usage: token_usage() | nil,
          outcome: MingaAgent.Session.Outcome.t() | nil
        }

  @typedoc "A chunk of assistant response text."
  @type text_delta :: %__MODULE__.TextDelta{delta: String.t()}

  @typedoc "The provider will retry a failed request after `delay_ms`, because of `reason`."
  @type retry_scheduled :: %__MODULE__.RetryScheduled{
          attempt: pos_integer(),
          delay_ms: non_neg_integer(),
          reason: String.t()
        }
  @typedoc "A chunk of the agent's internal reasoning."
  @type thinking_delta :: %__MODULE__.ThinkingDelta{delta: String.t()}

  @typedoc "A tool call has started."
  @type tool_start :: __MODULE__.ToolStart.t()

  @typedoc "Partial progress on a running tool call."
  @type tool_update :: %__MODULE__.ToolUpdate{
          tool_call_id: String.t(),
          name: String.t(),
          partial_result: String.t()
        }

  @typedoc """
  A file edit waits for the user to save `path`, the file's buffer `buffer`, which has their unsaved edits (ADR-0012, decision 4).

  Its tool call's partial result is "Waiting for you to save <path>" until the edit is made or refused.
  """
  @type tool_waiting_for_save :: __MODULE__.ToolWaitingForSave.t()

  @typedoc "A tool call has completed."
  @type tool_end :: %__MODULE__.ToolEnd{
          tool_call_id: String.t(),
          name: String.t(),
          outcome: MingaAgent.ToolCall.outcome(),
          reason: MingaAgent.ToolCall.terminal_reason(),
          result: String.t(),
          output: MingaAgent.Tool.Output.t() | nil,
          is_error: boolean()
        }

  @typedoc "A destructive tool call needs user approval before executing."
  @type tool_approval :: %__MODULE__.ToolApproval{
          tool_call_id: String.t(),
          name: String.t(),
          args: map(),
          reply_to: pid()
        }

  @typedoc "A file-modifying tool captured before/after content for diff review."
  @type tool_file_changed :: %__MODULE__.ToolFileChanged{
          tool_call_id: String.t(),
          path: String.t(),
          before_content: String.t(),
          after_content: String.t()
        }

  @typedoc "A provider-emitted system message for the chat transcript."
  @type system_message :: %__MODULE__.SystemMessage{
          message: String.t(),
          level: MingaAgent.Message.system_level()
        }

  @typedoc "The agent's current todo plan."
  @type todo_plan :: MingaAgent.Event.TodoPlan.t()

  @typedoc "Pre-send estimated or post-response reported context usage."
  @type context_usage :: %__MODULE__.ContextUsage{
          estimated_tokens: non_neg_integer(),
          context_limit: non_neg_integer() | nil,
          reported_tokens: non_neg_integer() | nil,
          estimation_method: :estimated | :reported | :unknown
        }

  @typedoc "The agent reached its per-prompt turn limit."
  @type turn_limit_reached :: %__MODULE__.TurnLimitReached{
          current: non_neg_integer(),
          limit: pos_integer()
        }

  @typedoc "An error occurred in the agent, with structured kind/provider metadata."
  @type error :: %__MODULE__.Error{
          message: String.t(),
          kind: __MODULE__.Error.kind(),
          provider: String.t() | nil
        }

  defmodule AgentStart do
    @moduledoc false
    defstruct []
    @type t :: %__MODULE__{}
  end

  defmodule AgentEnd do
    @moduledoc false
    defstruct usage: nil, outcome: nil

    @type t :: %__MODULE__{
            usage: MingaAgent.Event.token_usage() | nil,
            outcome: MingaAgent.Session.Outcome.t() | nil
          }
  end

  defmodule TextDelta do
    @moduledoc false
    @enforce_keys [:delta]
    defstruct [:delta]
    @type t :: %__MODULE__{delta: String.t()}
  end

  defmodule RetryScheduled do
    @moduledoc false
    @enforce_keys [:attempt, :delay_ms, :reason]
    defstruct [:attempt, :delay_ms, :reason]

    @type t :: %__MODULE__{
            attempt: pos_integer(),
            delay_ms: non_neg_integer(),
            reason: String.t()
          }
  end

  defmodule ThinkingDelta do
    @moduledoc false
    @enforce_keys [:delta]
    defstruct [:delta]
    @type t :: %__MODULE__{delta: String.t()}
  end

  defmodule ToolStart do
    @moduledoc false
    @enforce_keys [:tool_call_id, :name]
    defstruct [:tool_call_id, :name, :invocation_key, :entry_id, args: %{}]

    @type t :: %__MODULE__{
            tool_call_id: String.t(),
            name: String.t(),
            args: map(),
            invocation_key: MingaAgent.Tool.Invocation.key() | nil,
            entry_id: pos_integer() | nil
          }
  end

  defmodule ToolUpdate do
    @moduledoc false
    @enforce_keys [:tool_call_id, :name]
    defstruct [:tool_call_id, :name, partial_result: ""]

    @type t :: %__MODULE__{
            tool_call_id: String.t(),
            name: String.t(),
            partial_result: String.t()
          }
  end

  defmodule ToolWaitingForSave do
    @moduledoc false
    @enforce_keys [:tool_call_id, :name, :path, :buffer]
    defstruct [:tool_call_id, :name, :path, :buffer]

    @type t :: %__MODULE__{
            tool_call_id: String.t(),
            name: String.t(),
            path: String.t(),
            buffer: pid()
          }
  end

  defmodule ToolEnd do
    @moduledoc false
    @enforce_keys [:tool_call_id, :name, :outcome]
    defstruct [
      :tool_call_id,
      :name,
      :outcome,
      :reason,
      :output,
      :invocation_key,
      result: "",
      is_error: false
    ]

    @type t :: %__MODULE__{
            tool_call_id: String.t(),
            name: String.t(),
            invocation_key: MingaAgent.Tool.Invocation.key() | nil,
            outcome: MingaAgent.ToolCall.outcome(),
            reason: MingaAgent.ToolCall.terminal_reason(),
            result: String.t(),
            output: MingaAgent.Tool.Output.t() | nil,
            is_error: boolean()
          }
  end

  defmodule ToolApproval do
    @moduledoc false
    @enforce_keys [:tool_call_id, :name, :reply_to]
    defstruct [:tool_call_id, :name, :reply_to, :working_directory, args: %{}]

    @type t :: %__MODULE__{
            tool_call_id: String.t(),
            name: String.t(),
            args: map(),
            reply_to: pid(),
            working_directory: String.t() | nil
          }
  end

  defmodule ToolFileChanged do
    @moduledoc false
    @enforce_keys [:tool_call_id, :path, :before_content, :after_content]
    defstruct [:tool_call_id, :path, :before_content, :after_content]

    @type t :: %__MODULE__{
            tool_call_id: String.t(),
            path: String.t(),
            before_content: String.t() | :absent,
            after_content: String.t() | :absent
          }
  end

  defmodule SystemMessage do
    @moduledoc false
    @enforce_keys [:message]
    defstruct [:message, level: :info]

    @type t :: %__MODULE__{
            message: String.t(),
            level: MingaAgent.Message.system_level()
          }
  end

  defmodule ContextUsage do
    @moduledoc false
    @enforce_keys [:estimated_tokens]
    defstruct [:estimated_tokens, :context_limit, :reported_tokens, estimation_method: :estimated]

    @type t :: %__MODULE__{
            estimated_tokens: non_neg_integer(),
            context_limit: non_neg_integer() | nil,
            reported_tokens: non_neg_integer() | nil,
            estimation_method: :estimated | :reported | :unknown
          }
  end

  defmodule TurnLimitReached do
    @moduledoc false
    @enforce_keys [:current, :limit]
    defstruct [:current, :limit]

    @type t :: %__MODULE__{
            current: non_neg_integer(),
            limit: pos_integer()
          }
  end

  defmodule Error do
    @moduledoc false

    @type kind ::
            :auth_failed
            | :rate_limited
            | :usage_limit_reached
            | :unreachable
            | :invalid_model
            | :context_transition_required
            | :request_admission_refused
            | :provider_error
            | :tool_error
            | :internal_error
            | :unknown

    @enforce_keys [:message]
    defstruct [:message, kind: :unknown, provider: nil, recovery: nil, usage_limit: nil]

    @typedoc "A recovery the user is offered alongside the message: `:choose_model` when switching models is the way forward."
    @type recovery :: :choose_model | nil

    @typedoc "`usage_limit` is set exactly when `kind` is `:usage_limit_reached`; build that error with `usage_limit/3`."
    @type t :: %__MODULE__{
            message: String.t(),
            kind: kind(),
            provider: String.t() | nil,
            recovery: recovery(),
            usage_limit: MingaAgent.UsageLimit.t() | nil
          }

    @doc "Builds the error for a request a subscription usage limit refused. Switching models is the way forward."
    @spec usage_limit(MingaAgent.UsageLimit.t(), String.t(), String.t() | nil) :: t()
    def usage_limit(%MingaAgent.UsageLimit{} = limit, message, provider)
        when is_binary(message) do
      %__MODULE__{
        kind: :usage_limit_reached,
        message: message,
        provider: provider,
        recovery: :choose_model,
        usage_limit: limit
      }
    end

    @doc "Returns safe next actions when retained native context cannot continue."
    @spec context_transition_message() :: String.t()
    def context_transition_message do
      "This retained conversation cannot continue with these context or authentication inputs. Retain this saved record, or use /new for a fresh conversation."
    end
  end
end
