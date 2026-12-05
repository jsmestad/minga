defmodule MingaEditor.RenderModel.UI.TaskReviewBuilder do
  @moduledoc "Projects the mounted Review document without rebuilding its logical rows on cursor motion."

  alias Minga.RenderModel.UI.TaskReview
  alias MingaEditor.FoldMap
  alias MingaEditor.Session.State
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow

  @spec build(State.t()) :: TaskReview.t()
  def build(workspace) do
    case TaskReviewWorkflow.document(workspace) do
      {window, _buffer, _version, view, folds, selected} ->
        %TaskReview{
          window_id: window,
          generation: view.generation,
          offer: view.offer,
          selected_line: Map.get(view.changes, selected),
          expandable_groups: view.groups,
          closed_groups: closed_groups(view.groups, folds),
          nodes: view.nodes
        }

      nil ->
        %TaskReview{}
    end
  end

  @spec closed_groups(map(), FoldMap.t()) :: [non_neg_integer()]
  defp closed_groups(groups, folds) do
    for {_id, range} <- groups,
        FoldMap.fold_start?(folds, range.start_line),
        do: range.start_line
  end
end
