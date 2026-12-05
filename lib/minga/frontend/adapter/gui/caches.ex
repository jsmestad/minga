defmodule Minga.Frontend.Adapter.GUI.Caches do
  @moduledoc false

  alias Minga.Frontend.Adapter.GUI.AgentTranscriptSentState
  alias Minga.RenderModel.Window.Gutter
  alias Minga.RenderModel.Window.Gutter.Authorship
  alias Minga.RenderModel.Window.Gutter.ResidentRows

  @type fingerprint :: term()

  @type t :: %__MODULE__{
          last_theme_fp: integer() | nil,
          last_which_key_fp: integer() | nil,
          last_focus_owner_fp: integer() | nil,
          last_act_menu: Minga.RenderModel.UI.ActMenu.t() | nil,
          last_notifications_fp: integer() | nil,
          last_search_state_fp: integer() | nil,
          last_git_status_fp: {non_neg_integer(), integer()} | nil,
          last_observatory_fp: fingerprint() | nil,
          last_sidebars_fp: integer() | nil,
          last_file_tree_fp: term(),
          last_picker_fp: integer() | :closed | nil,
          last_minibuffer_fp: term(),
          last_completion_fp: fingerprint() | nil,
          last_signature_help_fp: fingerprint() | nil,
          last_agent_chat_fp: integer() | nil,
          last_agent_queue: Minga.RenderModel.UI.Queue.t() | nil,
          last_agent_help_fp: integer() | nil,
          last_tasks_drawer_fp: integer() | nil,
          last_diagnostics_drawer: term(),
          last_quickfix_drawer: term(),
          last_task_review: term(),
          last_empty_state_fp: integer() | nil,
          last_agent_transcript: AgentTranscriptSentState.t(),
          last_subagent_peek: Minga.RenderModel.UI.SubagentPeek.t() | nil,
          last_subagent_transcript: {String.t(), AgentTranscriptSentState.t()} | nil,
          last_output_drawer: Minga.Frontend.Adapter.GUI.OutputDrawerEncoder.cursor() | nil,
          last_edit_timeline_fp: integer() | nil,
          last_extension_overlay_fp: fingerprint() | nil,
          last_extension_panel_fp: fingerprint() | nil,
          last_hover_popup_fp: fingerprint() | nil,
          last_float_popup_fp: fingerprint() | nil,
          last_gutter_separator_fp: integer() | nil,
          last_split_separators_fp: integer() | nil,
          last_line_spacing_fp: non_neg_integer() | nil,
          last_cursor_animation_fp: boolean() | nil,
          last_config_state_fp: integer() | nil,
          last_menu_bar_fp: integer() | nil,
          last_window_content_fps: %{non_neg_integer() => integer()},
          last_window_overlay_fps: %{non_neg_integer() => integer()},
          last_window_pane_labels: %{
            non_neg_integer() =>
              {Minga.RenderModel.Window.file_identity() | nil,
               Minga.RenderModel.Window.review_source() | nil,
               Minga.RenderModel.Window.review_frame() | nil}
          },
          pending_pane_label_ids: MapSet.t(non_neg_integer()),
          last_window_gutter_fps: %{non_neg_integer() => term()},
          last_window_gutters: %{non_neg_integer() => Minga.RenderModel.Window.Gutter.t()},
          pending_gutter_ids: MapSet.t(non_neg_integer()),
          pending_overview_ids: MapSet.t(non_neg_integer()),
          last_window_content_epochs: %{non_neg_integer() => non_neg_integer()},
          last_window_row_keys: %{non_neg_integer() => [{non_neg_integer(), non_neg_integer()}]},
          last_resident_row_keys: %{non_neg_integer() => [{non_neg_integer(), non_neg_integer()}]},
          last_window_rows: %{non_neg_integer() => [Minga.RenderModel.Window.Row.t()]},
          pending_window_delta_ids: MapSet.t(non_neg_integer())
        }

  defstruct last_theme_fp: nil,
            last_which_key_fp: nil,
            last_focus_owner_fp: nil,
            last_act_menu: nil,
            last_notifications_fp: nil,
            last_search_state_fp: nil,
            last_git_status_fp: nil,
            last_observatory_fp: nil,
            last_sidebars_fp: nil,
            last_file_tree_fp: nil,
            last_picker_fp: nil,
            last_minibuffer_fp: nil,
            last_completion_fp: nil,
            last_signature_help_fp: nil,
            last_agent_chat_fp: nil,
            last_agent_queue: nil,
            last_agent_help_fp: nil,
            last_tasks_drawer_fp: nil,
            last_diagnostics_drawer: nil,
            last_quickfix_drawer: nil,
            last_task_review: nil,
            last_empty_state_fp: nil,
            last_agent_transcript: %AgentTranscriptSentState{},
            last_subagent_peek: nil,
            last_subagent_transcript: nil,
            last_output_drawer: nil,
            last_edit_timeline_fp: nil,
            last_extension_overlay_fp: nil,
            last_extension_panel_fp: nil,
            last_hover_popup_fp: nil,
            last_float_popup_fp: nil,
            last_gutter_separator_fp: nil,
            last_split_separators_fp: nil,
            last_line_spacing_fp: nil,
            last_cursor_animation_fp: nil,
            last_config_state_fp: nil,
            last_menu_bar_fp: nil,
            last_window_content_fps: %{},
            last_window_overlay_fps: %{},
            last_window_pane_labels: %{},
            pending_pane_label_ids: MapSet.new(),
            last_window_content_epochs: %{},
            last_window_gutter_fps: %{},
            last_window_gutters: %{},
            pending_gutter_ids: MapSet.new(),
            pending_overview_ids: MapSet.new(),
            last_window_row_keys: %{},
            last_window_rows: %{},
            last_resident_row_keys: %{},
            pending_window_delta_ids: MapSet.new()

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Reports whether a previously emitted pane is absent from the frame being built."
  @spec windows_removed?(t(), (non_neg_integer() -> boolean())) :: boolean()
  def windows_removed?(%__MODULE__{last_window_content_fps: previous}, present?) do
    Enum.any?(previous, fn {id, _fingerprint} -> not present?.(id) end)
  end

  @doc "Records reference candidates while keeping partial resident payloads out of dense snapshot caches."
  @spec record_window_rows(t(), Minga.RenderModel.Window.t()) :: t()
  def record_window_rows(caches, %{row_store_mode: {:resident, _count}} = window) do
    id = window.window_id

    %{
      caches
      | last_window_content_epochs:
          Map.put(caches.last_window_content_epochs, id, window.content_epoch),
        last_resident_row_keys:
          Map.put(
            caches.last_resident_row_keys,
            id,
            Enum.map(window.rows, &{&1.row_id, &1.content_hash})
          ),
        last_window_row_keys: Map.delete(caches.last_window_row_keys, id),
        last_window_rows: Map.delete(caches.last_window_rows, id)
    }
  end

  def record_window_rows(caches, window) do
    id = window.window_id

    %{
      caches
      | last_window_content_epochs:
          Map.put(caches.last_window_content_epochs, id, window.content_epoch),
        last_resident_row_keys: Map.delete(caches.last_resident_row_keys, id),
        last_window_row_keys:
          Map.put(
            caches.last_window_row_keys,
            id,
            Enum.map(window.rows, &{&1.row_id, &1.content_hash})
          ),
        last_window_rows: Map.put(caches.last_window_rows, id, window.rows)
    }
  end

  @doc "Prepares pane label replacements until the frame carrying them is acknowledged."
  @spec prepare_pane_labels(t(), Minga.RenderModel.Window.t()) :: {:retain | :replace, t()}
  def prepare_pane_labels(%__MODULE__{} = caches, window) do
    id = window.window_id
    labels = {window.file_identity, window.review_source, window.review_frame}
    absent = {nil, nil, nil}
    previous = Map.get(caches.last_window_pane_labels, id, absent)

    if labels == previous and not MapSet.member?(caches.pending_pane_label_ids, id) do
      {:retain, caches}
    else
      tracked =
        if labels == absent,
          do: Map.delete(caches.last_window_pane_labels, id),
          else: Map.put(caches.last_window_pane_labels, id, labels)

      {:replace,
       %{
         caches
         | last_window_pane_labels: tracked,
           pending_pane_label_ids: MapSet.put(caches.pending_pane_label_ids, id)
       }}
    end
  end

  @doc """
  Decides whether a window's diagnostic overview is sent whole or retained.

  The frontend keeps the committed overview per window, so an unchanged publication revision is retained once the frame that sent it has been acknowledged. A full refresh, an unacknowledged snapshot or a different revision sends the whole overview again. Call it before `prepare_gutter/4`, which records the gutter this one compares against.
  """
  @spec prepare_diagnostic_overview(
          t(),
          non_neg_integer(),
          Minga.RenderModel.Window.Gutter.t() | nil,
          boolean()
        ) :: {Minga.Frontend.Adapter.GUI.WindowEncoder.overview_update(), t()}
  def prepare_diagnostic_overview(caches, id, gutter, full_refresh?) do
    current = if gutter, do: gutter.diagnostic_overview

    previous =
      case Map.get(caches.last_window_gutters, id) do
        %Gutter{diagnostic_overview: overview} -> overview
        nil -> nil
      end

    reusable? = not full_refresh? and not MapSet.member?(caches.pending_overview_ids, id)

    update =
      case {current, previous} do
        {nil, _previous} -> :absent
        {{revision, _marks}, {revision, _}} when reusable? -> {:retain, revision}
        {{revision, marks}, _previous} -> {:snapshot, revision, marks}
      end

    pending =
      case update do
        {:snapshot, _revision, _marks} -> MapSet.put(caches.pending_overview_ids, id)
        _ -> MapSet.delete(caches.pending_overview_ids, id)
      end

    {update, %{caches | pending_overview_ids: pending}}
  end

  @doc "Prepares a gutter snapshot or retention instruction against acknowledged content."
  @spec prepare_gutter(
          t(),
          non_neg_integer(),
          Minga.RenderModel.Window.Gutter.t() | nil,
          boolean()
        ) :: {boolean(), Authorship.update(), t()}
  def prepare_gutter(
        caches,
        id,
        %Gutter{entries: %ResidentRows{content_epoch: epoch} = rows} = gutter,
        full_refresh?
      ) do
    reusable? = not full_refresh? and not MapSet.member?(caches.pending_gutter_ids, id)
    retain? = reusable? and Map.get(caches.last_window_gutter_fps, id) == rows

    previous =
      case Map.get(caches.last_window_gutters, id) do
        %Gutter{entries: %ResidentRows{content_epoch: ^epoch}, authorship: authored}
        when reusable? ->
          authored

        _ ->
          nil
      end

    authored_change = Authorship.update(previous, gutter.authorship)
    unchanged? = retain? and (authored_change == :absent or match?({:retain, _}, authored_change))

    pending =
      if unchanged?,
        do: caches.pending_gutter_ids,
        else: MapSet.put(caches.pending_gutter_ids, id)

    {retain?, authored_change,
     %{
       caches
       | last_window_gutter_fps: Map.put(caches.last_window_gutter_fps, id, rows),
         last_window_gutters: Map.put(caches.last_window_gutters, id, gutter),
         pending_gutter_ids: pending
     }}
  end

  def prepare_gutter(caches, id, gutter, _full_refresh?) do
    authored_change = Authorship.update(nil, if(gutter, do: gutter.authorship))

    {false, authored_change,
     %{
       caches
       | last_window_gutter_fps: Map.delete(caches.last_window_gutter_fps, id),
         last_window_gutters: remember_gutter(caches.last_window_gutters, id, gutter),
         pending_gutter_ids: MapSet.delete(caches.pending_gutter_ids, id)
     }}
  end

  @spec remember_gutter(map(), non_neg_integer(), Minga.RenderModel.Window.Gutter.t() | nil) ::
          map()
  defp remember_gutter(gutters, id, nil), do: Map.delete(gutters, id)
  defp remember_gutter(gutters, id, gutter), do: Map.put(gutters, id, gutter)

  @doc "Retires obsolete gutter ownership through ordinary gutter metadata, not a keyframe."
  @spec retire_gutters(t(), MapSet.t(non_neg_integer())) ::
          {[Minga.RenderModel.Window.Gutter.t()], t()}
  def retire_gutters(%__MODULE__{} = caches, visible_ids) do
    {visible, absent} =
      Enum.split_with(caches.last_window_gutters, fn {id, _gutter} ->
        MapSet.member?(visible_ids, id)
      end)

    retired =
      for {_id, %{is_active: true} = gutter} <- absent,
          do: Minga.RenderModel.Window.Gutter.deactivate(gutter)

    {retired, %{caches | last_window_gutters: Map.new(visible)}}
  end

  @doc "Acknowledges pending row, identity and gutter updates in one successfully applied frame."
  @spec acknowledge_pending_window_deltas(t()) :: t()
  def acknowledge_pending_window_deltas(%__MODULE__{} = caches) do
    %{
      caches
      | pending_window_delta_ids: MapSet.new(),
        pending_pane_label_ids: MapSet.new(),
        pending_gutter_ids: MapSet.new(),
        pending_overview_ids: MapSet.new()
    }
  end
end
