defmodule Minga.Test.Storyboard.Scenarios.Search do
  @moduledoc "Registry entries for the `search` journey: buffer search, project search, quickfix."

  import ExUnit.Assertions
  import Minga.Test.Storyboard.Assertions

  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model

  @doc "Every `search` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.built("search.buffer.no_results",
        reach: "1 /limit_lable ↩",
        recognize: &(is_binary(&1.echo) and &1.echo =~ ~r/^No matches for/),
        checks: [
          Check.new("the echo line says nothing matched and names the wider search", fn model ->
            assert_notice(model, "No matches for “limit_lable” in this buffer", [
              {"SPC s p", "search the project"}
            ])
          end)
        ]
      ),
      Entry.built("search.project.no_results",
        start: [directory_workspace: true],
        reach: "1 SPC s p limit_lable ↩",
        recognize: &Model.empty_picker?(&1, ~r/search project/i, ~r/^No results/),
        checks: [
          Check.new(
            "no results say what was skipped and offer wider searches as rows",
            fn model ->
              assert_empty_state(model,
                title: "No results for “limit_lable”.",
                description: "Ignored and hidden files were skipped.",
                actions: [
                  {"-- -u", "Search ignored files too"},
                  {"--hidden", "Search hidden files too"},
                  {"-- -uu", "Search all files"}
                ]
              )
            end
          ),
          Check.new(
            "the prompt keeps the keyboard, so typing edits the query",
            &assert_focus(&1, :picker)
          )
        ]
      ),
      Entry.built("search.quickfix",
        start: [file_picker_inventory: ["lib/retry_one.ex", "lib/retry_two.ex"]],
        reach: "1 SPC SPC retry ⌃q",
        recognize: &quickfix_drawer?/1,
        checks: [
          Check.new(
            "the focused drawer names the count and source and offers its keys",
            fn model ->
              drawer = model.ui.quickfix_drawer
              assert drawer.focused?
              assert drawer.title =~ ~r/^Quickfix 2 · from /
              assert drawer.selected == 1

              assert drawer.rows |> Tuple.to_list() |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
                       ["lib/retry_one.ex:1", "lib/retry_two.ex:1"]

              assert_focus(model, :quickfix)
            end
          )
        ]
      ),
      Entry.built("search.buffer",
        reach: "1 /",
        recognize: &(&1.mode == :search and not Model.open?(&1, :which_key))
      )
    ]
  end

  @spec quickfix_drawer?(Model.t()) :: boolean()
  defp quickfix_drawer?(%Model{ui: %{quickfix_drawer: %{offer: offer, focused?: true}}}),
    do: offer > 0

  defp quickfix_drawer?(_model), do: false
end
