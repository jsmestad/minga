defmodule MingaEditor.Handlers.ToolHandler do
  @moduledoc """
  Owns tool installation/management transitions and external actions.

  `dispatch/2` updates tool prompts/notices first, then applies focused actions in list order.
  Picker refreshes, logs, and renders run in the Editor process.
  Installer supervision remains with the tool service; this workflow only presents its ordered events. Unknown/stale events are ignored, and install failures are logged and rendered.
  """

  alias Minga.Tool.Recipe
  alias Minga.Tool.Recipe.Registry, as: RecipeRegistry
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.ToolPrompts
  alias MingaEditor.Shell.Traditional.ToolPromptWorkflow
  alias MingaEditor.State, as: EditorState

  @typedoc "Effects that the tool handler may return."
  @type tool_effect ::
          :render
          | {:log_message, String.t()}
          | {:log, :editor, :debug, String.t()}
          | {:refresh_tool_picker}
          | {:report_missing_tool, String.t()}

  @doc "Applies one tool event and its focused actions."
  @spec dispatch(EditorState.t(), term()) :: EditorState.t()
  def dispatch(%EditorState{} = state, message) do
    {state, effects} = handle(state, message)
    apply_effects(state, effects)
  end

  @doc "Handles one tool event, returning updated state and deferred tool-local effects."
  @spec handle(EditorState.t(), term()) :: {EditorState.t(), [tool_effect()]}

  def handle(state, {:minga_event, :tool_install_started, %{name: name}}) do
    new_state =
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Installing #{name}...")

    {new_state, [{:refresh_tool_picker}, :render]}
  end

  def handle(state, {:minga_event, :tool_install_progress, %{name: name, message: msg}}) do
    new_state = MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "#{name}: #{msg}")
    {new_state, [:render]}
  end

  def handle(state, {:minga_event, :tool_install_complete, %{name: name, version: version}}) do
    new_state =
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "\u2713 #{name} v#{version} installed"
      )

    {new_state,
     [
       {:log_message, "Tool installed: #{name} v#{version}"},
       {:refresh_tool_picker},
       :render
     ]}
  end

  def handle(state, {:minga_event, :tool_install_failed, %{name: name, reason: reason}}) do
    reason_str = if is_binary(reason), do: reason, else: inspect(reason)

    new_state =
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "\u2715 #{name} install failed: #{reason_str}"
      )

    {new_state,
     [
       {:log_message, "Tool install failed: #{name} \u2014 #{reason_str}"},
       {:refresh_tool_picker},
       :render
     ]}
  end

  def handle(state, {:minga_event, :tool_uninstall_complete, %{name: name}}) do
    {state,
     [
       {:log_message, "Tool uninstalled: #{name}"},
       {:refresh_tool_picker},
       :render
     ]}
  end

  def handle(state, {:minga_event, :tool_update_check_complete, %{updates: updates}}) do
    {state,
     [
       {:log, :editor, :debug, "Tool update check complete: #{length(updates)} update(s)"},
       {:refresh_tool_picker},
       :render
     ]}
  end

  # Missing language servers report a notice, not a keyboard mode.

  def handle(
        state,
        {:minga_event, :tool_missing, %Minga.Events.ToolMissingEvent{command: command}}
      ) do
    prompts = ToolPromptWorkflow.prompts(state)
    handle_tool_missing(state, command, ToolPrompts.suppressed?(prompts))
  end

  # ── Catch-all ────────────────────────────────────────────────────────────

  def handle(state, _msg) do
    {state, []}
  end

  # ── Private helpers ──────────────────────────────────────────────────────

  @spec apply_effects(EditorState.t(), [tool_effect()]) :: EditorState.t()
  defp apply_effects(state, []), do: state

  defp apply_effects(state, [effect | rest]) do
    state = apply_effect(state, effect)
    apply_effects(state, rest)
  end

  @spec apply_effect(EditorState.t(), tool_effect()) :: EditorState.t()
  defp apply_effect(state, :render), do: MingaEditor.schedule_render(state, 16)

  defp apply_effect(state, {:log_message, message}) do
    Minga.Log.info(:editor, message)
    state
  end

  defp apply_effect(state, {:log, :editor, :debug, message}) do
    Minga.Log.debug(:editor, message)
    state
  end

  defp apply_effect(state, {:refresh_tool_picker}),
    do: MingaEditor.maybe_refresh_tool_picker(state)

  defp apply_effect(state, {:report_missing_tool, command}) do
    case RecipeRegistry.for_command(command) do
      %Recipe{name: name, label: label} ->
        if ToolPromptWorkflow.skip?(state, name) do
          state
        else
          actions = EmptyStateBuilder.next_steps([{:tool_manage, "manage tools"}])

          state
          |> NoticeWorkflow.publish("Language server not found: #{label}", actions)
          |> MingaEditor.schedule_render(16)
        end

      nil ->
        state
    end
  end

  @spec handle_tool_missing(EditorState.t(), String.t(), boolean()) ::
          {EditorState.t(), [tool_effect()]}
  defp handle_tool_missing(state, command, true) do
    {state, [{:log, :editor, :debug, "[Editor] tool_missing suppressed for #{command}"}]}
  end

  defp handle_tool_missing(state, command, false),
    do: {state, [{:report_missing_tool, command}]}
end
