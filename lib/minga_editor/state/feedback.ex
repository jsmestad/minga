defmodule MingaEditor.State.Feedback do
  @moduledoc """
  Cross-shell user feedback owned by the Editor.

  Native notifications and long-running operation feedback share lifecycle at
  the editor boundary while shell-specific notices and overlays remain in the
  active shell state.
  """

  alias Minga.Config.LoadFailure
  alias MingaEditor.State.LSP
  alias MingaEditor.State.Operation
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.OperationQueue
  alias MingaEditor.UI.Notification
  alias MingaEditor.UI.NotificationCenter

  @type config_problem :: {LoadFailure.t(), notification_id :: String.t()} | nil

  @type t :: %__MODULE__{
          notifications: NotificationCenter.t(),
          operation_feedback: OperationFeedback.t(),
          config_problem: config_problem(),
          lsp_notices: %{LSP.server_instance() => String.t()}
        }

  defstruct notifications: NotificationCenter.new(),
            operation_feedback: OperationFeedback.new(),
            config_problem: nil,
            lsp_notices: %{}

  @doc """
  Records the latest global config failure and replaces its previous recovery notice.

  The modeline shows a recorded error as a persistent problem ("config: defaults") until a load succeeds.
  """
  @spec report_config_load(t(), config_problem()) :: t()
  def report_config_load(%__MODULE__{} = feedback, problem) do
    feedback =
      case feedback.config_problem do
        {_failure, id} -> dismiss_notification(feedback, id)
        nil -> feedback
      end

    %{feedback | config_problem: problem}
  end

  @doc "Replaces or retires the notice for one exact language server instance."
  @spec report_lsp_notice(t(), LSP.server_instance(), String.t() | nil) :: t()
  def report_lsp_notice(%__MODULE__{} = feedback, instance, id) do
    {previous, notices} = Map.pop(feedback.lsp_notices, instance)
    feedback = if previous, do: dismiss_notification(feedback, previous), else: feedback
    notices = if id, do: Map.put(notices, instance, id), else: notices
    %{feedback | lsp_notices: notices}
  end

  @doc "Dismisses the newest visible recovery notice, but leaves its problem active."
  @spec dismiss_recovery_notice(t()) :: {:dismissed, t()} | :absent
  def dismiss_recovery_notice(%__MODULE__{config_problem: nil, lsp_notices: notices})
      when map_size(notices) == 0,
      do: :absent

  def dismiss_recovery_notice(%__MODULE__{} = feedback) do
    ids = MapSet.new(Map.values(feedback.lsp_notices))

    ids =
      case feedback.config_problem do
        {_failure, id} -> MapSet.put(ids, id)
        nil -> ids
      end

    latest =
      Enum.reduce(NotificationCenter.list(feedback.notifications), nil, fn note, latest ->
        if MapSet.member?(ids, note.id), do: note.id, else: latest
      end)

    if latest, do: {:dismissed, dismiss_notification(feedback, latest)}, else: :absent
  end

  @doc "Adds or replaces a native notification."
  @spec upsert_notification(t(), Notification.t()) :: t()
  def upsert_notification(%__MODULE__{} = feedback, %Notification{} = notification) do
    %{feedback | notifications: NotificationCenter.upsert(feedback.notifications, notification)}
  end

  @doc "Dismisses a native notification by id."
  @spec dismiss_notification(t(), String.t()) :: t()
  def dismiss_notification(%__MODULE__{} = feedback, id) when is_binary(id),
    do: %{feedback | notifications: NotificationCenter.dismiss(feedback.notifications, id)}

  @doc "Dismisses a notification only when its timer correlation still matches."
  @spec dismiss_notification(t(), String.t(), reference()) :: t()
  def dismiss_notification(%__MODULE__{} = feedback, id, dismiss_ref) when is_binary(id),
    do: %{
      feedback
      | notifications: NotificationCenter.dismiss(feedback.notifications, id, dismiss_ref)
    }

  @doc "Commits operation feedback produced by its focused owner."
  @spec accept_operation_feedback(t(), OperationFeedback.t()) :: t()
  def accept_operation_feedback(%__MODULE__{} = feedback, %OperationFeedback{} = operations),
    do: %{feedback | operation_feedback: operations}

  @doc "Applies a scheduler-authored queued transition to the owned operation feedback."
  @spec queue_operation(t(), Operation.id(), String.t(), integer(), integer()) ::
          {:ok, t()} | {:error, OperationQueue.error()}
  def queue_operation(%__MODULE__{} = feedback, id, message, position, total) do
    case OperationFeedback.queued(feedback.operation_feedback, id, message, position, total) do
      {:ok, operations} -> {:ok, accept_operation_feedback(feedback, operations)}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Applies a running transition to the owned operation feedback."
  @spec run_operation(t(), Operation.id(), String.t()) :: t()
  def run_operation(%__MODULE__{} = feedback, id, message) do
    accept_operation_feedback(
      feedback,
      OperationFeedback.running(feedback.operation_feedback, id, message)
    )
  end

  @doc "Finishes an active operation in the owned operation feedback."
  @spec finish_operation(t(), Operation.id(), Operation.terminal_status(), String.t()) :: t()
  def finish_operation(%__MODULE__{} = feedback, id, status, message) do
    accept_operation_feedback(
      feedback,
      OperationFeedback.finish(feedback.operation_feedback, id, status, message)
    )
  end
end
