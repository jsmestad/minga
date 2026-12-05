defmodule MingaEditor.State.Conversation do
  @moduledoc "Editor presentation and attachment for one SessionManager identity."

  alias Minga.Project.Root
  alias MingaAgent.EventLog.EventRecord
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.UIState
  alias MingaEditor.State.Conversation.RemoteSession

  @type id :: String.t()
  @type t :: %__MODULE__{
          id: id(),
          session: pid() | nil,
          status: MingaEditor.State.Agent.display_status(),
          remote_session: RemoteSession.t() | nil,
          remote_driver: MingaEditor.Remote.SessionClient.Attachment.t() | nil,
          ui: UIState.t(),
          project_root: String.t() | nil,
          launch_folder: WorkingFolder.launch_selection(),
          pending_catchup_events: [EventRecord.t()]
        }

  @enforce_keys [:id, :ui]
  defstruct [
    :id,
    :ui,
    :session,
    :remote_session,
    :remote_driver,
    :project_root,
    status: :idle,
    launch_folder: {{:unavailable, :not_recorded}, nil},
    pending_catchup_events: []
  ]

  @spec new(id(), UIState.t(), String.t() | nil) :: t()
  def new(id, %UIState{} = ui, project_root \\ nil) when is_binary(id),
    do: %__MODULE__{id: id, ui: ui, project_root: canonical_project_root(project_root)}

  @doc "Retains the folder selection for a local launch, including a retry."
  @spec pin_launch_folder(t(), WorkingFolder.launch_selection()) :: t()
  def pin_launch_folder(%__MODULE__{} = conversation, selection),
    do: %{conversation | launch_folder: selection}

  @spec in_project(t(), String.t() | nil) :: t()
  def in_project(%__MODULE__{project_root: root} = conversation, root), do: conversation

  def in_project(%__MODULE__{} = conversation, root),
    do: %{conversation | project_root: canonical_project_root(root)}

  @spec canonical_project_root(String.t() | nil) :: String.t() | nil
  defp canonical_project_root(nil), do: nil

  defp canonical_project_root(root) do
    case Root.canonical_path(root) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> root
    end
  end

  @spec attach(t(), pid()) :: t()
  def attach(%__MODULE__{} = conversation, session) when is_pid(session),
    do: %{conversation | session: session}

  @spec session_ended(t(), :idle | :error) :: t()
  def session_ended(%__MODULE__{} = conversation, status),
    do: %{conversation | session: nil, status: status, remote_driver: nil}

  @spec refresh_session_pid(t(), pid(), pid()) :: t()
  def refresh_session_pid(%__MODULE__{session: previous} = conversation, previous, replacement),
    do: attach(conversation, replacement)

  def refresh_session_pid(%__MODULE__{} = conversation, _previous, _replacement), do: conversation

  @spec set_remote_session(t(), RemoteSession.t() | nil) :: t()
  def set_remote_session(%__MODULE__{} = conversation, remote_session),
    do: %{conversation | remote_session: remote_session}

  @spec set_remote_driver(t(), MingaEditor.Remote.SessionClient.Attachment.t() | nil) :: t()
  def set_remote_driver(%__MODULE__{} = conversation, driver),
    do: %{conversation | remote_driver: driver}

  @spec set_status(t(), MingaEditor.State.Agent.display_status()) :: t()
  def set_status(%__MODULE__{} = conversation, status), do: %{conversation | status: status}

  @spec set_ui(t(), UIState.t()) :: t()
  def set_ui(%__MODULE__{} = conversation, %UIState{} = ui), do: %{conversation | ui: ui}

  @spec set_pending_catchup_events(t(), [EventRecord.t()]) :: t()
  def set_pending_catchup_events(%__MODULE__{} = conversation, events),
    do: %{conversation | pending_catchup_events: events}

  @spec render_snapshot(t()) :: t()
  def render_snapshot(%__MODULE__{ui: ui} = conversation),
    do: %{set_ui(conversation, UIState.render_snapshot(ui)) | remote_driver: nil}

  @spec retire_prompt_buffer(t(), pid()) :: t()
  def retire_prompt_buffer(%__MODULE__{ui: ui} = conversation, pid),
    do: set_ui(conversation, UIState.retire_prompt_buffer(ui, pid))
end
