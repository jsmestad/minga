defmodule MingaEditor.State.RenderCorrelationLaws do
  # Lynx invokes Lake in an external process to check each group of laws.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.RenderCorrelation

  @moduletag timeout: 120_000

  laws "an intervening render intent fences an older receipt" do
    law(
      intervening_intent_fences_receipt(),
      expects: receipt_classification() === {:stale, :superseded_intent},
      proof: ~LEAN"rfl"
    )
  end

  laws "an intervening buffer edit fences an older observation" do
    law(
      intervening_buffer_sequence_fences(),
      expects: SessionState.observation_sequence_classification(3, 2) === :stale,
      proof: ~LEAN"rfl"
    )
  end

  laws "a viewport observation requires the exact document sequence" do
    law(
      observation_at_current_sequence_is_fresh(),
      expects: SessionState.observation_sequence_classification(3, 3) === :fresh,
      proof: ~LEAN"rfl"
    )

    law(
      observation_ahead_of_current_sequence_is_stale(),
      expects: SessionState.observation_sequence_classification(3, 4) === :stale,
      proof: ~LEAN"rfl"
    )
  end

  @spec receipt_classification() ::
          {:fresh, non_neg_integer()} | {:stale, RenderCorrelation.freshness_reason()}
  def receipt_classification do
    correlation = RenderCorrelation.new()
    {correlation, old_revision} = RenderCorrelation.submit(correlation)
    {correlation, _new_revision} = RenderCorrelation.submit(correlation)
    RenderCorrelation.classify_receipt(correlation, old_revision, 100)
  end
end
