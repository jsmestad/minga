defmodule MingaAgent.ProjectView.Backend do
  @moduledoc """
  Behaviour for workspace project view backends.

  Backends implement file access for one workspace-local view. Callers use `MingaAgent.ProjectView`; backend modules stay hidden behind the facade.
  """

  alias MingaAgent.ProjectView

  @typedoc "Backend-owned reference, usually a pid or small state map."
  @type ref :: term()

  @typedoc "Directory listing entry."
  @type directory_entry :: %{name: String.t(), type: :file | :directory}

  @typedoc "Backend capability flags."
  @type capabilities :: %{
          isolation: :none | :overlay,
          mutates_project_root: boolean(),
          supports_promote: boolean(),
          supports_discard: boolean(),
          supports_command_env: boolean()
        }

  @callback read_file(ProjectView.t(), String.t()) :: {:ok, binary()} | {:error, term()}
  @callback resolve_source(ProjectView.t(), String.t()) ::
              {:ok, ProjectView.Source.t()} | {:error, term()}
  @typedoc """
  Options for a conditional mutation.

  - `:on_wait`: called with the buffer's pid when the edit starts waiting for you to save that buffer (ADR-0012, decision 4).
  - `:lease_holder`: the process whose life the buffer lease lasts, normally the task's turn (ADR-0012, decision 8). Defaults to the calling process.
  - `:admission`: asks the session to grant the buffer a one-shot effect permit.
  - `:planned_target`: pins the path and, if open, the owner observed when a batch was planned.
  """
  @type mutate_opt ::
          {:on_wait, (pid() -> term())}
          | {:lease_holder, pid()}
          | {:admission,
             (pid() ->
                {:ok, Minga.Buffer.FileMutation.Admission.t()} | {:error, :stale_invocation})}
          | {:planned_target, planned_target()}

  @type planned_target ::
          {requested :: String.t(), resolved :: String.t(), pid() | nil,
           MingaAgent.Changeset.PublicationTarget.stamp()}

  @callback conditional_mutate(
              ProjectView.t(),
              String.t(),
              Minga.Buffer.FileMutation.expectation(),
              Minga.Buffer.FileMutation.operation(),
              [mutate_opt()]
            ) :: {:ok, Minga.Buffer.FileMutation.Receipt.t()} | {:error, term()}
  @callback write_file(ProjectView.t(), String.t(), binary()) :: :ok | {:error, term()}
  @callback edit_file(ProjectView.t(), String.t(), String.t(), String.t()) ::
              :ok | {:error, term()}
  @callback delete_file(ProjectView.t(), String.t()) :: :ok | {:error, term()}
  @callback list_directory(ProjectView.t(), String.t()) ::
              {:ok, [directory_entry()]} | {:error, term()}
  @callback working_dir(ProjectView.t()) :: String.t() | {:error, term()}
  @callback prepare_working_dir(ProjectView.t()) :: {:ok, String.t()} | {:error, term()}
  @callback command_env(ProjectView.t()) :: [{String.t(), String.t()}] | {:error, term()}
  @callback diff(ProjectView.t()) :: {:ok, [map()]} | {:error, term()}
  @callback promote(ProjectView.t(), term()) :: :ok | {:conflict, map()} | {:error, term()}
  @callback discard_file(ProjectView.t(), String.t()) :: :ok | {:error, term()}
  @callback discard(ProjectView.t()) :: :ok | {:error, term()}
  @callback close(ProjectView.t()) :: :ok | {:error, term()}
  @callback capabilities(ProjectView.t()) :: capabilities()
end
