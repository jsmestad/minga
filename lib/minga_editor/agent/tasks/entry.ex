defmodule MingaEditor.Agent.Tasks.Entry do
  @moduledoc """
  One task Minga is working on: an agent session the editor follows, with what it is doing now.

  An entry is the editor's projection of one session's events. It never calls the session; `MingaEditor.Agent.Tasks` installs the transitions below as the session's events arrive, and the tasks drawer and the modeline read the derived `state/2` and `words/2`.

  `subagents` tracks the foreground children and their handback state through the parent's tool events. A background subagent is a separate entry whose `parent` names the task that started it.

  `save_waits` are the task's file edits that wait for you to save the file (ADR-0012, decision 4), by tool call, the latest first. While one waits, the task needs you, the way an approval does.

  `alert` is the last "needs you" alert the editor posted for the task (`MingaEditor.Agent.TaskWorkflow`): posted while it may still be on screen, withdrawn once the task stopped needing you. A withdrawn alert keeps its identity while the task is followed, so a click that arrives late still finds its task; once the task is forgotten, the click opens the drawer on the first task that needs you.
  """

  alias MingaAgent.ToolApproval.Public, as: PublicApproval
  alias MingaEditor.Agent.Activity
  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.Tasks.Subagent

  @typedoc "The session status the task last reported."
  @type status :: :idle | :plan | :thinking | :tool_executing | :error | :stopped

  @typedoc """
  Why the task is waiting rather than working or failed.

  `{:retry, at_ms, reason}` while the provider waits to retry a request (`at_ms` is the wall-clock retry time); `{:limit, message}` when the plan's usage limit stopped the task until it resets.
  """
  @type waiting :: {:retry, integer(), String.t()} | {:limit, String.t()}

  @typedoc "What one of the task's tools reported when it finished: the tool's name and its result."
  @type output :: {name :: String.t(), result :: String.t()}

  @typedoc "The turn a task's session is working on, as its session names it for Stop; nil while no turn is active."
  @type stop_target :: {record_id :: String.t(), request_id :: String.t()}

  @typedoc "A file edit that waits for you to save `path`: its tool call and the file."
  @type save_wait :: {tool_call_id :: String.t(), path :: String.t()}

  @typedoc "The design-token state a task shows, or nil for a task that has not started work."
  @type state :: :needs_you | :working | :waiting | :failed | :done | :stopped

  @typedoc "The last \"needs you\" alert posted for the task, by its opaque identity."
  @type alert :: {:posted, <<_::128>>} | {:withdrawn, <<_::128>>}

  @type t :: %__MODULE__{
          pid: pid(),
          task_id: String.t() | nil,
          seq: non_neg_integer(),
          title: String.t() | nil,
          parent: pid() | nil,
          status: status(),
          approval: PendingApproval.t() | nil,
          question: {term(), term()} | nil,
          activity: Activity.t(),
          failure: String.t() | nil,
          waiting: waiting() | nil,
          save_waits: [save_wait()],
          stop_target: stop_target() | nil,
          turns: non_neg_integer(),
          worked?: boolean(),
          outputs: [output()],
          alert: alert() | nil,
          started_at: integer(),
          changed_at: integer(),
          subagents: [Subagent.t()]
        }

  @enforce_keys [:pid, :seq, :started_at, :changed_at]
  defstruct [
    :pid,
    :seq,
    :started_at,
    :changed_at,
    task_id: nil,
    title: nil,
    parent: nil,
    status: :idle,
    approval: nil,
    question: nil,
    activity: %Activity{},
    failure: nil,
    waiting: nil,
    save_waits: [],
    stop_target: nil,
    turns: 0,
    worked?: false,
    outputs: [],
    alert: nil,
    subagents: []
  ]

  @working [:thinking, :tool_executing]

  # The output view keeps the last few tool results, each cut to a size a drawer can show.
  @max_outputs 5
  @max_output_bytes 16_384

  @doc "A task the editor has just started following."
  @spec new(pid(), non_neg_integer(), integer()) :: t()
  def new(pid, seq, now) when is_pid(pid) and is_integer(seq) and is_integer(now),
    do: %__MODULE__{pid: pid, seq: seq, started_at: now, changed_at: now}

  @doc "Installs a fresh drawer row identity after the session leaves its previous conversation."
  @spec renew_row_identity(t(), non_neg_integer()) :: t()
  def renew_row_identity(%__MODULE__{} = entry, seq), do: %{entry | seq: seq}

  @doc "Names the task by its goal. A task keeps the first goal it is given; renaming goes through `rename/2`."
  @spec name(t(), String.t()) :: t()
  def name(%__MODULE__{title: nil} = entry, title) when is_binary(title) do
    case first_line(title) do
      "" -> entry
      line -> %{entry | title: line}
    end
  end

  def name(%__MODULE__{} = entry, _title), do: entry

  @spec bind_conversation(t(), String.t()) :: t()
  def bind_conversation(%__MODULE__{task_id: nil} = entry, id) when is_binary(id),
    do: %{entry | task_id: id}

  def bind_conversation(%__MODULE__{} = entry, _id), do: entry

  @doc "Replaces the task's title, for an explicit rename."
  @spec rename(t(), String.t()) :: t()
  def rename(%__MODULE__{} = entry, title) when is_binary(title) do
    case first_line(title) do
      "" -> entry
      line -> %{entry | title: line}
    end
  end

  @doc "Records the task that started this one, for a background subagent."
  @spec adopt(t(), pid()) :: t()
  def adopt(%__MODULE__{} = entry, parent) when is_pid(parent), do: %{entry | parent: parent}

  @doc """
  Applies one session event at wall-clock time `now`.

  Events the task does not show are ignored, so the caller can pass every event the session sends.
  """
  @spec observe(t(), term(), integer()) :: t()
  # The turn to stop is bookkeeping, not progress: it does not move the task's last change.
  def observe(%__MODULE__{} = entry, {:stop_target_changed, target}, _now)
      when is_nil(target) or tuple_size(target) == 2,
      do: %{entry | stop_target: target}

  def observe(
        %__MODULE__{pid: pid, task_id: nil} = entry,
        {:connection_changed,
         %MingaAgent.Session.ConnectionSnapshot{target: %{session: pid, session_id: task_id}}},
        _now
      ),
      do: %{entry | task_id: task_id}

  def observe(
        %__MODULE__{pid: pid, task_id: previous} = entry,
        {:connection_changed,
         %MingaAgent.Session.ConnectionSnapshot{target: %{session: pid, session_id: task_id}}},
        _now
      )
      when task_id != previous,
      do: %{entry | task_id: task_id, subagents: []}

  def observe(%__MODULE__{} = entry, event, now) do
    case apply_event(entry, event, now) do
      ^entry -> entry
      changed -> %{changed | changed_at: now}
    end
  end

  @spec apply_event(t(), term(), integer()) :: t()
  defp apply_event(entry, {:status_changed, status}, _now), do: change_status(entry, status)

  defp apply_event(entry, {:display_status_changed, :approval_waiting}, _now), do: entry

  defp apply_event(entry, {:display_status_changed, status}, _now),
    do: change_status(entry, status)

  defp apply_event(entry, {:tool_started, %MingaAgent.Event.ToolStart{} = event}, now) do
    %{
      entry
      | activity: Activity.start_tool(entry.activity, event.tool_call_id, event.name, event.args),
        waiting: nil,
        subagents: Subagent.started(entry.subagents, event, now)
    }
  end

  defp apply_event(entry, {:tool_waiting_for_save, tool_call_id, path}, _now)
       when is_binary(tool_call_id) and is_binary(path) do
    waits = List.keydelete(entry.save_waits, tool_call_id, 0)
    %{entry | save_waits: [{tool_call_id, path} | waits]}
  end

  defp apply_event(entry, {:tool_ended, %MingaAgent.Event.ToolEnd{} = ended}, now) do
    %{
      entry
      | save_waits: List.keydelete(entry.save_waits, ended.tool_call_id, 0),
        activity: Activity.finish_tool(entry.activity, ended.tool_call_id),
        subagents: Subagent.ended(entry.subagents, ended, now),
        outputs: record_output(entry.outputs, ended)
    }
  end

  defp apply_event(entry, {:tool_interrupted, id}, now) do
    %{
      entry
      | save_waits: List.keydelete(entry.save_waits, id, 0),
        activity: Activity.finish_tool(entry.activity, id),
        subagents: Subagent.interrupted(entry.subagents, id, now)
    }
  end

  defp apply_event(entry, {:todo_plan_updated, todos}, _now) when is_list(todos),
    do: %{entry | activity: Activity.set_todos(entry.activity, todos)}

  defp apply_event(
         %__MODULE__{approval: %PendingApproval{approval: approval}} = entry,
         {:approval_pending, approval},
         _now
       ),
       do: entry

  defp apply_event(entry, {:approval_pending, %PublicApproval{} = approval}, _now),
    do: %{entry | approval: PendingApproval.new(entry.pid, approval)}

  defp apply_event(entry, {:approval_resolved, target, _decision}, _now),
    do: resolve_approval(entry, target)

  defp apply_event(entry, {:title_changed, title}, _now) when is_binary(title),
    do: rename(entry, title)

  defp apply_event(entry, {:question_requested, target, question}, _now),
    do: %{entry | question: {target, question}}

  defp apply_event(%__MODULE__{question: {target, _question}} = entry, {event, target}, _now)
       when event in [:question_answered, :question_cancelled, :question_interrupted],
       do: %{entry | question: nil}

  defp apply_event(entry, {:error, message}, _now) when is_binary(message),
    do: %{entry | status: :error, failure: message, waiting: nil}

  defp apply_event(entry, {:model_limit_reached, message}, _now) when is_binary(message),
    do: %{entry | waiting: {:limit, message}}

  defp apply_event(entry, {:retry_scheduled, delay_ms, reason}, now)
       when is_integer(delay_ms) and is_binary(reason),
       do: %{entry | waiting: {:retry, now + delay_ms, reason}}

  # A retried request that streams output is working again; a usage limit stays until the next turn.
  defp apply_event(%__MODULE__{waiting: {:retry, _at, _reason}} = entry, :output_streamed, _now),
    do: %{entry | waiting: nil}

  defp apply_event(entry, _event, _now), do: entry

  @spec record_output([output()], MingaAgent.Event.ToolEnd.t()) :: [output()]
  defp record_output(outputs, %MingaAgent.Event.ToolEnd{name: name, result: result})
       when is_binary(result) and result != "" do
    [{name, cut(result)} | outputs] |> Enum.take(@max_outputs)
  end

  defp record_output(outputs, _ended), do: outputs

  @spec cut(String.t()) :: String.t()
  defp cut(result) when byte_size(result) <= @max_output_bytes, do: result

  defp cut(result) do
    kept = binary_part(result, byte_size(result) - @max_output_bytes, @max_output_bytes)
    "…" <> String.replace_invalid(kept)
  end

  @doc "What the task's tools reported, oldest first, for the output view."
  @spec outputs(t()) :: [output()]
  def outputs(%__MODULE__{outputs: outputs}), do: Enum.reverse(outputs)

  @doc "Clears the approval this task is waiting on when `target` names it."
  @spec resolve_approval(t(), MingaAgent.ToolApproval.Target.t()) :: t()
  def resolve_approval(
        %__MODULE__{approval: %PendingApproval{approval: %PublicApproval{target: target}}} =
          entry,
        target
      ),
      do: %{entry | approval: nil}

  def resolve_approval(%__MODULE__{} = entry, _target), do: entry

  @doc """
  Moves the task to the session that replaced its crashed one.

  The new session starts at rest and announces nothing until it works again, so the crashed session's turn, wait, request and running subagents end here.
  """
  @spec restart(t(), pid(), integer()) :: t()
  def restart(%__MODULE__{} = entry, new_pid, now) when is_pid(new_pid) do
    # The crashed session's alert was withdrawn when it went down.
    %{
      withdraw_alert(entry)
      | pid: new_pid,
        status: :idle,
        approval: nil,
        question: nil,
        waiting: nil,
        save_waits: [],
        stop_target: nil,
        activity: Activity.finish_turn(entry.activity),
        subagents: Subagent.stop_running(entry.subagents, now),
        changed_at: now
    }
  end

  @doc "Follows the parent task to the session that replaced its crashed one."
  @spec reparent(t(), pid(), pid()) :: t()
  def reparent(%__MODULE__{parent: old} = entry, old, new) when is_pid(new),
    do: %{entry | parent: new}

  def reparent(%__MODULE__{} = entry, _old, _new), do: entry

  @doc "Records the \"needs you\" alert just posted for the task."
  @spec post_alert(t(), <<_::128>>) :: t()
  def post_alert(%__MODULE__{} = entry, <<_::128>> = id), do: %{entry | alert: {:posted, id}}

  @doc "Records that the task's posted alert was withdrawn. It keeps the identity, for a late click."
  @spec withdraw_alert(t()) :: t()
  def withdraw_alert(%__MODULE__{alert: {:posted, id}} = entry),
    do: %{entry | alert: {:withdrawn, id}}

  def withdraw_alert(%__MODULE__{} = entry), do: entry

  @doc "Marks the task stopped: its session ended or the user stopped it."
  @spec stop(t(), integer()) :: t()
  def stop(%__MODULE__{} = entry, now),
    do: %{
      entry
      | status: :stopped,
        approval: nil,
        question: nil,
        waiting: nil,
        save_waits: [],
        changed_at: now
    }

  @spec change_status(t(), term()) :: t()
  defp change_status(%__MODULE__{status: old} = entry, :idle) when old in @working do
    %{
      entry
      | status: :idle,
        turns: entry.turns + 1,
        activity: Activity.finish_turn(entry.activity),
        waiting: nil,
        save_waits: []
    }
  end

  # A new turn starts from rest, so the last turn's failure or wait is over. While a turn runs, the session
  # re-announces its status (for example on queue changes), and that must not erase a scheduled retry.
  defp change_status(%__MODULE__{status: old} = entry, status)
       when status in @working and old not in @working do
    %{
      entry
      | status: status,
        worked?: true,
        failure: nil,
        waiting: nil,
        activity: Activity.apply_status(entry.activity, status)
    }
  end

  defp change_status(entry, status) when status in @working do
    %{
      entry
      | status: status,
        failure: nil,
        activity: Activity.apply_status(entry.activity, status)
    }
  end

  defp change_status(entry, :error), do: %{entry | status: :error, waiting: nil}

  # Stopped means a working turn was stopped. A session at rest that reports :stopped (a restored conversation
  # that never ran a turn, for example) stays at rest.
  defp change_status(%__MODULE__{status: old} = entry, :stopped) when old in @working,
    do: %{entry | status: :stopped, save_waits: []}

  defp change_status(entry, :stopped), do: entry

  defp change_status(entry, status) when status in [:idle, :plan],
    do: %{entry | status: status}

  defp change_status(entry, _status), do: entry

  @doc """
  True once the session has a goal, so it is a task: it has a title (its first prompt, a goal typed into New task, or a name), or it has started a turn, even one that then failed or was stopped (a resumed conversation announces no first goal).

  An opened conversation that was never prompted is not a task yet, so it shows no row and the drawer can still be empty.
  """
  @spec goal?(t()) :: boolean()
  def goal?(%__MODULE__{title: title}) when is_binary(title), do: true
  def goal?(%__MODULE__{turns: turns}) when turns > 0, do: true
  def goal?(%__MODULE__{worked?: true}), do: true
  def goal?(%__MODULE__{approval: %PendingApproval{}}), do: true
  def goal?(%__MODULE__{question: {_target, _question}}), do: true
  def goal?(%__MODULE__{}), do: false

  @doc """
  The state the task shows, derived in one place so the drawer, the modeline and notifications agree.

  An open approval needs you before anything else, and so does a question or a file edit that waits for you to save; a retry or a usage limit is waiting, not failed; a finished turn is done.
  """
  @spec state(t()) :: state() | nil
  def state(%__MODULE__{approval: %PendingApproval{}}), do: :needs_you
  def state(%__MODULE__{question: {_target, _question}}), do: :needs_you

  def state(%__MODULE__{status: status, save_waits: [_ | _]}) when status in @working,
    do: :needs_you

  def state(%__MODULE__{status: :stopped}), do: :stopped
  def state(%__MODULE__{waiting: {_kind, _detail}}), do: :waiting
  def state(%__MODULE__{waiting: {_kind, _at, _reason}}), do: :waiting
  def state(%__MODULE__{status: :error}), do: :failed
  def state(%__MODULE__{status: status}) when status in @working, do: :working
  def state(%__MODULE__{turns: turns}) when turns > 0, do: :done
  def state(%__MODULE__{}), do: nil

  @doc "The task's title, or the words a task without a goal shows."
  @spec title(t()) :: String.t()
  def title(%__MODULE__{title: nil}), do: "New task"
  def title(%__MODULE__{title: title}), do: title

  @doc """
  What the task is doing, in words, after its state word: "Editing chrome_state.ex · step 2 of 3", "Waiting · rate limited, retry in 40 s".

  `now` is the wall-clock time the words are for, so a retry counts down.
  """
  @spec words(t(), integer()) :: String.t()
  def words(%__MODULE__{} = entry, now) when is_integer(now) do
    entry
    |> state()
    |> state_words(entry, now)
  end

  @spec state_words(state() | nil, t(), integer()) :: String.t()
  defp state_words(:needs_you, %__MODULE__{approval: nil, question: nil} = entry, _now),
    do: join([word(:needs_you), save_wait_words(entry)])

  defp state_words(:needs_you, %__MODULE__{approval: nil}, _now),
    do: join([word(:needs_you), "has a question"])

  defp state_words(:needs_you, entry, _now),
    do: join([word(:needs_you), request_words(entry.approval)])

  defp state_words(:working, entry, _now),
    do: join([entry.activity.active_action, step_words(Activity.progress(entry.activity))])

  defp state_words(:waiting, %__MODULE__{waiting: {:retry, at, reason}}, now),
    do: join([word(:waiting), "#{retry_reason(reason)}, retry in #{seconds_until(at, now)} s"])

  defp state_words(:waiting, %__MODULE__{waiting: {:limit, message}}, _now),
    do: join([word(:waiting), message])

  defp state_words(:failed, entry, _now), do: join([word(:failed), entry.failure])
  defp state_words(:stopped, _entry, _now), do: word(:stopped)
  defp state_words(:done, _entry, _now), do: word(:done)

  # A task with a goal that has not begun its first turn, like a drawer-started task before its prompt lands.
  defp state_words(nil, _entry, _now), do: "Starting"

  @doc "What a task that waits for you to save a file says, naming the latest file: \"Waiting for you to save lib/a.ex\", or nil when it does not wait."
  @spec save_wait_words(t()) :: String.t() | nil
  def save_wait_words(%__MODULE__{save_waits: [{_id, path} | _rest]}),
    do: "Waiting for you to save #{path}"

  def save_wait_words(%__MODULE__{}), do: nil

  @spec request_words(PendingApproval.t()) :: String.t()
  defp request_words(%PendingApproval{approval: %PublicApproval{name: name, preview: preview}}),
    do: request_verb(preview.kind, name)

  @spec request_verb(MingaAgent.ToolApproval.Preview.kind(), String.t()) :: String.t()
  defp request_verb(:diff, _name), do: "wants to change a file"
  defp request_verb(:command, _name), do: "wants to run a command"
  defp request_verb(_kind, name), do: "wants to use #{name}"

  @doc "What the task is asking, in the request's own words, or nil when it asks nothing: \"Create test/a_test.exs +86\"."
  @spec request(t()) :: String.t() | nil
  def request(%__MODULE__{
        approval: %PendingApproval{approval: %PublicApproval{preview: preview}}
      }),
      do: preview.summary

  def request(%__MODULE__{}), do: nil

  # The provider's reason is a status or an error message; the drawer names the common one in words.
  @spec retry_reason(String.t()) :: String.t()
  defp retry_reason(reason) do
    if Regex.match?(~r/\b429\b|rate.?limit/i, reason), do: "rate limited", else: reason
  end

  @spec step_words({non_neg_integer(), pos_integer()} | nil) :: String.t() | nil
  defp step_words({step, steps}), do: "step #{max(step, 1)} of #{steps}"
  defp step_words(nil), do: nil

  @spec word(state()) :: String.t()
  defp word(state), do: Minga.Design.Tokens.state_word(state)

  @spec join([String.t() | nil]) :: String.t()
  defp join(parts), do: parts |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ")

  @spec seconds_until(integer(), integer()) :: non_neg_integer()
  defp seconds_until(at, now), do: max(0, div(at - now + 999, 1000))

  @spec first_line(String.t()) :: String.t()
  defp first_line(text), do: text |> String.split("\n", parts: 2) |> hd() |> String.trim()
end
