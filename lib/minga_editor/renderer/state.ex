defmodule MingaEditor.Renderer.State do
  @moduledoc """
  Complete long-lived state owned by `MingaEditor.Renderer.Server`.

  Renderer caches, font registration, frontend acknowledgement state, resident
  windows, observed buffer monitors, and coalesced frame credit live here. Public
  transitions centralize lifecycle cleanup so window close, buffer replacement,
  reset, and exact monitor `:DOWN` all discard the same state.
  """

  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Manager, as: FrontendManager
  alias MingaEditor.Frontend.ResourcePolicy
  alias MingaEditor.RenderPipeline
  alias MingaEditor.RenderModel.UI.AgentChatBuilder
  alias MingaEditor.RenderModel.UI.AgentChatResident
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.Renderer.AckLease
  alias MingaEditor.Renderer.EditHistory
  alias MingaEditor.Renderer.HighlightCache
  alias MingaEditor.Renderer.Submission
  alias MingaEditor.Renderer.FrameAttempt
  alias MingaEditor.Renderer.Caches
  alias MingaEditor.Renderer.RejectionState
  alias MingaEditor.Renderer.ObservedBuffers
  alias MingaEditor.Renderer.ResidentWindowState
  alias MingaEditor.Renderer.TextPresentations
  alias MingaEditor.Renderer.WindowCache
  alias MingaEditor.Renderer.TextInteractionIndex.Reader
  alias MingaEditor.UI.FontRegistry
  alias MingaEditor.UI.Panel.MessageStore
  alias MingaEditor.Window

  @type editor_ref :: pid() | atom() | nil
  @type pipeline :: (Input.t() -> Input.t())
  @type recovery_reserver :: (-> FrontendManager.recovery_context())
  @typep review_windows :: %{optional(Window.id()) => {pos_integer(), WindowCache.t()}}

  @type frame_successor :: FrameAttempt.t()
  @type frame_credit ::
          :idle
          | {:scheduled, reference(), FrameAttempt.t(), non_neg_integer(),
             frame_successor() | nil}
          | {:awaiting_ack, AckLease.t(), frame_successor() | nil}

  @type t :: %__MODULE__{
          editor_pid: editor_ref(),
          highlights: Submission.highlights(),
          semantic_tokens: Submission.semantic_tokens(),
          highlight_cache: HighlightCache.t(),
          agent_transcript: AgentChatResident.t() | nil,
          peek_transcript: AgentChatResident.t() | nil,
          frame_credit: frame_credit(),
          next_frame_seq: non_neg_integer(),
          ack_timeout_ms: pos_integer(),
          font_registry: FontRegistry.t(),
          caches: Caches.t(),
          message_store: MessageStore.t() | nil,
          resident_windows: %{optional(Window.id()) => ResidentWindowState.t()},
          review_windows: review_windows(),
          text_presentations: TextPresentations.t(),
          observed_buffers: ObservedBuffers.t(),
          edit_histories: %{optional(pid()) => EditHistory.t()},
          pipeline: pipeline(),
          require_ack?: boolean(),
          recovery_reserver: recovery_reserver() | nil,
          rejection_state: RejectionState.t()
        }

  defstruct editor_pid: nil,
            highlights: %{},
            semantic_tokens: %{},
            highlight_cache: HighlightCache.new(),
            agent_transcript: nil,
            peek_transcript: nil,
            frame_credit: :idle,
            next_frame_seq: 1,
            ack_timeout_ms: 2_000,
            font_registry: FontRegistry.new(),
            caches: Caches.new(),
            message_store: nil,
            resident_windows: %{},
            review_windows: %{},
            text_presentations: nil,
            observed_buffers: ObservedBuffers.new(),
            edit_histories: %{},
            pipeline: &RenderPipeline.run/1,
            require_ack?: true,
            recovery_reserver: nil,
            rejection_state: RejectionState.new()

  @spec new(keyword()) :: t()
  def new(opts) do
    %__MODULE__{
      editor_pid: Keyword.get(opts, :editor_pid, MingaEditor),
      pipeline: Keyword.get(opts, :pipeline, &RenderPipeline.run/1),
      require_ack?: Keyword.get(opts, :require_ack?, not Keyword.has_key?(opts, :pipeline)),
      ack_timeout_ms: Keyword.get(opts, :ack_timeout_ms, 2_000),
      next_frame_seq: Keyword.get(opts, :next_frame_seq, 1),
      caches: Caches.new(Keyword.get(opts, :recovery_generation, 0)),
      text_presentations: TextPresentations.new(),
      recovery_reserver: Keyword.get(opts, :recovery_reserver)
    }
  end

  @doc "Reserves a wire sequence at admission; caller sequences are lower bounds."
  @spec reserve_submission_sequence(t(), non_neg_integer()) :: {t(), non_neg_integer()}
  def reserve_submission_sequence(%__MODULE__{} = state, requested) do
    seq = max(requested, state.next_frame_seq)
    {%{state | next_frame_seq: seq + 1}, seq}
  end

  @doc "Reserves a retry, reusing the unissued queued successor's identity if present."
  @spec reserve_retry_sequence(t(), FrameAttempt.t()) :: {t(), non_neg_integer()}
  def reserve_retry_sequence(%__MODULE__{} = state, rejected) do
    seq = recovery_sequence(state.frame_credit, rejected.seq, state.next_frame_seq)
    {%{state | next_frame_seq: max(state.next_frame_seq, seq + 1)}, seq}
  end

  @spec recovery_sequence(frame_credit(), non_neg_integer(), non_neg_integer()) ::
          non_neg_integer()
  defp recovery_sequence({:awaiting_ack, _, %FrameAttempt{seq: seq}}, rejected, _next)
       when seq > rejected, do: seq

  defp recovery_sequence({:scheduled, _, _, _, %FrameAttempt{seq: seq}}, rejected, _next)
       when seq > rejected, do: seq

  defp recovery_sequence(_credit, rejected, next), do: max(rejected + 1, next)

  @doc "Returns the protected read capability owned by this renderer generation."
  @spec text_interaction_reader(t()) :: Reader.t()
  def text_interaction_reader(%__MODULE__{text_presentations: presentations}),
    do: TextPresentations.reader(presentations)

  @doc "Reserves fresh connection context without rewinding local or pending wire identities."
  @spec reserve_recovery_context(t()) :: {t(), FrontendManager.recovery_context()}
  def reserve_recovery_context(%__MODULE__{recovery_reserver: reserver} = state)
      when is_function(reserver, 0) do
    {_generation, next_frame_seq} = context = reserver.()
    {%{state | next_frame_seq: max(state.next_frame_seq, next_frame_seq)}, context}
  end

  @typedoc """
  Outcome of admitting one transcript update.

  `{:admitted, fallbacks}` names entries, with the codec field that exceeded its limit, that newly show a fallback notice. `:reseed_required` means the update did not match the resident base. `{:failed, error}` is defense in depth: no root from another presentation is ever kept.
  """
  @type transcript_admission ::
          :admitted
          | {:admitted, nonempty_list({AgentChatResident.key(), atom()})}
          | :reseed_required
          | {:failed, Minga.Frontend.Adapter.GUI.EncodingError.t()}

  @doc """
  Installs presentation updates before any submission can be rejected or coalesced.

  The transcript update is admitted against the resident root in mailbox order, and the returned intent carries the immutable root for this revision. A noncontiguous or cross-generation update leaves the last good root in place and returns `:reseed_required`.
  """
  @spec receive_submission(t(), Submission.t()) :: {t(), Intent.t(), transcript_admission()}
  def receive_submission(%__MODULE__{} = state, submission) do
    {intent, highlights, semantic_tokens} =
      Submission.materialize(submission, state.highlights, state.semantic_tokens)

    cache = HighlightCache.retain(state.highlight_cache, intent)

    {admission, root} =
      admit_transcript(state.agent_transcript, Submission.transcript(submission), intent)

    {peek_admission, peek_root} =
      admit_peek(state.peek_transcript, Submission.peek_transcript(submission))

    intent =
      intent
      |> Intent.with_agent_transcript(root)
      |> Intent.with_peek_transcript(peek_root)

    {%{
       state
       | highlights: highlights,
         semantic_tokens: semantic_tokens,
         highlight_cache: cache,
         agent_transcript: root,
         peek_transcript: peek_root
     }, intent, combine_admissions(admission, peek_admission)}
  end

  @spec admit_peek(AgentChatResident.t() | nil, term()) ::
          {transcript_admission(), AgentChatResident.t() | nil}
  defp admit_peek(root, update) do
    case AgentChatBuilder.admit_peek(root, update) do
      {:ok, next} -> {admitted(AgentChatResident.new_fallbacks(root, next)), next}
      {:reseed, last} -> {:reseed_required, last}
    end
  rescue
    error in Minga.Frontend.Adapter.GUI.EncodingError ->
      {{:failed, error}, retained_root(root, update)}
  end

  @spec combine_admissions(transcript_admission(), transcript_admission()) ::
          transcript_admission()
  defp combine_admissions(:admitted, peek), do: peek
  defp combine_admissions(parent, :admitted), do: parent
  defp combine_admissions(:reseed_required, _peek), do: :reseed_required
  defp combine_admissions(_parent, :reseed_required), do: :reseed_required
  defp combine_admissions({:admitted, parent}, {:admitted, peek}), do: {:admitted, parent ++ peek}
  defp combine_admissions({:failed, _} = failure, _peek), do: failure
  defp combine_admissions(_parent, {:failed, _} = failure), do: failure

  @spec admit_transcript(AgentChatResident.t() | nil, term(), Intent.t()) ::
          {transcript_admission(), AgentChatResident.t() | nil}
  defp admit_transcript(root, update, intent) do
    case AgentChatBuilder.admit(root, update, intent) do
      {:ok, next} -> {admitted(AgentChatResident.new_fallbacks(root, next)), next}
      {:reseed, root} -> {:reseed_required, root}
    end
  rescue
    # Admission measures with fallbacks, so this is defense in depth. Never keep
    # another presentation's root for an update addressed to a different one.
    error in Minga.Frontend.Adapter.GUI.EncodingError ->
      {{:failed, error}, retained_root(root, update)}
  end

  defp admitted([]), do: :admitted
  defp admitted(keys), do: {:admitted, keys}

  defp retained_root(%AgentChatResident{identity: identity} = root, update)
       when is_tuple(update) and elem(update, 1) == identity,
       do: root

  defp retained_root(root, nil), do: root
  defp retained_root(_root, _update), do: nil

  @doc "Records one buffer observation in that buffer's edit history."
  @spec record_edits(t(), pid(), Minga.Buffer.RendererConsume.t()) :: t()
  def record_edits(%__MODULE__{} = state, buffer, consumed) when is_pid(buffer),
    do: %{
      state
      | edit_histories:
          Map.put(
            state.edit_histories,
            buffer,
            EditHistory.record(Map.get(state.edit_histories, buffer), consumed)
          )
    }

  @doc "Keeps the edit histories of the buffers the renderer observes and drops the rest."
  @spec retain_edit_histories(t(), [pid()]) :: t()
  def retain_edit_histories(%__MODULE__{} = state, buffers) when is_list(buffers),
    do: %{state | edit_histories: Map.take(state.edit_histories, buffers)}

  @doc "Prepares derived highlights from this attempt's immutable sources."
  @spec prepare_highlights(t(), Intent.t()) :: {t(), HighlightCache.highlights()}
  def prepare_highlights(%__MODULE__{} = state, %Intent{} = intent) do
    {cache, highlights} = HighlightCache.prepare(state.highlight_cache, intent)
    {%{state | highlight_cache: cache}, highlights}
  end

  @spec accept_intent(t(), Intent.t()) :: {:accepted, t()} | {:blocked, t()}
  def accept_intent(%__MODULE__{} = state, %Intent{} = intent) do
    if RejectionState.blocks?(state.rejection_state, intent) do
      {:blocked, state}
    else
      {:accepted, %{state | rejection_state: RejectionState.clear(state.rejection_state)}}
    end
  end

  @spec rendering?(t()) :: boolean()
  def rendering?(%__MODULE__{frame_credit: :idle}), do: false
  def rendering?(%__MODULE__{}), do: true

  @spec awaiting_lease(t()) :: AckLease.t() | nil
  def awaiting_lease(%__MODULE__{frame_credit: {:awaiting_ack, %AckLease{} = lease, _successor}}),
    do: lease

  def awaiting_lease(%__MODULE__{}), do: nil

  @spec schedule_frame(t(), FrameAttempt.t(), reference()) :: t()
  def schedule_frame(%__MODULE__{} = state, %FrameAttempt{} = attempt, token)
      when is_reference(token) do
    %{state | frame_credit: {:scheduled, token, attempt, 0, nil}}
  end

  @spec coalesce_frame(t(), FrameAttempt.t()) ::
          :idle | {:coalesced, t(), FrameAttempt.t() | nil}
  def coalesce_frame(%__MODULE__{frame_credit: :idle}, %FrameAttempt{}), do: :idle

  def coalesce_frame(
        %__MODULE__{frame_credit: {:scheduled, token, current, retry_count, successor}} = state,
        %FrameAttempt{} = attempt
      ) do
    {:coalesced, %{state | frame_credit: {:scheduled, token, current, retry_count, attempt}},
     successor}
  end

  def coalesce_frame(
        %__MODULE__{frame_credit: {:awaiting_ack, lease, successor}} = state,
        %FrameAttempt{} = attempt
      ) do
    {:coalesced, %{state | frame_credit: {:awaiting_ack, lease, attempt}}, successor}
  end

  @spec consume_render_token(t(), reference()) ::
          {:ok, t(), FrameAttempt.t(), non_neg_integer()} | :stale
  def consume_render_token(
        %__MODULE__{frame_credit: {:scheduled, token, %FrameAttempt{} = attempt, retry_count, _}} =
          state,
        token
      )
      when is_reference(token) do
    {:ok, state, attempt, retry_count}
  end

  def consume_render_token(%__MODULE__{}, token) when is_reference(token), do: :stale

  @spec await_ack(t(), AckLease.t()) :: t()
  def await_ack(
        %__MODULE__{frame_credit: {:scheduled, _token, _attempt, _retry_count, successor}} = state,
        %AckLease{} = lease
      ) do
    %{state | frame_credit: {:awaiting_ack, lease, successor}}
  end

  @spec advance_credit(t()) :: {:idle, t()} | {:schedule, t(), FrameAttempt.t()}
  def advance_credit(%__MODULE__{frame_credit: :idle} = state), do: {:idle, state}

  def advance_credit(%__MODULE__{frame_credit: {:scheduled, _, _, _, successor}} = state),
    do: advance_successor(%{state | frame_credit: :idle}, successor)

  def advance_credit(%__MODULE__{frame_credit: {:awaiting_ack, _, successor}} = state),
    do: advance_successor(%{state | frame_credit: :idle}, successor)

  @spec retry_scheduled_frame(t(), reference()) :: t()
  def retry_scheduled_frame(
        %__MODULE__{frame_credit: {:scheduled, _old_token, attempt, retry_count, successor}} =
          state,
        token
      )
      when is_reference(token) do
    %{state | frame_credit: {:scheduled, token, attempt, retry_count + 1, successor}}
  end

  @spec latest_successor(t(), FrameAttempt.t()) :: FrameAttempt.t()
  def latest_successor(%__MODULE__{frame_credit: {:scheduled, _, _, _, successor}}, fallback),
    do: FrameAttempt.latest(successor, fallback)

  def latest_successor(%__MODULE__{frame_credit: {:awaiting_ack, _, successor}}, fallback),
    do: FrameAttempt.latest(successor, fallback)

  def latest_successor(%__MODULE__{frame_credit: :idle}, fallback),
    do: FrameAttempt.latest(nil, fallback)

  @spec record_adaptation(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          ResourcePolicy.adaptation_descriptor(),
          Intent.t()
        ) :: {:ok, t()} | {:error, t()}
  def record_adaptation(
        %__MODULE__{frame_credit: {:awaiting_ack, %AckLease{} = lease, _successor}} = state,
        generation,
        frame_seq,
        %{dimension: dimension} = descriptor,
        %Intent{} = adapted
      )
      when lease.generation == generation and lease.attempt.seq == frame_seq do
    rejected = lease.attempt.intent
    # An adapted retry renders the original attempt's transcript root, never a fresh update.
    adapted =
      adapted
      |> Intent.with_agent_transcript(Intent.agent_transcript(rejected))
      |> Intent.with_peek_transcript(rejected.workspace.peek_transcript)

    if adapted != rejected and advertised_dimension?(rejected, dimension) do
      rejection_state =
        RejectionState.adapt(state.rejection_state, generation, frame_seq, descriptor, adapted)

      {:ok, %{state | rejection_state: rejection_state}}
    else
      {:error, state}
    end
  end

  def record_adaptation(%__MODULE__{} = state, _generation, _frame_seq, _descriptor, %Intent{}),
    do: {:error, state}

  @spec terminal_failure(t(), non_neg_integer(), atom()) :: t()
  def terminal_failure(
        %__MODULE__{frame_credit: {:awaiting_ack, %AckLease{} = lease, _successor}} = state,
        last_good_frame_seq,
        reason
      ) do
    rejection_state =
      RejectionState.terminal(
        state.rejection_state,
        lease.generation,
        lease.attempt.seq,
        last_good_frame_seq,
        reason,
        lease.attempt.intent
      )

    %{state | frame_credit: :idle, rejection_state: rejection_state}
  end

  @spec terminal_failure(t()) :: RejectionState.terminal() | nil
  def terminal_failure(%__MODULE__{} = state), do: state.rejection_state.terminal

  @spec consume_adaptation(t(), AckLease.t()) :: {:ok, t(), Intent.t()} | :error
  def consume_adaptation(
        %__MODULE__{
          frame_credit: {:awaiting_ack, %AckLease{} = lease, _successor},
          rejection_state: %{
            adaptation: %{
              generation: generation,
              frame_seq: frame_seq,
              dimension: dimension,
              rejected_value: rejected_value,
              adapted_value: adapted_value,
              intent: %Intent{} = adapted
            }
          }
        } = state,
        %AckLease{generation: generation, attempt: %FrameAttempt{seq: frame_seq}}
      )
      when lease.generation == generation and lease.attempt.seq == frame_seq and
             rejected_value != adapted_value and adapted != lease.attempt.intent do
    rejected = lease.attempt.intent

    if advertised_dimension?(rejected, dimension) do
      cleared = %{state | rejection_state: RejectionState.clear(state.rejection_state)}
      {:ok, cleared, adapted}
    else
      :error
    end
  end

  def consume_adaptation(%__MODULE__{}, %AckLease{}), do: :error

  @spec clear_rejection(t()) :: t()
  def clear_rejection(%__MODULE__{} = state) do
    %{state | rejection_state: RejectionState.clear(state.rejection_state)}
  end

  @spec reconcile_windows(t(), Intent.t()) :: t()
  def reconcile_windows(%__MODULE__{} = state, %Intent{windows: windows}) do
    wanted =
      Map.new(windows, fn
        {window_id, %{content: {:buffer, buffer}}} -> {window_id, buffer}
        {window_id, _semantic_window} -> {window_id, nil}
      end)

    resident_windows =
      Enum.reduce(wanted, %{}, fn
        {window_id, buffer}, acc when is_pid(buffer) ->
          existing = Map.get(state.resident_windows, window_id)

          resident =
            case existing do
              %ResidentWindowState{buffer: ^buffer} ->
                existing

              %ResidentWindowState{} ->
                ResidentWindowState.new(window_id, buffer, :buffer_replacement)

              nil ->
                ResidentWindowState.new(window_id, buffer, :renderer_restart)
            end

          Map.put(acc, window_id, resident)

        {_window_id, _non_buffer}, acc ->
          acc
      end)

    buffers = resident_windows |> Map.values() |> MapSet.new(& &1.buffer)
    observed_buffers = ObservedBuffers.reconcile(state.observed_buffers, buffers)

    %{
      state
      | resident_windows: resident_windows,
        review_windows: retain_review_windows(state.review_windows, windows),
        observed_buffers: observed_buffers
    }
  end

  @doc "Returns the cache owned by the currently reconciled window source."
  @spec window_cache(t(), Window.id()) :: WindowCache.t()
  def window_cache(%__MODULE__{} = state, id) do
    case {Map.get(state.resident_windows, id), Map.get(state.review_windows, id)} do
      {%ResidentWindowState{} = resident, _review} ->
        WindowCache.with_fetch_version(resident.render_cache, resident.last_version)

      {nil, {_generation, cache}} ->
        cache

      {nil, nil} ->
        WindowCache.reset()
    end
  end

  @doc "Retains only live read-only review windows after a completed frame."
  @spec commit_review_windows(t(), Input.t()) :: t()
  def commit_review_windows(%__MODULE__{} = state, %Input{} = output) do
    reviews =
      Enum.reduce(output.windows.map, %{}, fn
        {id,
         %{
           content: {:agent_review, :semantic},
           accessibility_generation: generation,
           render_cache: cache
         }},
        acc ->
          Map.put(acc, id, {generation, cache})

        {_id, _other}, acc ->
          acc
      end)

    %{state | review_windows: reviews}
  end

  @doc "Requests a review keyframe without retiring its compatible identities."
  @spec invalidate_review_window(t(), Window.id()) :: t()
  def invalidate_review_window(%__MODULE__{} = state, id) do
    case Map.fetch(state.review_windows, id) do
      {:ok, {generation, cache}} ->
        reviews =
          Map.put(state.review_windows, id, {generation, WindowCache.mark_reset_pending(cache)})

        %{state | review_windows: reviews}

      :error ->
        state
    end
  end

  @spec retain_review_windows(review_windows(), %{
          optional(Window.id()) => MingaEditor.RenderPipeline.WindowIntent.t()
        }) :: review_windows()
  defp retain_review_windows(existing, windows) do
    Enum.reduce(windows, %{}, fn
      {id, %{content: {:agent_review, :semantic}, accessibility_generation: generation}}, acc ->
        cache = retain_review_cache(Map.get(existing, id), generation)
        Map.put(acc, id, {generation, cache})

      {_id, _other}, acc ->
        acc
    end)
  end

  @spec retain_review_cache({pos_integer(), WindowCache.t()} | nil, pos_integer()) ::
          WindowCache.t()
  defp retain_review_cache({generation, cache}, generation), do: cache
  defp retain_review_cache(_previous, _generation), do: WindowCache.reset()

  @spec drop_buffer_down(t(), reference(), pid()) :: {t(), boolean()}
  def drop_buffer_down(%__MODULE__{} = state, ref, buffer)
      when is_reference(ref) and is_pid(buffer) do
    {observed_buffers, matched?} = ObservedBuffers.drop_down(state.observed_buffers, ref, buffer)

    if matched? do
      windows =
        Map.reject(state.resident_windows, fn {_id, resident} -> resident.buffer == buffer end)

      {%{
         state
         | resident_windows: windows,
           observed_buffers: observed_buffers,
           text_presentations: TextPresentations.drop_buffer(state.text_presentations, buffer),
           highlight_cache: HighlightCache.drop_buffer(state.highlight_cache, buffer),
           edit_histories: Map.delete(state.edit_histories, buffer)
       }, true}
    else
      {state, false}
    end
  end

  @spec reset_frontend(t(), non_neg_integer(), ResidentWindowState.hydration_reason()) :: t()
  def reset_frontend(%__MODULE__{} = state, recovery_generation, reason \\ :reset_required)
      when is_integer(recovery_generation) and recovery_generation >= 0 do
    residents =
      Map.new(state.resident_windows, fn {id, resident} ->
        hydrated =
          ResidentWindowState.require_hydration(
            resident,
            reason,
            resident.last_version || 0,
            resident.line_count,
            resident.change_sequence
          )

        {id, hydrated}
      end)

    %{
      state
      | caches: Caches.reset_frontend_state(state.caches, recovery_generation),
        font_registry: FontRegistry.require_reregistration(state.font_registry),
        message_store: reset_message_cursor(state.message_store),
        resident_windows: residents,
        review_windows:
          Map.new(state.review_windows, fn {id, {generation, cache}} ->
            {id, {generation, WindowCache.mark_reset_pending(cache)}}
          end)
    }
  end

  @doc "Resets frontend state after the transport connection itself was abandoned."
  @spec reset_connection(t(), non_neg_integer(), ResidentWindowState.hydration_reason()) :: t()
  def reset_connection(%__MODULE__{} = state, recovery_generation, reason \\ :reset_required) do
    state = reset_frontend(state, recovery_generation, reason)
    %{state | text_presentations: TextPresentations.reset(state.text_presentations)}
  end

  @doc "Retains immutable text presentations from one acknowledged frontend frame."
  @spec acknowledge_text_presentations(t(), Input.t()) :: t()
  def acknowledge_text_presentations(%__MODULE__{} = state, %Input{} = output) do
    %{
      state
      | text_presentations: TextPresentations.acknowledge_output(state.text_presentations, output)
    }
  end

  @doc "Publishes current scroll geometry only for locally completed frames."
  @spec commit_local_scroll_geometry(t(), Input.t()) :: t()
  def commit_local_scroll_geometry(%__MODULE__{require_ack?: true} = state, %Input{}), do: state

  def commit_local_scroll_geometry(%__MODULE__{} = state, %Input{} = output) do
    %{
      state
      | text_presentations:
          TextPresentations.commit_local_output(state.text_presentations, output)
    }
  end

  @doc "Applies an ordered frontend visibility lifecycle transition."
  @spec text_presentation_state(t(), Window.id(), non_neg_integer(), :active | :discarded) ::
          {:ok, t()} | {:error, :unknown, t()}
  def text_presentation_state(%__MODULE__{} = state, window_id, presentation_id, :active) do
    case TextPresentations.activate(state.text_presentations, window_id, presentation_id) do
      {:ok, presentations} -> {:ok, %{state | text_presentations: presentations}}
      {:error, :unknown} -> {:error, :unknown, state}
    end
  end

  def text_presentation_state(%__MODULE__{} = state, window_id, presentation_id, :discarded) do
    presentations =
      TextPresentations.discard(state.text_presentations, window_id, presentation_id)

    {:ok, %{state | text_presentations: presentations}}
  end

  defp advance_successor(state, nil), do: {:idle, state}
  defp advance_successor(state, %FrameAttempt{} = successor), do: {:schedule, state, successor}

  defp advertised_dimension?(
         %Intent{frame: %{capabilities: %Capabilities{resource_policy: policy}}},
         dimension
       ),
       do: ResourcePolicy.advertised?(policy, dimension)

  defp advertised_dimension?(%Intent{}, _dimension), do: false

  defp reset_message_cursor(%MessageStore{} = store), do: MessageStore.reset_sent_cursor(store)
  defp reset_message_cursor(nil), do: nil
end
