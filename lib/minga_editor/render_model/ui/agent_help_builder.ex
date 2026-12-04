defmodule MingaEditor.RenderModel.UI.AgentHelpBuilder do
  @moduledoc false

  alias Minga.Keymap.Scope.Agent
  alias Minga.RenderModel.UI.AgentHelp
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Frontend.Emit.Context

  @spec build(Context.t()) :: AgentHelp.t()
  def build(%Context{workspace: %{agent_ui: %UIState{panel: %{help_visible: true}}}}) do
    %AgentHelp{visible?: true, groups: Agent.help_groups(:chat)}
  end

  def build(%Context{}), do: %AgentHelp{}
end
