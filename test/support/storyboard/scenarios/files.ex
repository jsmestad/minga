defmodule Minga.Test.Storyboard.Scenarios.Files do
  @moduledoc "Registry entries for the `files` journey: the switcher, the file tree and file lists."

  import ExUnit.Assertions, only: [assert: 1]
  import Minga.Test.Storyboard.Assertions

  alias Minga.Events.LogMessageEvent
  alias Minga.RenderModel.UI.OutputDrawer
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Buffer.EditSource
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Session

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
      Entry.built("files.switcher",
        start: [
          minga: {:thinking, :in_file},
          file_picker_inventory: ["lib/retry_one.ex", "lib/retry_two.ex"],
          # Your unsaved edit in another open file, seeded so it does not race the file opening.
          review_neighbor:
            {"lib/ledger/workspace/root.ex",
             [Session.fixture_edit("lib/ledger/workspace/root.ex", 0, "Root", "RootKind", :user)]},
          review_task: [id: "limits", title: "Update the usage limit"],
          review_edits: [
            Session.fixture_edit(
              Session.default_file(),
              380,
              ~S'"#{label} timed out"',
              ~S'"#{label} timed out after #{div(@search_timeout_ms, 1000)} s"',
              EditSource.minga("limits", "guard")
            )
          ]
        ],
        # Two files visited; ⌃T pins one found by name, then backspace clears the query.
        # Pinning by name keeps the reach independent of how two visits in the same second are ordered.
        reach:
          "SPC SPC retry_one ↩ SPC SPC retry_two ↩ SPC , retry_two ⌃t" <>
            String.duplicate(" ⌫", 9),
        recognize: &switcher?/1,
        checks: [
          Check.new(
            "Pinned, Changed and Recent come in that order, Minga's changes inside Changed under their task",
            fn model ->
              assert switcher_sections(model) == [
                       {"Pinned", nil, "retry_two.ex", "SPC 1"},
                       {"Changed", nil, "root.ex", "unsaved"},
                       {"Changed", "Minga · Update the usage limit · Working",
                        "project_search.ex", "1 change · unsaved"},
                       {"Recent", nil, "retry_one.ex", "now"}
                     ]

              model
            end
          ),
          Check.new(
            "the prompt keeps the keyboard, so typing edits the query",
            &assert_focus(&1, :picker)
          )
        ]
      ),
      Entry.built("files.switcher.no_match",
        # The board shows a project-backed no-match, not a standalone file with no active project.
        start: [file_picker_inventory: []],
        reach: "1 SPC , chrome_stat_test",
        recognize: &switcher_no_match?/1,
        checks: [
          Check.new(
            "no match says what was searched and offers create and search rows",
            fn model ->
              assert_empty_state(model,
                title: "Nothing matches “chrome_stat_test”.",
                description: "Searched 1 file.",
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
        recognize:
          &(Model.open?(&1, :picker) and not Model.open?(&1, :act_menu) and
              &1.picker_title =~ ~r/find file/i)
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

  @sections ["Pinned", "Changed", "Recent"]
  @ctrl MingaEditor.Input.mod_ctrl()

  @spec switcher?(Model.t()) :: boolean()
  # The switcher is the Find file picker that binds ⌃V to open the highlighted file in a split; SPC SPC's Find file does not.
  # It stays recognized without rows (no project and nothing open), but not under its own act menu or its no-match state.
  defp switcher?(%Model{ui: %{picker: %{visible?: true, empty: nil, keys: keys}}} = model) do
    model.picker_title =~ ~r/find file/i and not Model.open?(model, :act_menu) and
      Enum.any?(keys, &match?(%{codepoint: ?v, modifiers: @ctrl}, &1))
  end

  defp switcher?(%Model{}), do: false

  @spec section?(String.t()) :: boolean()
  defp section?(group), do: group in @sections

  # The switcher's no-match counts every file it searched; Find file names the project (`in this project`).
  @spec switcher_no_match?(Model.t()) :: boolean()
  defp switcher_no_match?(%Model{ui: %{picker: %{empty: %{why: why}}}} = model) do
    Model.empty_picker?(model, ~r/find file/i, ~r/^Nothing matches/) and
      not String.ends_with?(why, "in this project.")
  end

  defp switcher_no_match?(%Model{}), do: false

  # The section rows, as {section, task sub-header or nil, file name, annotation}; a row's label leads with its file icon.
  @spec switcher_sections(Model.t()) :: [{String.t(), String.t() | nil, String.t(), String.t()}]
  defp switcher_sections(%Model{ui: %{picker: %{items: items}}}) do
    for %{group: group, subgroup: subgroup, label: label, annotation: annotation} <- items,
        section?(group) do
      {group, if(subgroup != "", do: subgroup),
       label |> String.split(" ", parts: 2) |> List.last(), annotation}
    end
  end

  @spec file_list?(Model.t()) :: boolean()
  defp file_list?(%Model{focus: %{surface: :editor}} = model) do
    Enum.any?(
      Model.modeline_segments(model),
      &(&1.id == :filename and &1.text == "*file-list* [RO]")
    )
  end

  defp file_list?(%Model{}), do: false
end
