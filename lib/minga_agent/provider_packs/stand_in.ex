defmodule MingaAgent.ProviderPacks.StandIn do
  @moduledoc """
  A scripted stand-in agent for instances that `scripts/minga-drive` drives.

  When the driver socket (`MINGA_DRIVER_SOCKET`) is set and `MINGA_DRIVE_AGENT_SCRIPT` names a script file, this process reads the script, owns it, and registers the `minga-drive` model route as `{:bundle, :stand_in_agent}`. A session on the `minga-drive:stand-in` model then gets its replies and file edits from the script (`MingaAgent.ProviderPacks.StandIn.Script` describes the format) through Minga's own native loop, so tool calls, approvals, review records and Tasks behave as they do with a real model, with no network or credentials.

  Only builds with `config :minga, stand_in_agent: true` can start it, and only `config/dev.exs` sets it, so a release or a test run ignores the variables; tests start it with `enabled?: true`. Without them it does not start. A script that cannot be read or parsed stops startup, so a driven instance fails loudly and its log says why.
  """

  use GenServer

  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ProviderPacks.StandIn.{Route, Script}

  @enabled Application.compile_env(:minga, :stand_in_agent, false)
  @route_id "minga-drive"

  @typedoc "Environment variables, as `System.get_env/0` returns them."
  @type env :: %{optional(String.t()) => String.t()}

  @typedoc "The stand-in's state: the script it plays."
  @type state :: %{turns: Script.t()}

  @doc "Returns the source used for the stand-in's route."
  @spec source() :: {:bundle, :stand_in_agent}
  def source, do: {:bundle, :stand_in_agent}

  @doc "Returns the model reference a session uses to talk to the stand-in."
  @spec model_reference() :: String.t()
  def model_reference, do: "#{@route_id}:#{Route.model().id}"

  @doc """
  Starts the stand-in when the environment asks for it, and is ignored otherwise.

  Options: `:env` (defaults to the process environment), `:enabled?` (defaults to the build's `:stand_in_agent` setting), `:registry` (the inference route registry) and `:name`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :worker
    }
  end

  @doc "Returns the script the stand-in plays, or `{:error, :not_running}` when it did not start."
  @spec script(GenServer.server()) :: {:ok, Script.t()} | {:error, :not_running}
  def script(server \\ __MODULE__) do
    GenServer.call(server, :script)
  catch
    :exit, _reason -> {:error, :not_running}
  end

  @impl true
  @spec init(keyword()) :: {:ok, state()} | :ignore | {:stop, term()}
  def init(opts) do
    env = Keyword.get_lazy(opts, :env, &System.get_env/0)
    enabled? = Keyword.get(opts, :enabled?, @enabled)

    case script_path(enabled?, env) do
      nil -> :ignore
      path -> start_script(path, Keyword.get(opts, :registry, InferenceRouteRegistry))
    end
  end

  @impl true
  def handle_call(:script, _from, state), do: {:reply, {:ok, state.turns}, state}

  @spec script_path(boolean(), env()) :: String.t() | nil
  defp script_path(true, %{"MINGA_DRIVER_SOCKET" => socket, "MINGA_DRIVE_AGENT_SCRIPT" => path})
       when socket != "" and path != "",
       do: path

  defp script_path(_enabled?, _env), do: nil

  @spec start_script(String.t(), GenServer.server()) :: {:ok, state()} | {:stop, term()}
  defp start_script(path, registry) do
    with {:ok, text} <- read(path),
         {:ok, turns} <- Script.parse(text),
         {:ok, _reporter} <- register(registry) do
      {:ok, %{turns: turns}}
    else
      {:error, reason} -> {:stop, {:stand_in_agent_script, path, reason}}
    end
  end

  @spec read(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp read(path) do
    case File.read(path) do
      {:ok, text} -> {:ok, text}
      {:error, reason} -> {:error, "cannot read the script: #{:file.format_error(reason)}"}
    end
  end

  @spec register(GenServer.server()) :: {:ok, term()} | {:error, term()}
  defp register(registry) do
    InferenceRouteRegistry.register(registry,
      source: source(),
      id: @route_id,
      module: Route,
      display_name: "Stand-in agent (minga-drive)"
    )
  end
end
