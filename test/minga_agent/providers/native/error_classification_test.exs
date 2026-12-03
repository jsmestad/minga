defmodule MingaAgent.Providers.Native.ErrorClassificationTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Event
  alias MingaAgent.Providers.Native

  test "string-only provider errors classify auth, rate limit, and network failures" do
    cases = [
      {"Unauthorized", :auth_failed},
      {"invalid_api_key", :auth_failed},
      {"401", :auth_failed},
      {"403", :auth_failed},
      {"API rate limited", :rate_limited},
      {"rate limit", :rate_limited},
      {"429", :rate_limited},
      {"timeout", :unreachable},
      {"nxdomain", :unreachable},
      {"econnrefused", :unreachable}
    ]

    for {reason, kind} <- cases do
      assert %Event.Error{kind: ^kind, provider: "anthropic"} =
               Native.classified_error_event(reason, reason, "anthropic")
    end
  end

  test "Codex auth failures suggest /login instead of /auth openai_codex" do
    assert %Event.Error{kind: :auth_failed, message: message} =
             Native.classified_error_event("Unauthorized", "Unauthorized", "openai_codex")

    assert message =~ "/login"
    refute message =~ "/auth openai_codex"
  end

  test "a Codex model the ChatGPT account cannot use points to available routes" do
    reason = %{
      reason: "HTTP 400",
      status: 400,
      response_body: %{
        "detail" =>
          "The 'gpt-5.3-codex' model is not supported when using Codex with a ChatGPT account."
      }
    }

    assert %Event.Error{kind: :invalid_model, message: message} =
             Native.classified_error_event("HTTP 400", reason, "openai_codex")

    assert message =~ "ChatGPT account"
    assert message =~ "/model"
  end
end
