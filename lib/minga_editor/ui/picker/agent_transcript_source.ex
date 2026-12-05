defmodule MingaEditor.UI.Picker.AgentTranscriptSource do
  @moduledoc "Chooses the exact verified source offer of a completed conversation step."
  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.RenderModel.UI.AgentChat.ToolCallView
  alias MingaAgent.ToolCall
  alias MingaAgent.Tools.OutputLimit
  alias MingaEditor.Agent.{ConnectionAction, TranscriptSourceTarget}
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderModel.UI.{AgentChatBuilder, AgentChatResident}
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.Renderer.TranscriptUpdate
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State
  alias MingaEditor.UI.Picker.{Context, Item}

  @typep source_row :: {TranscriptSourceTarget.t(), String.t()}

  @doc "Offers only the source links in the current resident transcript."
  @spec open(State.t()) :: State.t()
  def open(state) do
    with {:ok, root, projection, rows} <- resident_sources(state),
         [_ | _] = items <- Enum.map(rows, &item(&1, root, projection)) do
      PickerUI.open(state, __MODULE__, %{items: items})
    else
      _unavailable ->
        NoticeWorkflow.publish(state, "No verified source links in this conversation.")
    end
  end

  @impl true
  @spec title() :: String.t()
  def title, do: "Open source from completed step"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{picker_ui: %{context: %{items: items}}}), do: items

  @impl true
  @spec on_select(Item.t(), State.t()) :: State.t()
  def on_select(%Item{id: %TranscriptSourceTarget{} = target}, state) do
    with {:ok, _root, _projection, rows} <- resident_sources(state),
         {^target, _step} <- Enum.find(rows, fn {offered, _step} -> offered == target end) do
      TranscriptSourceTarget.open(state, target)
    else
      _stale ->
        NoticeWorkflow.publish(state, "The displayed source step changed. Choose it again.")
    end
  end

  # The renderer's byte cap and codec fallback can omit otherwise visible projection
  # entries. Reuse its admission on explicit picker actions rather than maintaining
  # a second resident selection or offering links that the frontend cannot display.
  @spec resident_sources(State.t()) ::
          {:ok, String.t(), TranscriptProjection.t(), [source_row()]} | :unavailable
  defp resident_sources(state) do
    with {:ok, conversation, %{target: target}} <- ConnectionAction.origin(state),
         {:ok, %{panel: %{transcript: projection}}} <- ConnectionAction.owner(state, target),
         %Intent{frame: %{transcript_source_scope: {{^conversation, _, _}, {root, _}}}} = intent <-
           Intent.from_editor_state(state),
         {:ok, resident} <-
           AgentChatBuilder.admit(nil, TranscriptUpdate.seed(projection, 0), intent) do
      {messages, _truncated?} = AgentChatResident.resident_messages(resident)
      {:ok, root, projection, Enum.flat_map(messages, &source_row/1)}
    else
      _unavailable -> :unavailable
    end
  end

  @spec source_row(Minga.RenderModel.UI.AgentChat.message()) :: [source_row()]
  defp source_row({id, {:tool_call, %ToolCallView{source_link: {offer, _}, step: step}}}),
    do: [{TranscriptSourceTarget.new(offer, id), step}]

  defp source_row({id, {:styled_tool_call, tool, _lines}}),
    do: source_row({id, {:tool_call, tool}})

  defp source_row(_message), do: []

  @spec item(source_row(), String.t(), TranscriptProjection.t()) :: Item.t()
  defp item({%TranscriptSourceTarget{message_id: id} = target, step}, root, projection) do
    {^id, {:tool_call, %ToolCall{source: %{path: path}}}} =
      TranscriptProjection.visible_pair(projection, id)

    relative = Path.relative_to(path, root)

    %Item{
      id: target,
      label: path_label(relative),
      description: "#{step} · step #{id}",
      search_text: relative
    }
  end

  # Keep the parent's context and the complete filename visible in bounded picker rows.
  @spec path_label(String.t()) :: String.t()
  defp path_label(path) when byte_size(path) <= 180, do: path

  defp path_label(path) do
    parent = OutputLimit.truncate_utf8(Path.dirname(path), 74, "…")
    name = OutputLimit.truncate_utf8(Path.basename(path), 92, "…")
    "#{parent}/#{name}"
  end
end
