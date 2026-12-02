defmodule Minga.Test.Storyboard.Scenarios.Errors do
  @moduledoc "Registry entries for the `errors` journey: crash notices and persistent problems."

  import ExUnit.Assertions

  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model

  @doc "Every `errors` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.pending(
        "errors.crash_reconnect",
        4027,
        "no surface ticket names the crash notice yet; the epic owns it"
      ),
      Entry.built("errors.lsp_failed",
        start: [recovery_problem: :lsp],
        reach: "1",
        recognize: &recovery_visible?(&1, "expert failed"),
        checks: [
          Check.new("the modeline names the failed server and offers recovery", fn model ->
            assert_recovery(model, "expert failed", "expert failed", [
              "Restart · SPC c l r",
              "Details · SPC c l i",
              "Manage tools · SPC c l I"
            ])
          end)
        ]
      ),
      Entry.built("errors.config_error",
        start: [recovery_problem: :config],
        reach: "1",
        recognize: &recovery_visible?(&1, "Config failed to load"),
        checks: [
          Check.new("the card names the source and the modeline shows defaults", fn model ->
            assert %{body: "config.exs:3: Unexpected closing parenthesis"} =
                     recovery_note(model, "Config failed to load")

            assert_recovery(model, "Config failed to load", "config: defaults", [
              "Open config · SPC f p",
              "Reload · SPC h r"
            ])
          end)
        ]
      )
    ]
  end

  @spec recovery_visible?(Model.t(), String.t()) :: boolean()
  defp recovery_visible?(model, title) do
    match?(%{surface: :editor}, model.focus) and not Model.transient_open?(model) and
      recovery_note(model, title) != nil
  end

  @spec recovery_note(Model.t(), String.t()) :: map() | nil
  defp recovery_note(%Model{ui: %{notifications: %{items: items}}}, title),
    do: Enum.find(items, &(&1.title == title))

  defp recovery_note(%Model{}, _title), do: nil

  @spec assert_recovery(Model.t(), String.t(), String.t(), [String.t()]) :: Model.t()
  defp assert_recovery(model, title, problem, action_labels) do
    assert %{level: :error, actions: actions} = recovery_note(model, title)
    assert Enum.map(actions, & &1.label) == action_labels

    assert Enum.any?(Model.modeline_segments(model), fn segment ->
             segment.id == :problem and segment.text == problem and segment.drop == 0
           end)

    model
  end
end
