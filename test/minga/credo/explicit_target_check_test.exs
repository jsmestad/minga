Code.require_file("credo/checks/explicit_target_check.exs")

defmodule Minga.Credo.ExplicitTargetCheckTest do
  use Credo.Test.Case, async: true

  alias Minga.Credo.ExplicitTargetCheck

  @moduletag :credo

  setup_all do
    Application.ensure_all_started(:credo)
    :ok
  end

  defp check(code, params \\ []) do
    code
    |> to_source_file("lib/minga_editor/commands/example.ex")
    |> run_check(ExplicitTargetCheck, params)
  end

  test "a targeted clause cannot select its subject from active editor state" do
    for module <- [
          "MingaEditor.Commands.Example",
          "MingaEditor.Handlers.GuiActionHandler",
          "MingaEditor.Mouse",
          "MingaEditor.WindowFocus",
          "MingaEditor.TabWorkflow"
        ],
        target <- ["%Target{}", "%MingaEditor.Target{}"],
        read <- [
          "state.workspace.buffers.active",
          "state.workspace.windows.active",
          "state.active_id",
          "TabBar.active(state.tabs)",
          "Runtime.active_tab(state.shell_runtime)",
          "active_window(state)",
          "MingaEditor.State.active_window(state)"
        ] do
      """
      defmodule #{module} do
        def execute(state, #{target} = named) when is_map(state) do
          switch(state, named)
          #{read}
        end
      end
      """
      |> check()
      |> assert_issue()
    end
  end

  test "target reads in guards and implicit exception sections remain guarded" do
    for definition <- [
          "def execute(state, %Target{} = target) when state.workspace.buffers.active == target.item_id, do: state",
          "def execute(state, %Target{}) do state.workspace.buffers.active catch :exit, _ -> state end",
          "def execute(state, %Target{}) do state rescue _ -> state.workspace.buffers.active end"
        ] do
      """
      defmodule MingaEditor.Commands.Example do
        #{definition}
      end
      """
      |> check()
      |> assert_issue()
    end
  end

  test "active commands and comparison reads inside the owning state module remain valid" do
    """
    defmodule MingaEditor.Commands.Example do
      def execute(state, :kill_buffer), do: state.workspace.buffers.active
      def execute(state, %Target{} = named), do: close_named(state, named)
    end
    """
    |> check()
    |> refute_issues()

    """
    defmodule MingaEditor.State do
      def compare(state, %MingaEditor.Target{} = named) do
        state.workspace.buffers.active == named.item_id
      end
    end
    """
    |> check()
    |> refute_issues()
  end

  test "the guard rejects index-addressed decoders including guarded clauses" do
    for head <- [
          "decode_gui_action(@gui_action_bad, <<position::16>>)",
          "decode_gui_action(@gui_action_bad, <<generation::32, position::16>>)",
          "decode_gui_action(@gui_action_bad, <<position::unsigned-16>>)",
          "decode_gui_action(@gui_action_bad, <<position::unsigned-integer-size(16)>>)",
          "decode_gui_action(@gui_action_bad, <<item_id::16>>)",
          "decode_gui_action(@gui_action_bad, <<position::16-unit(1)>>)",
          "decode_gui_action(@gui_action_bad, <<position::size(8)-unit(2)>>)",
          "decode_gui_action(@gui_action_bad, <<position::16>> = payload)",
          "decode_gui_action(@gui_action_bad, payload = <<position::16>>)",
          "decode_gui_action(@gui_action_bad, <<position::16>>) when position > 0"
        ] do
      """
      defmodule MingaEditor.Frontend.Protocol.GUI do
        def #{head}, do: {:ok, position}
      end
      """
      |> check()
      |> assert_issue()
    end
  end

  test "binary lengths and identity-bearing activations are not positions" do
    for payload <- [
          "<<path_len::16, path::binary-size(path_len)>>",
          "<<id::32, position::16>>",
          "<<token::binary-size(16)>>",
          "<<position::signed-16>>",
          "<<id::unsigned-size(32), position::16>>",
          "<<generation::32, item_id_len::16, item_id::binary-size(item_id_len)>>"
        ] do
      """
      defmodule MingaEditor.Frontend.Protocol.GUI do
        def decode_gui_action(@gui_action_named, #{payload}), do: :ok
      end
      """
      |> check()
      |> refute_issues()
    end
  end

  test "the exact retained-prompt fit describes physical capacity, not item positions" do
    for payload <- [
          "<<65_534::16, generation::64, columns::16, max_rows::16>>",
          "<<65_534::unsigned-size(16), generation::unsigned-size(64), columns::unsigned-size(16), max_rows::unsigned-size(16)>>"
        ] do
      """
      defmodule MingaEditor.Frontend.Protocol.GUI do
        def decode_gui_action(@gui_action_agent_prompt_fit, #{payload})
            when generation > 0 and columns > 0 and max_rows > 0, do: :ok
      end
      """
      |> check()
      |> refute_issues()
    end
  end

  test "picker fit accepts only its generation and measured rows" do
    cases = [
      {"<<generation::32, rows::16>>", []},
      {"<<generation::unsigned-size(32), rows::unsigned-size(16)>>", []},
      {"<<rows::16>>", ["rows"]},
      {"<<generation::64, rows::16>>", ["rows"]},
      {"<<generation::signed-32, rows::16>>", ["rows"]},
      {"<<generation::32, index::16>>", ["index"]},
      {"<<generation::32, rows::16, index::16>>", ["index", "rows"]}
    ]

    for {payload, triggers} <- cases do
      issues =
        """
        defmodule MingaEditor.Frontend.Protocol.GUI do
          def decode_gui_action(@gui_action_picker_fit, #{payload}), do: :ok
        end
        """
        |> check()

      assert Enum.sort(Enum.map(issues, & &1.trigger)) == triggers
    end
  end

  test "physical capacity never exempts other targets, identities, or positional fields" do
    cases = [
      {:gui_action_other, "<<65_534::16, generation::64, columns::16, max_rows::16>>",
       ["columns", "max_rows"]},
      {:gui_action_agent_prompt_fit, "<<65_533::16, generation::64, columns::16, max_rows::16>>",
       ["columns", "max_rows"]},
      {:gui_action_agent_prompt_fit,
       "<<window_id::16, generation::64, columns::16, max_rows::16>>",
       ["columns", "max_rows", "window_id"]},
      {:gui_action_agent_prompt_fit, "<<65_534::16, generation::32, columns::16, max_rows::16>>",
       ["columns", "max_rows"]},
      {:gui_action_agent_prompt_fit, "<<65_534::16, columns::16, max_rows::16>>",
       ["columns", "max_rows"]},
      {:gui_action_agent_prompt_fit, "<<65_534::16, generation::64, position::16, max_rows::16>>",
       ["max_rows", "position"]},
      {:gui_action_agent_prompt_fit,
       "<<65_534::16, generation::64, columns::16, max_rows::16, index::16>>",
       ["columns", "index", "max_rows"]},
      {:gui_action_agent_prompt_fit, "<<65_534::16, generation::64, columns::32, max_rows::16>>",
       ["max_rows"]},
      {:gui_action_agent_prompt_fit, "<<65_534::16, generation::64, columns::16, max_rows::32>>",
       ["columns"]},
      {:gui_action_agent_prompt_fit,
       "<<65_534::16, generation::signed-64, columns::16, max_rows::16>>",
       ["columns", "max_rows"]}
    ]

    for {opcode, payload, triggers} <- cases do
      issues =
        """
        defmodule MingaEditor.Frontend.Protocol.GUI do
          def decode_gui_action(@#{opcode}, #{payload}), do: :ok
        end
        """
        |> check()

      assert Enum.sort(Enum.map(issues, & &1.trigger)) == triggers
    end
  end

  test "absolute visual scroll accepts only the exact pane and presentation identity" do
    for {payload, triggers} <- [
          {"<<window_id::16, presentation_id::64, rank::32>>", []},
          {"<<window_id::16, rank::32>>", ["window_id"]},
          {"<<window_id::16, presentation_id::signed-64, rank::32>>", ["window_id"]},
          {"<<window_id::16, presentation_id::64, rank::16>>", ["rank", "window_id"]}
        ] do
      issues =
        """
        defmodule MingaEditor.Frontend.Protocol.GUI do
          def decode_gui_action(@gui_action_scroll_to_visual_rank, #{payload}), do: :ok
        end
        """
        |> check()

      assert Enum.sort(Enum.map(issues, & &1.trigger)) == triggers
    end
  end

  test "act-menu positions require the exact offer or painted target contracts" do
    for {opcode, payload, triggers} <- [
          {:gui_action_act_menu_action, "<<offer::64, id::16>>", []},
          {:gui_action_act_menu_action, "<<offer::64, index::16>>", ["index"]},
          {:gui_action_act_menu_action, "<<offer::64, id::16, visible>>", []},
          {:gui_action_act_menu_action, "<<offer::64, index::16, visible>>", ["index"]},
          {:gui_action_act_menu_action, "<<offer::32, id::16, visible>>", ["id"]},
          {:gui_action_hover_open_action, "<<offer::64, id::16>>", []},
          {:gui_action_hover_open_action, "<<offer::64, index::16>>", ["index"]},
          {:gui_action_hover_open_action, "<<offer::32, id::16>>", ["id"]},
          {:gui_action_review_ribbon_act,
           "<<window::16, revision::64, kind, unit::64, row::32, column::32, y::16, x::16>>", []},
          {:gui_action_review_ribbon_act,
           "<<window::16, kind, unit::64, row::32, column::32, y::16, x::16>>",
           ["window", "x", "y"]},
          {:gui_action_act_menu_target, "<<1, window::16, generation::64, line::32>>", []},
          {:gui_action_act_menu_target, "<<1, window::16, line::32>>", ["window"]}
        ] do
      issues =
        """
        defmodule MingaEditor.Frontend.Protocol.GUI do
          def decode_gui_action(@#{opcode}, #{payload}), do: :ok
        end
        """
        |> check()

      assert Enum.sort(Enum.map(issues, & &1.trigger)) == triggers
    end
  end

  test "Review actions require the exact mounted document and intent shape" do
    for {opcode, payload, triggers} <- [
          {:gui_action_task_review_action,
           "<<window::16, generation::64, offer::64, 0, line::32, field::16>>", []},
          {:gui_action_task_review_action, "<<window::16, generation::64, offer::64, kind>>", []},
          {:gui_action_task_review_action,
           "<<window::16, generation::64, 0::64, 4, columns::16, rows::16>>", []},
          {:gui_action_task_review_action,
           "<<window::16, generation::64, 0::unsigned-size(64), 4, columns::16, rows::16>>", []},
          {:gui_action_task_review_action, "<<window::16, offer::64, kind>>", ["window"]},
          {:gui_action_task_review_action, "<<window::16, generation::64, kind>>", ["window"]},
          {:gui_action_task_review_action, "<<window::16, generation::64, offer::32, kind>>",
           ["window"]},
          {:gui_action_task_review_action,
           "<<window::16, generation::64, offer::64, kind, index::16>>", ["index", "window"]},
          {:gui_action_task_review_action,
           "<<window::16, generation::32, offer::64, 0, line::32, field::16>>",
           ["field", "window"]},
          {:gui_action_task_review_action,
           "<<window::16, generation::64, offer::64, 0, line::32, index::16>>",
           ["index", "window"]},
          {:gui_action_task_review_action,
           "<<window::16, generation::64, offer::64, 1, line::32, field::16>>",
           ["field", "window"]},
          {:gui_action_task_review_action,
           "<<window::16, generation::64, offer::64, 4, columns::16, rows::16>>",
           ["columns", "rows", "window"]},
          {:gui_action_task_review_action,
           "<<window::16, generation::64, 0::32, 4, columns::16, rows::16>>",
           ["columns", "rows", "window"]},
          {:gui_action_task_review_action,
           "<<window::16, generation::64, 0::64, 4, columns::16, rows::16, index::16>>",
           ["columns", "index", "rows", "window"]},
          {:gui_action_other, "<<window::16, generation::64, 0::64, 4, columns::16, rows::16>>",
           ["columns", "rows", "window"]}
        ] do
      issues =
        """
        defmodule MingaEditor.Frontend.Protocol.GUI do
          def decode_gui_action(@#{opcode}, #{payload}), do: :ok
        end
        """
        |> check()

      assert Enum.sort(Enum.map(issues, & &1.trigger)) == triggers
    end
  end

  test "existing narrow identities need a reasoned capped exemption" do
    code = """
    defmodule MingaEditor.Frontend.Protocol.GUI do
      def decode_gui_action(@gui_action_test_target, <<target_id::16>>), do: :ok
    end
    """

    code |> check() |> assert_issue()

    code
    |> check(identity_opcodes: [gui_action_test_target: "Stable target identity, not an index."])
    |> refute_issues()

    source = to_source_file(code, "lib/minga_editor/frontend/protocol/gui.ex")

    assert_raise ArgumentError, fn ->
      ExplicitTargetCheck.run(source, identity_opcodes: [gui_action_test_target: ""])
    end

    assert_raise ArgumentError, fn ->
      ExplicitTargetCheck.run(source, identity_opcodes: List.duplicate({:name, "reason"}, 11))
    end
  end

  test "each production decoder clause obeys the registered identity contract" do
    {config, _} = Code.eval_file(".credo.exs")

    {_check, params} =
      Enum.find(hd(config.configs).checks.enabled, fn {module, _} ->
        module == ExplicitTargetCheck
      end)

    ast = "lib/minga_editor/frontend/protocol/gui.ex" |> File.read!() |> Code.string_to_quoted!()

    {_ast, clauses} =
      Macro.prewalk(ast, [], fn
        {:def, _, [head, _blocks]} = clause, clauses ->
          case unguard(head) do
            {:decode_gui_action, _, _args} -> {clause, [clause | clauses]}
            _ -> {clause, clauses}
          end

        node, clauses ->
          {node, clauses}
      end)

    for clause <- clauses do
      """
      defmodule MingaEditor.Frontend.Protocol.GUI do
        #{Macro.to_string(clause)}
      end
      """
      |> check(params)
      |> refute_issues()
    end
  end

  defp unguard({:when, _, [head | _]}), do: unguard(head)
  defp unguard(head), do: head
end
