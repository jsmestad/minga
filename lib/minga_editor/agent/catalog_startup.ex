defmodule MingaEditor.Agent.CatalogStartup do
  @moduledoc """
  Runs the model catalog load off the Editor.

  The catalog preloads in the background after the first frame. The split and composer open at once; only the exact session start waits for a cold catalog.
  """

  @behaviour MingaEditor.Effect

  alias MingaAgent.ModelCatalog
  alias MingaEditor.Agent.SessionStart
  alias MingaEditor.Agent.StartFailure
  alias MingaEditor.Agent.StartRequest
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState

  @enforce_keys [:action]
  defstruct @enforce_keys

  @type start :: {:start, String.t(), boolean(), boolean(), SessionStart.follow_up()}
  @type t :: %__MODULE__{action: start()}

  @doc "Starts the conversation, scheduling the catalog load first if it is cold."
  @spec continue(EditorState.t(), start()) :: EditorState.t()
  def continue(state, action) do
    if catalog_ready?(state), do: resume(state, action), else: defer(state, action)
  end

  # Reads only the catalog's load epoch, never the catalog itself.
  @spec catalog_ready?(EditorState.t()) :: boolean()
  defp catalog_ready?(state) do
    state.agent_connection.agent_provider_module not in [nil, MingaAgent.Providers.Native] or
      ModelCatalog.loaded?()
  end

  @doc """
  Loads the model catalog in the background after launch.

  `MingaAgent.ModelCatalog` runs the load in a low-priority task, after the first frame is dispatched. A session start that arrives during it joins the same load, and an Agent opened after it finishes starts its session without waiting. Disabled with `config :minga, agent_catalog_preload: false`.
  """
  @spec preload(EditorState.t()) :: EditorState.t()
  def preload(state) do
    if Application.get_env(:minga, :agent_catalog_preload, true) and not catalog_ready?(state),
      do: ModelCatalog.preload()

    state
  end

  @impl true
  @spec run(t()) :: {:ok, :ready} | {:error, :model_catalog_unavailable}
  def run(%__MODULE__{}), do: ModelCatalog.load()

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(state, %Outcome{} = outcome) do
    log_load_failure(outcome.value)
    complete_start(state, outcome)
  end

  # The tab shows only a plain sentence, so the raw reason a load failed is
  # kept in the log whether or not a tab still waits for the result.
  @spec log_load_failure(Outcome.value()) :: :ok
  defp log_load_failure({:failed, reason}),
    do: Minga.Log.error(:agent, fn -> "[Agent] Model catalog load failed: #{inspect(reason)}" end)

  defp log_load_failure(_value), do: :ok

  # Only terminal outcomes settle a deferred start. Lifecycle progress
  # (`:running`, `{:queued, _}`) arrives through the same callback while the
  # catalog is still loading and leaves the workspace starting. A canceled or
  # stale start was replaced by a newer request for the same workspace, which
  # owns its result, so it never fails the workspace.
  @spec complete_start(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  defp complete_start(state, %Outcome{request: %{effect: effect}, value: value} = outcome) do
    case start_result(effect.action, value) do
      nil -> {state, outcome}
      result -> settle_start(state, effect.action, result, outcome)
    end
  end

  @spec start_result(start(), Outcome.value()) :: AgentSession.catalog_start_result() | nil
  defp start_result({:start, _workspace, hooks?, recover?, follow_up}, {:completed, :ready}),
    do: {:ready, hooks?, recover?, follow_up}

  defp start_result({:start, _, hooks?, recover?, follow_up}, {:failed, _reason}),
    do: {:failed, catalog_failure(hooks?, recover?, follow_up)}

  defp start_result({:start, _, _, _, _}, _progress_or_replaced), do: nil

  @spec settle_start(EditorState.t(), start(), AgentSession.catalog_start_result(), Outcome.t()) ::
          {EditorState.t(), Outcome.t()}
  defp settle_start(state, {:start, workspace, _, _, follow_up}, result, outcome) do
    case AgentSession.complete_deferred_start(state, workspace, result) do
      {:ok, next} ->
        {next, outcome}

      # A task the drawer started whose workspace is gone did not start; its row says so.
      :stale ->
        state = TaskWorkflow.start_failed(state, follow_up, "Agent could not start")

        state =
          if SessionStart.pending?(state, workspace),
            do: state,
            else: TaskWorkflow.retire_refused_start(state, workspace)

        {state, Outcome.stale(outcome, :agent_origin_changed)}
    end
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {status, _}}) when status in [:completed, :failed], do: true
  def render?(%Outcome{}), do: false

  @doc "Schedules a data-only action for this editor generation."
  @spec defer(EditorState.t(), start()) :: EditorState.t()
  def defer(%{effect_scheduler: nil} = state, action), do: publish_failure(state, action)

  def defer(state, action) do
    effect = %__MODULE__{action: action}
    request = Request.new(effect, resource(effect), Policy.latest_wins())

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _id, _disposition} -> NoticeWorkflow.publish(state, "Loading Agent model catalog…")
      {:error, _reason} -> publish_failure(state, action)
    end
  catch
    :exit, _reason -> publish_failure(state, action)
  end

  @spec resource(t()) :: Request.resource()
  defp resource(%__MODULE__{action: {:start, workspace, _, _, _}}),
    do: {:agent_catalog_session_start, workspace}

  @spec resume(EditorState.t(), start()) :: EditorState.t()
  defp resume(state, {:start, workspace, hooks?, recover?, follow_up}),
    do: AgentSession.start_catalog_ready(state, workspace, hooks?, recover?, follow_up)

  @spec publish_failure(EditorState.t(), start()) :: EditorState.t()
  defp publish_failure(state, {:start, workspace, hooks?, recover?, follow_up}) do
    AgentSession.workspace_start_failed(
      state,
      workspace,
      catalog_failure(hooks?, recover?, follow_up)
    )
  end

  @spec catalog_failure(boolean(), boolean(), SessionStart.follow_up()) :: StartFailure.t()
  defp catalog_failure(hooks?, recover?, follow_up),
    do: StartFailure.catalog_unavailable(StartRequest.new(hooks?, recover?, follow_up))
end
