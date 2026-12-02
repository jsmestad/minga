defmodule MingaAgent.ProviderPacks.StandIn.Route do
  @moduledoc """
  The contributed model route behind the stand-in agent.

  It answers each turn request with the events `MingaAgent.ProviderPacks.StandIn.Script` plays for it, so the native agent loop runs the stand-in's tool calls, approvals and review records exactly as it does for a real model. Title and summary requests get fixed text and never consume the script. It makes no network calls and needs no credentials.
  """

  @behaviour MingaAgent.InferenceRoute

  alias MingaAgent.InferenceRoute.{ConversationRef, Model, Request, Response}
  alias MingaAgent.ProviderPacks.StandIn
  alias MingaAgent.ProviderPacks.StandIn.Script

  @doc "Returns the one model the stand-in offers."
  @spec model() :: Model.t()
  def model do
    {:ok, model} =
      Model.new(
        id: "stand-in",
        display_name: "Stand-in agent",
        context_window: 200_000,
        max_output: 32_000,
        reasoning_levels: ["off"],
        tools?: true,
        images_in?: false,
        tool_result_images?: false,
        compaction: :native,
        usage: :none,
        cost: :subscription
      )

    model
  end

  @impl true
  @spec models(keyword()) :: [Model.t()]
  def models(_config), do: [model()]

  @impl true
  @spec availability(String.t(), MingaAgent.InferenceRoute.route_credential()) ::
          MingaAgent.InferenceRoute.availability()
  def availability(_route_id, _credential), do: {:ready, "scripted"}

  @impl true
  @spec stream(Request.t()) :: {:ok, Response.t()} | {:error, term()}
  def stream(%Request{conversation: %ConversationRef{purpose: :title}}),
    do: respond([{:text, "Stand-in conversation"}, {:finish, :stop}])

  def stream(%Request{conversation: %ConversationRef{purpose: :summary}}),
    do: respond([{:text, "The stand-in agent followed its script."}, {:finish, :stop}])

  def stream(%Request{messages: messages}) do
    case StandIn.script() do
      {:ok, turns} -> respond(Script.respond(turns, messages))
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  @spec classify_error(term()) :: {MingaAgent.Event.Error.kind(), String.t()}
  def classify_error(:not_running),
    do: {:provider_error, "The stand-in agent is not running in this instance."}

  def classify_error(_reason), do: {:provider_error, "The stand-in agent failed."}

  @spec respond([MingaAgent.InferenceRoute.Event.t()]) :: {:ok, Response.t()}
  defp respond(events), do: {:ok, %Response{events: events, cancel: fn -> :ok end}}
end
