defmodule MingaEditor.RenderModel.UI.StatusBarBuilder do
  @moduledoc false

  alias Minga.Language.Devicon
  alias Minga.RenderModel.UI.StatusBar
  alias Minga.RenderModel.UI.StatusBar.Agent, as: SemanticStatusAgent
  alias Minga.RenderModel.UI.StatusBar.Data, as: SemanticStatusData
  alias Minga.RenderModel.UI.StatusBar.File, as: StatusFile
  alias Minga.RenderModel.UI.StatusBar.Operation, as: StatusOperation
  alias MingaEditor.State.Operation, as: EditorOperation
  alias MingaEditor.StatusBar.Data, as: StatusBarData
  alias MingaEditor.StatusBar.Data.Agent, as: EditorStatusAgent
  alias MingaEditor.StatusBar.Data.Buffer, as: EditorStatusBuffer
  alias MingaEditor.StatusBar.Data.Common, as: EditorStatusCommon

  @spec build(StatusBarData.t(), term()) :: StatusBar.t()
  def build(status_bar_data, theme) do
    %StatusBarData{common: %EditorStatusCommon{} = common, content: content} =
      StatusBarData.with_modeline_segments(status_bar_data, theme)

    %StatusBar{
      content_kind: content_kind(content),
      data: data_model(common, content),
      operation: operation_model(common.selected_operation)
    }
  end

  @spec content_kind(EditorStatusBuffer.t() | EditorStatusAgent.t()) :: StatusBar.content_kind()
  defp content_kind(%EditorStatusBuffer{}), do: :buffer
  defp content_kind(%EditorStatusAgent{}), do: :agent

  @spec data_model(EditorStatusCommon.t(), EditorStatusBuffer.t() | EditorStatusAgent.t()) ::
          SemanticStatusData.t()
  defp data_model(
         %EditorStatusCommon{
           status: %SemanticStatusData{file: %StatusFile{} = file} = status
         } = common,
         content
       ) do
    {icon, icon_color} = Devicon.icon_and_color(file.filetype)

    %{
      status
      | file: %StatusFile{file | icon: icon, icon_color: icon_color},
        message: projected_message(common),
        message_actions: message_actions(common),
        needs_you_count: common.needs_you_count,
        agent: agent_model(status.agent, content)
    }
  end

  @spec agent_model(SemanticStatusAgent.t(), EditorStatusBuffer.t() | EditorStatusAgent.t()) ::
          SemanticStatusAgent.t()
  defp agent_model(%SemanticStatusAgent{} = agent, %EditorStatusBuffer{}), do: agent

  defp agent_model(%SemanticStatusAgent{} = agent, %EditorStatusAgent{} = content) do
    %{
      agent
      | model_name: content.model_name,
        session_status: content.session_status,
        message_count: content.message_count
    }
  end

  # The next steps a notice names show only while its message is the one the echo line shows.
  @spec message_actions(EditorStatusCommon.t()) :: [Minga.RenderModel.UI.EmptyList.Action.t()]
  defp message_actions(%EditorStatusCommon{notice: notice, notice_actions: actions} = common)
       when is_binary(notice) do
    if projected_message(common) == notice, do: actions, else: []
  end

  defp message_actions(%EditorStatusCommon{}), do: []

  @spec projected_message(EditorStatusCommon.t()) :: String.t() | nil
  defp projected_message(%EditorStatusCommon{
         status: %SemanticStatusData{recording: {true, register}}
       }),
       do: "recording @#{register}"

  defp projected_message(%EditorStatusCommon{
         selected_operation: %EditorOperation{status: status, message: message}
       })
       when status in [:pending, :queued, :running],
       do: message

  defp projected_message(%EditorStatusCommon{notice: message}) when is_binary(message),
    do: message

  defp projected_message(%EditorStatusCommon{}), do: nil

  @spec operation_model(EditorOperation.t() | nil) :: StatusOperation.t() | nil
  defp operation_model(nil), do: nil

  defp operation_model(%EditorOperation{} = operation) do
    %StatusOperation{
      id: operation.id,
      kind: operation.kind,
      status: operation.status,
      message: operation.message,
      queue_position: nested_value(operation.queue, :position),
      queue_total: nested_value(operation.queue, :total),
      progress_current: nested_value(operation.progress, :current),
      progress_total: nested_value(operation.progress, :total),
      cancelable?: operation.cancelable?
    }
  end

  @spec nested_value(struct() | nil, atom()) :: term() | nil
  defp nested_value(nil, _field), do: nil
  defp nested_value(value, field), do: Map.fetch!(value, field)
end
