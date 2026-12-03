defmodule Minga.Frontend.Adapter.GUI do
  @moduledoc false

  alias Minga.Frontend.Adapter.GUI.ActMenuEncoder
  alias Minga.Frontend.Adapter.GUI.AgentChatEncoder
  alias Minga.Frontend.Adapter.GUI.AgentHelpEncoder
  alias Minga.Frontend.Adapter.GUI.AgentQueueEncoder
  alias Minga.Frontend.Adapter.GUI.AgentTranscriptEncoder
  alias Minga.Frontend.Adapter.GUI.SubagentPeekEncoder
  alias Minga.Frontend.Adapter.GUI.SubagentPeekTranscriptEncoder
  alias Minga.Frontend.Adapter.GUI.OutputDrawerEncoder
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.CompletionEncoder
  alias Minga.Frontend.Adapter.GUI.ConfigStateEncoder
  alias Minga.Frontend.Adapter.GUI.MenuBarEncoder
  alias Minga.Frontend.Adapter.GUI.CursorAnimationEncoder
  alias Minga.Frontend.Adapter.GUI.EditTimelineEncoder
  alias Minga.Frontend.Adapter.GUI.DiagnosticsDrawerEncoder
  alias Minga.Frontend.Adapter.GUI.QuickfixDrawerEncoder
  alias Minga.Frontend.Adapter.GUI.TasksDrawerEncoder
  alias Minga.Frontend.Adapter.GUI.EmptyStateEncoder
  alias Minga.Frontend.Adapter.GUI.EncodedFrame
  alias Minga.Frontend.Adapter.GUI.ExtensionOverlayEncoder
  alias Minga.Frontend.Adapter.GUI.ExtensionPanelEncoder
  alias Minga.Frontend.Adapter.GUI.FileTreeEncoder
  alias Minga.Frontend.Adapter.GUI.FloatPopupEncoder
  alias Minga.Frontend.Adapter.GUI.FocusOwnerEncoder
  alias Minga.Frontend.Adapter.GUI.GitStatusEncoder
  alias Minga.Frontend.Adapter.GUI.GutterSeparatorEncoder
  alias Minga.Frontend.Adapter.GUI.HoverPopupEncoder
  alias Minga.Frontend.Adapter.GUI.LineSpacingEncoder
  alias Minga.Frontend.Adapter.GUI.MinibufferEncoder
  alias Minga.Frontend.Adapter.GUI.PickerEncoder
  alias Minga.Frontend.Adapter.GUI.NotificationsEncoder
  alias Minga.Frontend.Adapter.GUI.ObservatoryEncoder
  alias Minga.Frontend.Adapter.GUI.SearchStateEncoder
  alias Minga.Frontend.Adapter.GUI.SignatureHelpEncoder
  alias Minga.Frontend.Adapter.GUI.SidebarsEncoder
  alias Minga.Frontend.Adapter.GUI.SplitSeparatorsEncoder
  alias Minga.Frontend.Adapter.GUI.StatusBarEncoder
  alias Minga.Frontend.Adapter.GUI.ThemeEncoder
  alias Minga.Frontend.Adapter.GUI.WhichKeyEncoder
  alias Minga.Frontend.Adapter.GUI.WindowEncoder
  alias Minga.Frontend.Adapter.GUI.WorkspacesEncoder
  alias Minga.RenderModel
  alias Minga.RenderModel.Window.RowDelta

  # Ordered list of {field, encoder_module} pairs for component encoding.
  # Each encoder exposes encode/2 that returns {binary(), Caches.t()}.
  @component_encoders [
    {:theme, ThemeEncoder},
    {:which_key, WhichKeyEncoder},
    {:focus_owner, FocusOwnerEncoder},
    {:notifications, NotificationsEncoder},
    {:search_state, SearchStateEncoder},
    {:git_status, GitStatusEncoder},
    {:status_bar, StatusBarEncoder},
    {:observatory, ObservatoryEncoder},
    {:workspaces, WorkspacesEncoder},
    {:sidebars, SidebarsEncoder},
    {:file_tree, FileTreeEncoder},
    {:picker, PickerEncoder},
    {:act_menu, ActMenuEncoder},
    {:minibuffer, MinibufferEncoder},
    {:completion, CompletionEncoder},
    {:signature_help, SignatureHelpEncoder},
    {:agent_chat, AgentChatEncoder},
    {:agent_queue, AgentQueueEncoder},
    {:agent_help, AgentHelpEncoder},
    {:empty_state, EmptyStateEncoder},
    # Resident transcript stream (0x86) reads the same agent_chat model and emits
    # alongside the 0x78 chrome frame.
    {:agent_chat, AgentTranscriptEncoder},
    {:subagent_peek, SubagentPeekEncoder},
    {:subagent_peek, SubagentPeekTranscriptEncoder},
    {:output_drawer, OutputDrawerEncoder},
    {:edit_timeline, EditTimelineEncoder},
    {:tasks_drawer, TasksDrawerEncoder},
    {:diagnostics_drawer, DiagnosticsDrawerEncoder},
    {:quickfix_drawer, QuickfixDrawerEncoder},
    {:extension_overlay, ExtensionOverlayEncoder},
    {:extension_panel, ExtensionPanelEncoder},
    {:hover_popup, HoverPopupEncoder},
    {:float_popup, FloatPopupEncoder},
    {:line_spacing, LineSpacingEncoder},
    {:cursor_animation, CursorAnimationEncoder},
    {:config_state, ConfigStateEncoder},
    # The macOS menu bar's mirror of SPC rides on the same settings snapshot.
    {:config_state, MenuBarEncoder}
  ]

  @metal_component_encoders [
    {:gutter_separator, GutterSeparatorEncoder},
    {:split_separators, SplitSeparatorsEncoder}
  ]

  @type window_metrics :: WindowEncoder.metrics()

  @doc "Encodes a full GUI render model into Metal-critical and SwiftUI chrome command groups."
  @spec encode(RenderModel.t(), Caches.t()) :: EncodedFrame.t()
  def encode(%RenderModel{} = model, %Caches{} = caches), do: do_encode(model, caches)

  @spec encode_checked(RenderModel.t(), Caches.t()) :: {:ok, EncodedFrame.t()} | {:error, term()}
  def encode_checked(%RenderModel{} = model, %Caches{} = caches) do
    {:ok, do_encode(model, caches)}
  rescue
    error in [Minga.Protocol.EncodingError, Minga.Frontend.Adapter.GUI.EncodingError] ->
      {:error, error}
  end

  @spec do_encode(RenderModel.t(), Caches.t()) :: EncodedFrame.t()
  defp do_encode(%RenderModel{} = model, %Caches{} = caches) do
    {window_content_cmds, caches, window_metrics} =
      encode_windows_with_metrics(model.windows, caches)

    {metal_ui_cmds, caches} = encode_metal_ui(model.ui, caches)
    {chrome_cmds, caches} = encode_ui(model.ui, caches)

    metal_commands = window_content_cmds ++ metal_ui_cmds

    metrics = %{
      window: window_metrics,
      metal_ui_bytes: IO.iodata_length(metal_ui_cmds),
      chrome_bytes: IO.iodata_length(chrome_cmds)
    }

    EncodedFrame.new(metal_commands, chrome_cmds, caches, metrics)
  end

  @spec encode_windows([RenderModel.Window.t()], Caches.t()) :: {[binary()], Caches.t()}
  def encode_windows(windows, %Caches{} = caches) when is_list(windows) do
    {cmds, caches, _metrics} = encode_windows_with_metrics(windows, caches)
    {cmds, caches}
  end

  @spec encode_windows_with_metrics([RenderModel.Window.t()], Caches.t()) ::
          {[binary()], Caches.t(), window_metrics()}
  def encode_windows_with_metrics(windows, %Caches{} = caches) when is_list(windows) do
    {retired, caches} = Caches.retire_gutters(caches, MapSet.new(windows, & &1.window_id))
    retirement_commands = Enum.map(retired, &WindowEncoder.encode_retired_gutter/1)

    {cmds, caches, metrics} =
      windows
      |> Enum.reduce({[], caches, empty_window_metrics()}, fn window,
                                                              {cmds_acc, caches_acc, metrics_acc} ->
        {cmds, caches, metrics} = encode_window_with_metrics(window, cmds_acc, caches_acc)
        {cmds, caches, merge_window_metrics(metrics_acc, metrics)}
      end)

    retirement_bytes = IO.iodata_length(retirement_commands)
    metrics = %{metrics | gutter_bytes: metrics.gutter_bytes + retirement_bytes}
    {retirement_commands ++ Enum.reverse(cmds), caches, metrics}
  end

  @spec encode_metal_ui(RenderModel.UI.t(), Caches.t()) :: {[binary()], Caches.t()}
  def encode_metal_ui(%RenderModel.UI{} = ui, %Caches{} = caches) do
    encode_components(ui, @metal_component_encoders, caches)
  end

  @spec encode_ui(RenderModel.UI.t(), Caches.t()) :: {[binary()], Caches.t()}
  def encode_ui(%RenderModel.UI{} = ui, %Caches{} = caches) do
    encode_components(ui, @component_encoders, caches)
  end

  @spec encode_components(RenderModel.UI.t(), [{atom(), module()}], Caches.t()) ::
          {[binary()], Caches.t()}
  defp encode_components(%RenderModel.UI{} = ui, component_encoders, %Caches{} = caches) do
    {cmds, caches} =
      Enum.reduce(component_encoders, {[], caches}, fn {field, encoder}, {cmds_acc, caches_acc} ->
        encode_component(Map.get(ui, field), encoder, cmds_acc, caches_acc)
      end)

    {Enum.reverse(cmds), caches}
  end

  @spec encode_window_with_metrics(RenderModel.Window.t(), [binary()], Caches.t()) ::
          {[binary()], Caches.t(), window_metrics()}
  defp encode_window_with_metrics(%RenderModel.Window{} = window, cmds, %Caches{} = caches) do
    content_fp = window_content_fingerprint(window)
    overlay_fp = window_overlay_fingerprint(window)

    {file_identity_update, caches} =
      Caches.prepare_file_identity(caches, window.window_id, window.file_identity)

    {overview, caches} =
      Caches.prepare_diagnostic_overview(
        caches,
        window.window_id,
        window.gutter,
        window.full_refresh
      )

    {retain_gutter?, authored_change, caches} =
      Caches.prepare_gutter(caches, window.window_id, window.gutter, window.full_refresh)

    {metadata, metadata_metrics} =
      WindowEncoder.encode_frame_metadata_with_metrics(
        window,
        retain_gutter?,
        authored_change,
        overview
      )

    previous_content_fp = Map.get(caches.last_window_content_fps, window.window_id)
    previous_overlay_fp = Map.get(caches.last_window_overlay_fps, window.window_id)
    previous_content_epoch = Map.get(caches.last_window_content_epochs, window.window_id)

    previous_row_keys =
      Map.get(caches.last_resident_row_keys, window.window_id) ||
        Map.get(caches.last_window_row_keys, window.window_id, [])

    previous_rows = Map.get(caches.last_window_rows, window.window_id, [])

    change = %{
      metadata: metadata,
      metadata_metrics: metadata_metrics,
      content_fp: content_fp,
      overlay_fp: overlay_fp,
      previous_content_fp: previous_content_fp,
      previous_overlay_fp: previous_overlay_fp,
      previous_content_epoch: previous_content_epoch,
      previous_row_keys: previous_row_keys,
      previous_rows: previous_rows,
      file_identity_update: file_identity_update,
      delta_pending?: MapSet.member?(caches.pending_window_delta_ids, window.window_id)
    }

    encode_window_change(window, cmds, caches, change)
  end

  @spec encode_window_change(RenderModel.Window.t(), [binary()], Caches.t(), map()) ::
          {[binary()], Caches.t(), window_metrics()}
  defp encode_window_change(
         %RenderModel.Window{} = window,
         cmds,
         %Caches{} = caches,
         %{delta_pending?: true} = change
       ) do
    encode_full_window_change(window, cmds, caches, change)
  end

  defp encode_window_change(
         %RenderModel.Window{row_store_mode: {:resident, _count}, row_delta: nil} = window,
         cmds,
         caches,
         change
       ) do
    encode_full_window_change(window, cmds, caches, change)
  end

  defp encode_window_change(
         %RenderModel.Window{
           row_store_mode: {:resident, _count},
           row_delta: %RowDelta{splices: [_ | _]},
           content_epoch: epoch,
           full_refresh: false
         } = window,
         cmds,
         %Caches{} = caches,
         %{previous_content_epoch: epoch} = change
       ) do
    # A render-equivalent replacement still advances the resident row revision.
    encode_delta_window_change(window, cmds, caches, change)
  end

  defp encode_window_change(
         %RenderModel.Window{} = window,
         cmds,
         %Caches{} = caches,
         %{
           content_fp: content_fp,
           previous_content_fp: previous_content_fp,
           previous_content_epoch: previous_content_epoch,
           file_identity_update: identity
         } = change
       )
       when previous_content_epoch == window.content_epoch and not window.full_refresh and
              (previous_content_fp != content_fp or identity == :replace) do
    encode_delta_window_change(window, cmds, caches, change)
  end

  defp encode_window_change(
         %RenderModel.Window{} = window,
         cmds,
         %Caches{} = caches,
         %{
           content_fp: content_fp,
           previous_content_fp: previous_content_fp,
           file_identity_update: identity
         } = change
       )
       when previous_content_fp != content_fp or identity == :replace do
    encode_full_window_change(window, cmds, caches, change)
  end

  defp encode_window_change(
         %RenderModel.Window{} = window,
         cmds,
         %Caches{} = caches,
         %{
           metadata: metadata,
           metadata_metrics: metadata_metrics,
           content_fp: content_fp,
           overlay_fp: overlay_fp,
           previous_overlay_fp: previous_overlay_fp
         }
       )
       when previous_overlay_fp != overlay_fp do
    delta = WindowEncoder.encode_overlay_delta(window)
    caches = put_window_fingerprints(caches, window.window_id, content_fp, overlay_fp, nil)
    encoded = [delta | metadata]

    {Enum.reverse(encoded) ++ cmds, caches, add_overlay_delta_metrics(metadata_metrics, delta)}
  end

  defp encode_window_change(
         %RenderModel.Window{} = window,
         cmds,
         %Caches{} = caches,
         %{metadata: metadata, metadata_metrics: metadata_metrics}
       ) do
    delta = WindowEncoder.encode_overlay_delta(window)
    encoded = [delta | metadata]

    {Enum.reverse(encoded) ++ cmds, caches, add_overlay_delta_metrics(metadata_metrics, delta)}
  end

  @spec encode_full_window_change(RenderModel.Window.t(), [binary()], Caches.t(), map()) ::
          {[binary()], Caches.t(), window_metrics()}
  defp encode_full_window_change(
         %RenderModel.Window{} = window,
         cmds,
         %Caches{} = caches,
         %{
           metadata: metadata,
           metadata_metrics: metadata_metrics,
           content_fp: content_fp,
           overlay_fp: overlay_fp
         }
       ) do
    {content, content_metrics} = WindowEncoder.encode_window_content_with_metrics(window)
    encoded = [content | metadata]

    caches = put_window_fingerprints(caches, window.window_id, content_fp, overlay_fp, window)

    {Enum.reverse(encoded) ++ cmds, caches,
     merge_window_metrics(content_metrics, metadata_metrics)}
  end

  @spec encode_delta_window_change(RenderModel.Window.t(), [binary()], Caches.t(), map()) ::
          {[binary()], Caches.t(), window_metrics()}
  defp encode_delta_window_change(
         %RenderModel.Window{} = window,
         cmds,
         %Caches{} = caches,
         %{
           metadata: metadata,
           metadata_metrics: metadata_metrics,
           content_fp: content_fp,
           overlay_fp: overlay_fp,
           previous_row_keys: previous_row_keys,
           previous_rows: previous_rows,
           file_identity_update: identity
         }
       ) do
    {delta, caches} =
      case identity_only_row_delta(window, identity, previous_rows) do
        %RowDelta{} = row_delta ->
          # This A2 replaces pane metadata but leaves the base store intact. Do not
          # replace the row reference cache or schedule a row snapshot for it.
          {delta, _has_refs?} = WindowEncoder.encode_rows_delta(window, row_delta, %{}, identity)
          {delta, put_window_fingerprints(caches, window.window_id, content_fp, overlay_fp, nil)}

        nil ->
          previous_hashes = Map.new(previous_row_keys)

          {delta, _has_refs?} =
            encode_row_change(window, previous_rows, previous_hashes, identity)

          caches =
            put_window_delta_pending(caches, window.window_id, content_fp, overlay_fp, window)

          {delta, caches}
      end

    encoded = [delta | metadata]

    metrics = add_rows_delta_metrics(metadata_metrics, delta)

    {Enum.reverse(encoded) ++ cmds, caches, metrics}
  end

  @spec identity_only_row_delta(
          RenderModel.Window.t(),
          :retain | :replace,
          [RenderModel.Window.Row.t()]
        ) :: RowDelta.t() | nil
  defp identity_only_row_delta(%{row_delta: %RowDelta{splices: []} = delta}, :replace, _previous),
    do: delta

  defp identity_only_row_delta(
         %{row_store_mode: :windowed, row_delta: nil, rows: rows},
         :replace,
         rows
       ) do
    count = length(rows)
    {:ok, delta} = RowDelta.new(count, count, [])
    delta
  end

  defp identity_only_row_delta(_window, _identity, _previous), do: nil

  @spec encode_row_change(
          RenderModel.Window.t(),
          [RenderModel.Window.Row.t()],
          map(),
          :retain | :replace
        ) :: {binary(), boolean()}
  defp encode_row_change(%{row_delta: %RowDelta{} = delta} = window, _rows, hashes, identity) do
    WindowEncoder.encode_rows_delta(window, delta, hashes, identity)
  end

  defp encode_row_change(window, previous_rows, hashes, identity) do
    if viewport_delta?(window.rows, hashes) do
      WindowEncoder.encode_viewport_delta(window, hashes, identity)
    else
      delta = RowDelta.from_snapshots(previous_rows, window.rows)
      WindowEncoder.encode_rows_delta(window, delta, hashes, identity)
    end
  end

  @spec viewport_delta?([RenderModel.Window.Row.t()], %{non_neg_integer() => non_neg_integer()}) ::
          boolean()
  defp viewport_delta?(rows, previous_hashes) do
    Enum.all?(rows, fn row ->
      case Map.fetch(previous_hashes, row.row_id) do
        {:ok, hash} -> hash == row.content_hash
        :error -> true
      end
    end)
  end

  @spec put_window_fingerprints(
          Caches.t(),
          non_neg_integer(),
          integer(),
          integer(),
          RenderModel.Window.t() | nil
        ) :: Caches.t()
  defp put_window_fingerprints(%Caches{} = caches, window_id, content_fp, overlay_fp, window) do
    caches = %{
      caches
      | last_window_content_fps: Map.put(caches.last_window_content_fps, window_id, content_fp),
        last_window_overlay_fps: Map.put(caches.last_window_overlay_fps, window_id, overlay_fp),
        pending_window_delta_ids: MapSet.delete(caches.pending_window_delta_ids, window_id)
    }

    put_window_snapshot(caches, window_id, window)
  end

  @spec put_window_delta_pending(
          Caches.t(),
          non_neg_integer(),
          integer(),
          integer(),
          RenderModel.Window.t()
        ) :: Caches.t()
  defp put_window_delta_pending(%Caches{} = caches, window_id, content_fp, overlay_fp, window) do
    caches = %{
      caches
      | last_window_content_fps: Map.put(caches.last_window_content_fps, window_id, content_fp),
        last_window_overlay_fps: Map.put(caches.last_window_overlay_fps, window_id, overlay_fp),
        pending_window_delta_ids: MapSet.put(caches.pending_window_delta_ids, window_id)
    }

    put_window_snapshot(caches, window_id, window)
  end

  @spec put_window_snapshot(Caches.t(), non_neg_integer(), RenderModel.Window.t() | nil) ::
          Caches.t()
  defp put_window_snapshot(caches, _window_id, nil), do: caches

  defp put_window_snapshot(caches, _window_id, %RenderModel.Window{} = window),
    do: Caches.record_window_rows(caches, window)

  @spec window_content_fingerprint(RenderModel.Window.t()) :: integer()
  defp window_content_fingerprint(
         %RenderModel.Window{row_store_mode: {:resident, _count}} = window
       ) do
    :erlang.phash2({
      window.window_id,
      window.content_kind,
      window.row_store_mode,
      window.accessibility_label,
      window.accessibility_generation,
      window.rect,
      window.content_epoch,
      window.full_refresh,
      window.scroll_left,
      window.scroll_seq,
      window.horizontal_pan_ack,
      window.horizontal_pan_limit,
      row_content_key(window),
      # The rows a closed fold hides travel only in content frames (0x80, A1, A2), so a frame whose only change
      # is this list must fail the content gate and send a row-carrying frame, never an overlay delta.
      window.hidden_ranges,
      window.geometry
    })
  end

  defp window_content_fingerprint(%RenderModel.Window{} = window) do
    :erlang.phash2({
      window.window_id,
      window.content_kind,
      window.row_store_mode,
      window.accessibility_label,
      window.accessibility_generation,
      window.rect,
      window.content_epoch,
      window.full_refresh,
      window.scroll_left,
      window.horizontal_pan_ack,
      window.horizontal_pan_limit,
      # On the residence path the builder maintains an incremental digest of the
      # row set, so gate on it instead of re-hashing the (full-document) rows list
      # every frame. Off residence `content_digest` is nil and we hash `rows`
      # directly, keeping the fingerprint byte-identical to the windowed path.
      row_content_key(window),
      window.selection,
      window.accessibility_selection_ranges,
      window.search_matches,
      window.diagnostic_ranges,
      window.document_highlights,
      window.annotations,
      window.geometry,
      window.gutter,
      window.indent_guides
    })
  end

  # Row-content key for the content fingerprint. On the residence path the
  # builder supplies an incrementally maintained digest keyed by
  # row_id/content_hash; the O(changed rows) cost is paid upstream in
  # ResidentBuild's splice, making this gate O(1). Off residence there is no
  # digest and the raw rows list is hashed, preserving the exact windowed
  # fingerprint.
  @spec row_content_key(RenderModel.Window.t()) :: term()
  defp row_content_key(%RenderModel.Window{content_digest: nil} = window), do: window.rows

  defp row_content_key(%RenderModel.Window{content_digest: digest}),
    do: {:resident_digest, digest}

  @spec window_overlay_fingerprint(RenderModel.Window.t()) :: integer()
  defp window_overlay_fingerprint(
         %RenderModel.Window{row_store_mode: {:resident, _count}} = window
       ),
       do: :erlang.phash2(window.cursor_shape)

  defp window_overlay_fingerprint(%RenderModel.Window{} = window) do
    :erlang.phash2({
      Map.get(window, :cursor_visible, true),
      window.cursor_row,
      window.cursor_col,
      window.cursor_shape,
      window.cursorline,
      window.accessibility_cursor
    })
  end

  @spec empty_window_metrics() :: window_metrics()
  defp empty_window_metrics do
    %{row_bytes: 0, overlay_bytes: 0, gutter_bytes: 0, annotation_bytes: 0, metadata_bytes: 0}
  end

  @spec add_overlay_delta_metrics(window_metrics(), binary()) :: window_metrics()
  defp add_overlay_delta_metrics(metrics, delta) when is_binary(delta) do
    %{metrics | overlay_bytes: metrics.overlay_bytes + byte_size(delta)}
  end

  @spec add_rows_delta_metrics(window_metrics(), binary()) :: window_metrics()
  defp add_rows_delta_metrics(metrics, delta) when is_binary(delta) do
    %{metrics | row_bytes: metrics.row_bytes + byte_size(delta)}
  end

  @spec merge_window_metrics(window_metrics(), window_metrics()) :: window_metrics()
  defp merge_window_metrics(left, right) do
    %{
      row_bytes: left.row_bytes + right.row_bytes,
      overlay_bytes: left.overlay_bytes + right.overlay_bytes,
      gutter_bytes: left.gutter_bytes + right.gutter_bytes,
      annotation_bytes: left.annotation_bytes + right.annotation_bytes,
      metadata_bytes: left.metadata_bytes + right.metadata_bytes
    }
  end

  @spec encode_component(term(), module(), [binary()], Caches.t()) :: {[binary()], Caches.t()}
  defp encode_component(nil, _encoder, cmds, caches), do: {cmds, caches}

  defp encode_component(value, encoder, cmds, caches) do
    case encoder.encode(value, caches) do
      {nil, caches} -> {cmds, caches}
      {cmd, caches} -> {[cmd | cmds], caches}
    end
  end
end
