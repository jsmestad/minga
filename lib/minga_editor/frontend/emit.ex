defmodule MingaEditor.Frontend.Emit do
  @moduledoc """
  Stage 7: Emit.

  Encodes the composed frame as semantic render-model protocol commands, then handles shared title and window-background side channels.
  """

  alias Minga.Frontend.Adapter.GUI.Caches, as: AdapterCaches
  alias MingaEditor.RenderModel.Builder, as: RenderModelBuilder
  alias MingaEditor.RenderPipeline.Chrome
  alias MingaEditor.RenderPipeline.ComposedFrame
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Renderer.Caches
  alias MingaEditor.UI.FontRegistry
  alias Minga.Telemetry

  @typedoc "Emit context containing only the data emit needs."
  @type ctx :: Context.t()

  @typedoc "Frontend admission of one emitted frame batch."
  @type frame_admission :: MingaEditor.Frontend.Adapter.frame_admission()

  @doc """
  Converts the frame to semantic protocol command binaries and sends them to the frontend port.

  Also sends title and window background color when they change
  (side-channel writes). Returns updated caches, the renderer-owned font
  registry, the message store for write-back to the Editor process, and the
  frontend's admission of the frame batch. The admission is `nil` when no frame
  was submitted because encoding failed.
  """
  @spec emit(ComposedFrame.t(), ctx(), Chrome.t() | nil, Caches.t()) ::
          {Caches.t(), FontRegistry.t(), MingaEditor.UI.Panel.MessageStore.t(),
           frame_admission() | nil}
  def emit(frame, ctx, chrome \\ nil, caches \\ %Caches{}) do
    base =
      frame_base(caches, ctx.intent.frame.force_keyframe?, ctx.acknowledgement_required?, fn id ->
        Enum.any?(frame.windows, &(&1.window_id == id))
      end)

    emit(frame, ctx, chrome, caches, base)
  end

  @doc "Selects the eligible base before any resident pane can omit its full rows."
  @spec frame_base(Caches.t(), boolean(), boolean(), (non_neg_integer() -> boolean())) ::
          non_neg_integer()
  def frame_base(_caches, true, _acknowledgement_required?, _present?), do: 0

  def frame_base(caches, false, acknowledgement_required?, present?) do
    base =
      if acknowledgement_required?,
        do: caches.last_acknowledged_frame_seq,
        else: caches.last_emitted_frame_seq

    if base == 0 or AdapterCaches.windows_removed?(caches.adapter_gui_caches, present?),
      do: 0,
      else: base
  end

  @doc "Emits a frame with the same base used to build its pane models."
  @spec emit(ComposedFrame.t(), ctx(), Chrome.t() | nil, Caches.t(), non_neg_integer()) ::
          {Caches.t(), FontRegistry.t(), MingaEditor.UI.Panel.MessageStore.t(),
           frame_admission() | nil}
  def emit(frame, ctx, chrome, caches, base_frame_seq) do
    {caches, ctx, admission} = emit_semantic(frame, ctx, chrome, caches, base_frame_seq)
    {caches, ctx.font_registry, ctx.message_store, admission}
  end

  @spec emit_semantic(ComposedFrame.t(), ctx(), Chrome.t() | nil, Caches.t(), non_neg_integer()) ::
          {Caches.t(), ctx(), frame_admission() | nil}
  defp emit_semantic(frame, ctx, chrome, caches, base_frame_seq) do
    {render_model, ctx} =
      Telemetry.span([:minga, :render, :ui_model_build], %{}, fn ->
        RenderModelBuilder.build(frame, ctx, chrome)
      end)

    frame_seq = frame_seq(ctx)
    keyframe? = base_frame_seq == 0

    caches =
      if keyframe? do
        # A keyframe re-establishes the frontend from scratch, so drop every
        # side-channel delta cache too: clearing last_title/last_window_bg forces
        # the title and window background to re-send, restoring a frontend that lost
        # them mid-session (mirrors Caches.reset_frontend_state/1) (#2219).
        %{
          caches
          | adapter_gui_caches: AdapterCaches.new(),
            last_title: nil,
            last_window_bg: nil,
            last_link_cursor: nil
        }
      else
        caches
      end

    case encode_adapter_frame(render_model, caches) do
      {:error, error} ->
        Minga.Log.warning(:render, "Discarded invalid GUI frame: #{Exception.message(error)}")

        {Caches.reset_frontend_state(caches, caches.recovery_generation), ctx, nil}

      {:ok, encoded_frame} ->
        emit_encoded_frame(
          encoded_frame,
          render_model,
          ctx,
          caches,
          frame_seq,
          base_frame_seq,
          keyframe?
        )
    end
  end

  @spec encode_adapter_frame(Minga.RenderModel.t(), Caches.t()) ::
          {:ok, Minga.Frontend.Adapter.GUI.EncodedFrame.t()} | {:error, Exception.t()}
  defp encode_adapter_frame(render_model, caches) do
    Telemetry.span_with_stop_metadata([:minga, :render, :adapter_encode], %{}, fn ->
      case Minga.Frontend.Adapter.GUI.encode_checked(render_model, caches.adapter_gui_caches) do
        {:ok, encoded_frame} ->
          {{:ok, encoded_frame}, adapter_encode_metadata(encoded_frame.metrics)}

        {:error, error} ->
          {{:error, error}, %{encoding_error: true}}
      end
    end)
  end

  @spec emit_encoded_frame(
          Minga.Frontend.Adapter.GUI.EncodedFrame.t(),
          Minga.RenderModel.t(),
          ctx(),
          Caches.t(),
          non_neg_integer(),
          non_neg_integer(),
          boolean()
        ) :: {Caches.t(), ctx(), frame_admission() | nil}
  defp emit_encoded_frame(
         encoded_frame,
         render_model,
         ctx,
         caches,
         frame_seq,
         base_frame_seq,
         keyframe?
       ) do
    {focus_commands, chrome_commands} = focus_owner_commands(encoded_frame, caches)
    caches = %{caches | adapter_gui_caches: encoded_frame.caches}
    input_seq = ctx.intent.frame.last_input_seq

    surface_layout_command =
      Minga.Frontend.Adapter.GUI.SurfaceLayoutEncoder.encode_command(ctx.surface_placements)

    {font_registration_commands, font_registry} =
      flush_font_registration_commands(ctx.font_registry)

    ctx = Context.with_font_registry(ctx, font_registry)

    commands =
      [Protocol.encode_begin_frame(frame_seq, base_frame_seq, caches.recovery_generation)] ++
        presentation_target_commands(ctx) ++
        font_registration_commands ++
        focus_commands ++
        encoded_frame.metal_commands ++
        chrome_commands ++
        [surface_layout_command, Protocol.encode_commit_frame(frame_seq, input_seq)]

    if keyframe? do
      Minga.Log.info(
        :render,
        "Emitting complete keyframe #{frame_seq}"
      )
    end

    caches = %{caches | last_emitted_frame_seq: frame_seq, last_frame_keyframe?: keyframe?}

    caches =
      if ctx.acknowledgement_required?,
        do: caches,
        else: Caches.acknowledge_frame(caches, frame_seq, caches.recovery_generation)

    byte_count = IO.iodata_length(commands)

    Telemetry.span(
      [:minga, :render, :emit_prepare],
      %{byte_count: byte_count, input_seq: input_seq, frame_seq: frame_seq, keyframe?: keyframe?},
      fn ->
        port_manager = ctx.intent.frame.port_manager
        admission = MingaEditor.Frontend.send_render_commands(port_manager, commands)
        caches = send_title(render_model, port_manager, caches)
        caches = send_window_bg(render_model, port_manager, caches)
        {send_link_cursor(ctx, port_manager, caches), ctx, admission}
      end
    )
  rescue
    error in [Minga.Protocol.EncodingError, Minga.Frontend.Adapter.GUI.EncodingError] ->
      Minga.Log.warning(:render, "Discarded invalid GUI frame: #{Exception.message(error)}")

      {Caches.reset_frontend_state(caches, caches.recovery_generation), ctx, nil}
  end

  # Ownership is chrome state, but must precede window content on the wire.
  # Unchanged frames avoid even walking the chrome list.
  @spec focus_owner_commands(Minga.Frontend.Adapter.GUI.EncodedFrame.t(), Caches.t()) ::
          {[binary()], [binary()]}
  defp focus_owner_commands(
         %{caches: %{last_focus_owner_fp: fp}, chrome_commands: commands},
         %{adapter_gui_caches: %{last_focus_owner_fp: fp}}
       ),
       do: {[], commands}

  defp focus_owner_commands(%{chrome_commands: commands}, _caches),
    do: take_focus_owner_command(commands)

  @spec take_focus_owner_command([binary()]) :: {[binary()], [binary()]}
  defp take_focus_owner_command([]), do: {[], []}
  defp take_focus_owner_command([<<0xAA, _::binary>> = owner | rest]), do: {[owner], rest}

  defp take_focus_owner_command([command | rest]) do
    {owner, remaining} = take_focus_owner_command(rest)
    {owner, [command | remaining]}
  end

  @spec presentation_target_commands(ctx()) :: [binary()]
  defp presentation_target_commands(%{intent: %{frame: %{presentation_target: nil}}}), do: []

  defp presentation_target_commands(%{intent: %{frame: %{presentation_target: target}}} = ctx) do
    [Protocol.encode_presentation_target(target, target_revision(ctx))]
  end

  @spec target_revision(ctx()) :: non_neg_integer()
  defp target_revision(%{intent: %{revision: revision}}), do: revision

  # The async render path threads Renderer.Server's monotonic seq through the
  # context; sync/headless paths leave it nil, so we mint a fresh monotonic value
  # to keep frame_seq strictly advancing per emit on every path.
  @spec frame_seq(ctx()) :: non_neg_integer()
  defp frame_seq(%{frame_seq: seq}) when is_integer(seq) and seq >= 0, do: seq
  defp frame_seq(_ctx), do: System.unique_integer([:positive, :monotonic])

  @spec adapter_encode_metadata(Minga.Frontend.Adapter.GUI.EncodedFrame.metrics()) :: map()
  defp adapter_encode_metadata(metrics) do
    window_metrics = metrics.window

    %{
      window_row_bytes: window_metrics.row_bytes,
      window_overlay_bytes: window_metrics.overlay_bytes,
      window_gutter_bytes: window_metrics.gutter_bytes,
      window_annotation_bytes: window_metrics.annotation_bytes,
      window_metadata_bytes: window_metrics.metadata_bytes,
      metal_ui_bytes: metrics.metal_ui_bytes,
      chrome_bytes: metrics.chrome_bytes
    }
  end

  # ── Font registry context (shared) ───────────────────────────────────────

  @spec flush_font_registration_commands(FontRegistry.t()) :: {[binary()], FontRegistry.t()}
  defp flush_font_registration_commands(%FontRegistry{} = registry) do
    commands =
      registry
      |> FontRegistry.pending_registrations()
      |> Enum.map(fn {font_id, family} -> Protocol.encode_register_font(font_id, family) end)

    {commands, FontRegistry.mark_registered(registry)}
  end

  # ── Side-channel writes (shared) ─────────────────────────────────────────

  @spec send_title(Minga.RenderModel.t() | ctx(), GenServer.server() | nil, Caches.t()) ::
          Caches.t()
  defp send_title(%Minga.RenderModel{title: title}, port_manager, caches) do
    if title != caches.last_title do
      case MingaEditor.Frontend.set_title(port_manager, title) do
        :accepted -> %{caches | last_title: title}
        :unwritable -> caches
      end
    else
      caches
    end
  end

  @spec send_window_bg(Minga.RenderModel.t() | ctx(), GenServer.server() | nil, Caches.t()) ::
          Caches.t()
  defp send_window_bg(%Minga.RenderModel{window_bg: bg}, port_manager, caches) do
    if bg != caches.last_window_bg do
      case MingaEditor.Frontend.set_window_bg(port_manager, bg) do
        :accepted -> %{caches | last_window_bg: bg}
        :unwritable -> caches
      end
    else
      caches
    end
  end

  # Edge-triggered out-of-band cursor hint for the Cmd/Ctrl+hover link preview
  # (#2630). Mirrors send_title/send_window_bg: only emits when the navigable
  # state flips, so an unchanged preview never re-sends. GUI-only by construction
  # (ctx.link_cursor is gated on gui? when the context is built).
  @spec send_link_cursor(ctx(), GenServer.server() | nil, Caches.t()) :: Caches.t()
  defp send_link_cursor(%{gui?: true, link_cursor: active}, port_manager, caches) do
    if active != caches.last_link_cursor do
      case MingaEditor.Frontend.set_link_cursor(port_manager, active) do
        :accepted -> %{caches | last_link_cursor: active}
        :unwritable -> caches
      end
    else
      caches
    end
  end

  defp send_link_cursor(_ctx, _port_manager, caches), do: caches
end
