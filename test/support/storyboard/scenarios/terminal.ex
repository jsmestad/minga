defmodule Minga.Test.Storyboard.Scenarios.Terminal do
  @moduledoc "Registry entries for the `terminal` journey: the built-in terminal and Minga's shell."

  import ExUnit.Assertions
  import Minga.Test.Storyboard.Assertions

  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model

  @report [
    {:true_color, :detected, :known_terminal},
    {:styled_underlines, :detected, :user},
    {:underline_color, :fallback, :timeout},
    {:kitty_keyboard, :detected, :answered},
    {:synchronized_output, :missing, :answered},
    {:focus_reporting, :pending, :unsettled},
    {:clipboard_osc52, :fallback, :answered}
  ]

  @doc "Every `terminal` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.pending("terminal.drawer", 4060, "a shell in a terminal buffer"),
      Entry.pending("terminal.minga_shell", 4061, "Minga's shell work is visible"),
      Entry.built("terminal.capabilities",
        start: [
          terminal_report: @report,
          options: [terminal_features: %{styled_underlines: :on, underline_color: :on}]
        ],
        reach: "1 : checkhealth SPC terminal ↩",
        click_reach: {:pending, 4062},
        recognize: &capability_page?/1,
        checks: [
          Check.new("the editor focuses the read-only Help split", fn model ->
            assert Enum.any?(
                     Model.modeline_segments(model),
                     &(&1.id == :filename and &1.text == "*Help* [RO]")
                   )

            model |> assert_mode(:normal) |> assert_focus(:editor)
          end),
          Check.new(
            "the report distinguishes observed, pending, fallback, and unused features",
            fn model ->
              assert model.help_text =~ ~r/24-bit colour\s+detected\s+a terminal known to have it/

              assert model.help_text =~
                       ~r/Underline colour\s+fallback\s+the terminal did not answer/

              assert model.help_text =~ "Minga uses an underline in the text colour."
              assert model.help_text =~ ~r/Focus awareness\s+asking/
              assert model.help_text =~ ~r/Tab title\s+not used yet/
              model
            end
          ),
          Check.new(
            "only the override missing from the running report is not applied",
            fn model ->
              assert model.help_text =~
                       ~r/Curly and dotted underlines\s+detected\s+you forced it\n/

              assert model.help_text =~
                       ~r/Underline colour\s+fallback[^\n]+\(your config says on: not applied\)\n/

              assert model.help_text =~ "Set in your config, not applied: underline_color on."
              model
            end
          )
        ]
      ),
      Entry.pending("terminal.drawer.normal", 4060, "Normal mode in the terminal drawer"),
      Entry.pending(
        "terminal.failed_block.menu",
        4061,
        "commands become blocks with an act menu"
      ),
      Entry.pending("terminal.minga_shell.approval", 4061, "approving Minga's shell command"),
      Entry.pending("terminal.window", 4060, "a terminal in the current window"),
      Entry.pending("terminal.exited", 4060, "what is left after the shell exits"),
      Entry.pending("terminal.plain", 4060, "a terminal without shell integration")
    ]
  end

  @spec capability_page?(Model.t()) :: boolean()
  defp capability_page?(%Model{help_text: <<"Terminal\n", _::binary>>}),
    do: true

  defp capability_page?(_model), do: false
end
