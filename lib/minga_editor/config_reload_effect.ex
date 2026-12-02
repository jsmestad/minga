defmodule MingaEditor.ConfigReloadEffect do
  @moduledoc """
  Generation-owned typed effect for ordinary configuration reload.

  Reload execution runs under the Editor effect scheduler on one stable resource.
  A zero-queue FIFO policy rejects duplicate requests while one reload is running
  or awaiting Editor application, avoiding concurrent mutation of config-owned
  registries. Completion is applied only after the scheduler grants the current
  Editor generation a claim.
  """

  @behaviour MingaEditor.Effect

  alias Minga.Config.LoadFailure
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.Handlers.Notifications
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState

  @resource {:config_reload, :ordinary_config}

  @enforce_keys [:reload_module, :reload_args]
  defstruct [:reload_module, :reload_args]

  @type t :: %__MODULE__{reload_module: module(), reload_args: [term()]}
  @type reload_result :: :ok | {:error, String.t()}

  @typedoc """
  What the reload left loaded: `{:loaded, failure}` carries the global config failure (nil when it evaluated), and `:unchanged` preserves the last load.
  """
  @type config_state :: {:loaded, LoadFailure.t() | nil} | :unchanged

  @doc "Builds a request on the single bounded config-reload resource."
  @spec request() :: Request.t()
  @spec request(module()) :: Request.t()
  @spec request(module(), [term()]) :: Request.t()
  def request(reload_module \\ Minga.Config, reload_args \\ [])
      when is_atom(reload_module) and is_list(reload_args) do
    effect = %__MODULE__{reload_module: reload_module, reload_args: reload_args}
    Request.new(effect, @resource, Policy.fifo(0))
  end

  @impl true
  @spec run(t()) ::
          {:ok, {reload_result(), config_state(), project_line :: String.t() | nil}}
          | {:error, term()}
  def run(%__MODULE__{reload_module: reload_module, reload_args: reload_args}) do
    {:ok, perform_reload(reload_module, reload_args)}
  rescue
    exception -> {:error, {:config_reload_exception, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {:config_reload_failure, kind, reason}}
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(
        state,
        %Outcome{value: {:completed, {result, config_state, project_line}}} = outcome
      ) do
    say_project_config(project_line)
    {finish(state, result, config_state), outcome}
  end

  # A reload that crashed reported nothing about what is loaded, so the last known state stands.
  def apply(state, %Outcome{value: {:failed, reason}} = outcome) do
    {finish(state, {:error, failure_message(reason)}, :unchanged), outcome}
  end

  def apply(state, %Outcome{} = outcome), do: {state, outcome}

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {status, _payload}})
      when status in [:completed, :failed],
      do: true

  def render?(%Outcome{}), do: false

  @doc """
  Applies user feedback for a completed reload to the current Editor state.

  A clean reload means the config loaded. After an error, `config_state` says whether the global config file evaluated: a reload the loader rejected (a restart is required) or one that crashed leaves the last load, and its state, in place.
  """
  @spec finish(EditorState.t(), reload_result(), config_state()) :: EditorState.t()
  def finish(state, result, config_state \\ :unchanged)

  def finish(state, :ok, _config_state) do
    Minga.Log.info(:editor, "Config reloaded")

    # The reload may change leader bindings, so the macOS menu bar's leader items are rebuilt with the rest of the
    # GUI config.
    state
    |> Notifications.report_config_load(nil)
    |> MingaEditor.refresh_gui_config_state()
    |> NoticeWorkflow.publish("Config reloaded")
  end

  def finish(state, {:error, message}, config_state) when is_binary(message) do
    Minga.Log.warning(:config, "Config reload error: #{message}")

    state = report_config_state(state, config_state)

    case config_state do
      {:loaded, %LoadFailure{message: ^message}} -> state
      _ -> NoticeWorkflow.publish(state, "Config reload error: #{message}")
    end
  end

  # Says in `*Messages*` which folder project-local configuration came from, or why a folder was refused.
  @spec say_project_config(String.t() | nil) :: :ok
  defp say_project_config(nil), do: :ok
  defp say_project_config(line) when is_binary(line), do: Minga.API.message(line)

  @spec perform_reload(module(), [term()]) :: {reload_result(), config_state(), String.t() | nil}
  defp perform_reload(Minga.Config, args) do
    case apply(Minga.Config, :reload_outcome, args) do
      {:evaluated, result, failure, project_message} ->
        {result, {:loaded, failure}, project_message}

      {:rejected, message} ->
        {{:error, message}, :unchanged, nil}
    end
  end

  defp perform_reload(reload_module, args),
    do: {apply(reload_module, :reload, args), :unchanged, nil}

  @spec report_config_state(EditorState.t(), config_state()) :: EditorState.t()
  defp report_config_state(state, {:loaded, failure}),
    do: Notifications.report_config_load(state, failure)

  defp report_config_state(state, :unchanged), do: state

  @spec failure_message(term()) :: String.t()
  defp failure_message({:config_reload_exception, message}), do: message

  defp failure_message({:config_reload_failure, kind, reason}),
    do: "#{kind}: #{inspect(reason)}"

  defp failure_message(reason), do: inspect(reason)
end
