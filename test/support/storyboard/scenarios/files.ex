defmodule Minga.Test.Storyboard.Scenarios.Files do
  @moduledoc "Registry entries for the `files` journey: the switcher, the file tree and file lists."

  import ExUnit.Assertions
  import Minga.Test.Storyboard.Assertions

  alias Minga.Events.LogMessageEvent
  alias Minga.RenderModel.UI.OutputDrawer
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model

  @index_ready "Workspace index is ready."
  @snippets_reloaded "Snippet definitions reloaded."
  @git_warning "Could not refresh Git status. Try opening Git status again."
  @index_ready_event %LogMessageEvent{
    level: :info,
    text: @index_ready,
    occurred_at: ~U[2026-01-01 09:41:02Z]
  }

  @doc "Every `files` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.pending(
        "files.switcher",
        4056,
        "the SPC , switcher drawer with pinned, changed and recent"
      ),
      Entry.built("files.switcher.no_match",
        reach: "1 SPC , chrome_stat_test",
        recognize: &Model.empty_picker?(&1, ~r/switch buffer/i, ~r/^Nothing matches/),
        checks: [
          Check.new(
            "no match says what was searched and offers create and search rows",
            fn model ->
              assert_empty_state(model,
                title: "Nothing matches “chrome_stat_test”.",
                description: "Searched 1 open buffer.",
                actions: [
                  {"new file", "Create chrome_stat_test"},
                  {"SPC s p", "Search the project for chrome_stat_test"}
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
      Entry.built("files.tree.empty",
        # A folder you just made beside the open file: dirs sort first, so it is the row above the file.
        start: [empty_dirs: ["lib/ledger/search/adapters"]],
        reach: "1 SPC o p k .",
        recognize: &(Model.open?(&1, :file_tree) and &1.ui.file_tree.status == :empty),
        checks: [
          Check.new(
            "an empty folder says so and offers a new file or folder in the tree's own keys",
            fn model ->
              assert_empty_state(model,
                title: "adapters/ is empty.",
                description: "Make the first file or folder here.",
                actions: [{"a", "New file"}, {"A", "New folder"}]
              )
            end
          ),
          Check.new(
            "the tree keeps the keyboard, so j and k move the steps",
            &assert_focus(&1, :file_tree)
          )
        ]
      ),
      Entry.built("files.messages",
        start: [
          initial_file: true,
          log_messages: [
            @index_ready_event,
            %LogMessageEvent{
              level: :debug,
              text: "Reused the workspace index cache.",
              occurred_at: ~U[2026-01-01 09:41:03Z]
            },
            %LogMessageEvent{
              level: :info,
              text: @snippets_reloaded,
              occurred_at: ~U[2026-01-01 09:41:04Z]
            },
            %LogMessageEvent{
              level: :warning,
              text: @git_warning,
              occurred_at: ~U[2026-01-01 09:41:09Z]
            }
          ]
        ],
        reach: "SPC b m",
        click_reach: output_click_path(?m),
        recognize: &output_title?(&1, "Messages"),
        checks: [
          Check.new(
            "opens one focused list, excludes debug, and follows its newest row",
            fn model ->
              assert_focus(model, :output)
              drawer = model.ui.output_drawer
              assert %{focused: true, level_mask: 14, query: "", follow: true} = drawer

              assert [
                       %{text: @index_ready, level: 1, ts_secs: 34_862},
                       %{text: @snippets_reloaded, level: 1, ts_secs: 34_864},
                       %{text: @git_warning, level: 2, ts_secs: 34_869, id: latest}
                     ] = OutputDrawer.rows_since(drawer, 0)

              assert drawer.selected_id == latest
            end
          )
        ]
      ),
      Entry.built("files.warnings",
        start: [initial_file: true, log_messages: [@index_ready_event]],
        reach: "SPC b W",
        click_reach: output_click_path(?W),
        recognize: &output_title?(&1, "Warnings"),
        checks: [
          Check.new(
            "keeps focus in the empty warnings list and hides informational output",
            fn model ->
              assert_focus(model, :output)
              drawer = model.ui.output_drawer
              assert %{focused: true, level_mask: 12, query: "", selected_id: 0} = drawer
              assert OutputDrawer.rows_since(drawer, 0) == []
            end
          )
        ]
      ),
      Entry.built("files.file_list",
        start: [file_picker_inventory: for(index <- 1..12, do: "lib/retry_#{index}.ex")],
        reach: "1 SPC SPC retry ⌃. E",
        recognize: &file_list?/1,
        checks: [
          Check.new("the export leaves the picker and focuses a real buffer", fn model ->
            assert_focus(model, :editor)
          end)
        ]
      ),
      Entry.built("files.project_find",
        start: [file_picker_inventory: ["lib/retry_one.ex", "lib/retry_two.ex"]],
        reach: "1 SPC SPC",
        # Mode pill, then the Find file in project row.
        click_reach: [
          {:gui_action, {:empty_state_activate, "recent-1"}},
          {:gui_action, {:execute_command, "which_key_open"}},
          {:gui_action, {:which_key_press, "SPC", ?\s, 0}}
        ],
        recognize: &(Model.open?(&1, :picker) and &1.picker_title =~ ~r/find file/i)
      )
    ]
  end

  @spec output_click_path(non_neg_integer()) :: [Minga.Test.Storyboard.Session.click()]
  defp output_click_path(key) do
    [
      {:gui_action, {:execute_command, "which_key_open"}},
      {:gui_action, {:which_key_press, "SPC", ?b, 0}},
      {:gui_action, {:which_key_press, "SPC b", key, 0}}
    ]
  end

  @spec output_title?(Model.t(), String.t()) :: boolean()
  defp output_title?(%Model{ui: %{output_drawer: %{offer: offer, title: title}}}, title),
    do: offer > 0

  defp output_title?(%Model{}, _title), do: false

  @spec file_list?(Model.t()) :: boolean()
  defp file_list?(%Model{focus: %{surface: :editor}} = model) do
    Enum.any?(
      Model.modeline_segments(model),
      &(&1.id == :filename and &1.text == "*file-list* [RO]")
    )
  end

  defp file_list?(%Model{}), do: false
end
