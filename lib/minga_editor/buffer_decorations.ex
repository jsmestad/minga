defmodule MingaEditor.BufferDecorations do
  @moduledoc """
  Shared transient decoration composition for buffer render and hit-testing.

  Buffer-owned decorations are the base. Editor features such as inline ask, inline edit, and merge conflict actions add derived decorations for the current frame. Keeping this in one module prevents rendered block decorations from disagreeing with mouse hit-testing.
  """

  alias Minga.Buffer
  alias Minga.Buffer.RenderSnapshot
  alias Minga.Core.Decorations
  alias MingaEditor.Agent.TaskReview.SourceProjection
  alias MingaEditor.InlineAsk.Render, as: InlineAskRender
  alias MingaEditor.InlineEdit.Render, as: InlineEditRender
  alias MingaEditor.MergeConflict.Render, as: MergeConflictRender
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow

  @type state :: MingaEditor.State.t() | map()

  @doc "Returns base buffer decorations plus editor-owned transient decorations."
  @spec compose(state(), pid()) :: Decorations.t()
  def compose(state, buf) when is_pid(buf) do
    case buffer_decorations(buf) do
      {:ok, decorations} -> compose(state, buf, decorations)
      :dead_buffer -> Decorations.new()
    end
  end

  @doc "Adds editor-owned transient decorations to an existing decoration set."
  @spec compose(state(), pid(), Decorations.t()) :: Decorations.t()
  def compose(state, buf, %Decorations{} = decorations) when is_pid(buf) do
    decorations
    |> InlineAskRender.merge_decorations(state, buf)
    |> InlineEditRender.merge_decorations(state, buf)
    |> MergeConflictRender.merge_decorations(state, buf)
  end

  def compose(_state, _buf, %Decorations{} = decorations), do: decorations

  @doc "Composes the same window-qualified decorations for layout, painting and input geometry."
  @spec compose_window(state() | nil, map() | nil, RenderSnapshot.t()) :: Decorations.t()
  def compose_window(state, %{content: {:buffer, buffer}} = window, %RenderSnapshot{} = snapshot) do
    decorations = compose(state, buffer, snapshot.decorations)

    case state do
      %{workspace: %SessionState{} = workspace, appearance: %{theme: theme}} ->
        SourceProjection.compose(
          TaskReviewWorkflow.source_projection(workspace),
          window,
          snapshot,
          theme,
          decorations
        )

      %{workspace: %{review_projection: projection}, intent: %{frame: %{theme: theme}}} ->
        SourceProjection.compose(projection, window, snapshot, theme, decorations)

      _ ->
        decorations
    end
  end

  def compose_window(_state, _window, %RenderSnapshot{decorations: decorations}), do: decorations

  @spec buffer_decorations(pid()) :: {:ok, Decorations.t()} | :dead_buffer
  defp buffer_decorations(buf) do
    {:ok, Buffer.decorations(buf)}
  catch
    :exit, _ -> :dead_buffer
  end
end
