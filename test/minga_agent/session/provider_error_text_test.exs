defmodule MingaAgent.Session.ProviderErrorTextTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Event
  alias MingaAgent.Session

  test "Codex auth failures suggest /login instead of /auth openai_codex" do
    event = %Event.Error{kind: :auth_failed, message: "missing oauth"}
    message = Session.transcript_error_message(event, "openai_codex")
    assert message =~ "/login"
    refute message =~ "/auth openai_codex"
  end

  test "structured provider errors render friendly transcript copy" do
    context_text =
      "Apple context limit is 4096 tokens; input uses 4110 with 512 reserved for output"

    cases = [
      {:context_transition_required, "test", "private provider payload api_key=not-for-display",
       Event.Error.context_transition_message()},
      {:rate_limited, "anthropic", "rate limited",
       "The model provider is rate limiting requests. Wait a moment, then try again."},
      {:unreachable, "anthropic", "nxdomain",
       "Couldn't reach the model provider. Check your network connection, then try again."},
      {:provider_error, "apple", context_text, context_text},
      {:provider_error, "anthropic", "boom",
       "The model provider returned an unexpected error. Open Messages for details, or pick another configured model with /model."}
    ]

    for {kind, provider, message, expected} <- cases do
      assert Session.transcript_error_message(
               %Event.Error{kind: kind, message: message},
               provider
             ) ==
               expected
    end
  end

  test "a usage limit keeps the provider's sentence and text-only reports name no reset" do
    limit = %MingaAgent.UsageLimit{service: "ChatGPT", plan: "pro"}

    sentence =
      "Your ChatGPT Pro usage limit is reached. Choose another model with /model to continue now."

    event = Event.Error.usage_limit(limit, sentence, "openai_codex")
    assert Session.transcript_error_message(event, "openai_codex") == sentence

    cases = [
      {"429 Too Many Requests: {\"type\":\"usage_limit_reached\"}",
       "Your plan's usage limit is reached. Choose another model with /model to continue now."},
      {"429 Too Many Requests",
       "The model provider is rate limiting requests. Wait a moment, then try again."}
    ]

    for {message, expected} <- cases do
      assert Session.transcript_error_message(%Event.Error{message: message}, "custom") ==
               expected
    end
  end
end
