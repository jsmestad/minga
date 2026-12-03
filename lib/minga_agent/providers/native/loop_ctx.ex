defmodule MingaAgent.Providers.Native.LoopCtx do
  @moduledoc """
  Immutable parameters captured for one native agent turn loop.

  `turn_pid` is the process that runs the turn. It holds the leases on the buffers the turn's file edits use, so a buffer opened only for Minga closes when the turn ends (ADR-0012, decision 8).
  """

  alias MingaAgent.ModelSelection
  alias MingaAgent.ProjectView
  alias MingaAgent.Session.Request

  @enforce_keys [
    :provider_pid,
    :request,
    :generation,
    :selection,
    :config,
    :tools,
    :project_root,
    :working_folder,
    :tool_metadata,
    :max_retries,
    :llm_client,
    :hook_runner,
    :max_turns,
    :max_cost
  ]
  defstruct [
    :provider_pid,
    :request,
    :generation,
    :selection,
    :config,
    :tools,
    :project_root,
    :working_folder,
    :project_view,
    :fork_store,
    :tool_metadata,
    :changeset,
    :max_retries,
    :llm_client,
    :hook_runner,
    :max_turns,
    :max_cost,
    :session_pid,
    :turn_pid,
    :tool_deadline_clock,
    inference_routes: MingaAgent.InferenceRouteRegistry,
    history_projection: :unchanged,
    turn_count: 0,
    session_cost: 0.0
  ]

  @type t :: %__MODULE__{
          provider_pid: pid(),
          request: Request.t(),
          generation: pos_integer(),
          selection: ModelSelection.t(),
          config: MingaAgent.Config.t(),
          tools: [term()],
          project_root: String.t(),
          working_folder: MingaAgent.WorkingFolder.t(),
          project_view: ProjectView.t() | nil,
          fork_store: pid() | nil,
          tool_metadata: map(),
          changeset: pid() | nil,
          max_retries: non_neg_integer(),
          llm_client: term(),
          hook_runner: MingaAgent.Providers.Native.hook_runner(),
          max_turns: pos_integer(),
          max_cost: float() | nil,
          session_pid: pid(),
          turn_pid: pid() | nil,
          tool_deadline_clock: {pid(), reference(), non_neg_integer()} | nil,
          inference_routes: GenServer.server(),
          history_projection:
            :unchanged | {:ok, non_neg_integer(), [ReqLLM.Message.t()]} | {:error, term()},
          turn_count: non_neg_integer(),
          session_cost: float()
        }
end
