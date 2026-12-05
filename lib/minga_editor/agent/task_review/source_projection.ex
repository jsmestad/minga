defmodule MingaEditor.Agent.TaskReview.SourceProjection do
  @moduledoc "Version-qualified, window-local signed rows for a selected Review offer."

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.RenderSnapshot
  alias Minga.Core.{Color, Decorations, Face}
  alias Minga.Core.Decorations.VirtualText
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.UI.Theme

  @enforce_keys [:window, :buffer, :path, :offer, :version, :removed, :added]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          window: MingaEditor.Window.id(),
          buffer: pid(),
          path: Path.t(),
          offer: BufferProcess.review_target(),
          version: non_neg_integer(),
          removed: [VirtualText.t()],
          added: [non_neg_integer()]
        }

  @doc "Acquires only the offered change, outside the editor and renderer mailboxes."
  @spec fetch(TaskReviewWorkflow.source_selection()) :: t() | nil
  def fetch({window, buffer, path, offer, _, _}) do
    with {:ok, version, hunks} <- Buffer.review_source_hunks(buffer, offer),
         %RenderSnapshot{version: ^version, file_path: ^path} = snapshot <-
           Buffer.render_snapshot(buffer, 0, 0) do
      if BufferProcess.review_offer_observed?(offer, buffer, snapshot) do
        {removed, added} = rows(hunks, snapshot.line_count)

        %__MODULE__{
          window: window,
          buffer: buffer,
          path: path,
          offer: offer,
          version: version,
          removed: removed,
          added: added
        }
      end
    else
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  @doc "Checks the pane, file, document version and exact history revision."
  @spec observed?(t() | nil, map(), RenderSnapshot.t()) :: boolean()
  def observed?(
        %__MODULE__{window: id, buffer: buffer, path: path, version: version} = projection,
        %{id: id, content: {:buffer, buffer}},
        %RenderSnapshot{file_path: path, version: version} = snapshot
      ),
      do: BufferProcess.review_offer_observed?(projection.offer, buffer, snapshot)

  def observed?(_, _, _), do: false

  @doc "Composes the selected offer only into its exact source pane and observed snapshot."
  @spec compose(t() | nil, map(), RenderSnapshot.t(), Theme.t(), Decorations.t()) ::
          Decorations.t()
  def compose(%__MODULE__{} = projection, window, snapshot, theme, decorations) do
    if observed?(projection, window, snapshot) do
      added_bg = Color.interpolate(theme.editor.bg, theme.git.added_fg, 0.15)
      removed_bg = Color.interpolate(theme.editor.bg, theme.git.deleted_fg, 0.15)
      face = Face.new(fg: theme.editor.fg, bg: removed_bg)

      removed =
        Enum.map(projection.removed, fn %VirtualText{segments: [{text, _}]} = row ->
          %{row | segments: [{text, face}]}
        end)

      backgrounds = Map.new(projection.added, &{&1, added_bg})
      Decorations.merge_row_overlay(decorations, removed, backgrounds)
    else
      decorations
    end
  end

  def compose(_, _, _, _, decorations), do: decorations

  @spec rows([Minga.Core.Diff.hunk()], pos_integer()) ::
          {[VirtualText.t()], [non_neg_integer()]}
  defp rows(hunks, line_count) do
    {removed, added, _} =
      Enum.reduce(hunks, {[], [], 0}, fn hunk, {removed, added, ordinal} ->
        first = hunk.start_line

        {anchor, placement} =
          if first < line_count, do: {first, :above}, else: {line_count - 1, :below}

        {removed, ordinal} =
          Enum.reduce(hunk.old_lines, {removed, ordinal}, fn text, {rows, slot} ->
            row = %VirtualText{
              id: make_ref(),
              anchor: {anchor, 0},
              placement: placement,
              segments: [{text, Face.new()}],
              group: :task_review_source,
              priority: slot
            }

            {[row | rows], slot + 1}
          end)

        added =
          if hunk.count > 0,
            do: Enum.to_list(first..(first + hunk.count - 1)) ++ added,
            else: added

        {removed, added, ordinal}
      end)

    {Enum.reverse(removed), added}
  end
end
