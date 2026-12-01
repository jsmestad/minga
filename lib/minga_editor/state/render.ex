defmodule MingaEditor.State.Render do
  @moduledoc """
  Editor-owned render orchestration state.

  This value owns the renderer connection, render correlation, semantic message
  store, and layout observations committed from one editor revision. Renderer
  process caches remain owned by `MingaEditor.Renderer.Server`.

  `transcript` is the Editor-to-Renderer transcript base for the connected
  renderer generation: the revision and projection last submitted to it. It is
  not a frontend acknowledgement and not a Session cursor. Rejected or
  superseded frames do not acknowledge it; the renderer admits every submission
  in mailbox order, so the next update is always relative to the last one sent.
  """

  alias MingaEditor.FocusTree
  alias MingaEditor.Layout
  alias MingaEditor.State.RenderCorrelation
  alias MingaEditor.Renderer.Submission
  alias MingaEditor.Renderer.TranscriptUpdate
  alias MingaEditor.Renderer.TextInteractionIndex.Reader
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.UI.Panel.MessageStore

  @type t :: %__MODULE__{
          renderer: pid() | nil,
          transcript: TranscriptUpdate.base(),
          peek_transcript: TranscriptUpdate.base(),
          text_interaction_reader: Reader.t() | nil,
          submitted_highlights: Submission.revisions() | nil,
          submitted_semantic_tokens: Submission.revisions(),
          render_correlation: term(),
          message_store: MessageStore.t(),
          layout: Layout.t() | nil,
          focus_tree: FocusTree.t() | nil,
          last_cursor_line: non_neg_integer() | nil
        }

  defstruct renderer: nil,
            transcript: {:unseeded, 0},
            peek_transcript: {:unseeded, 0},
            text_interaction_reader: nil,
            submitted_highlights: nil,
            submitted_semantic_tokens: %{},
            render_correlation: RenderCorrelation.new(),
            message_store: %MessageStore{},
            layout: nil,
            focus_tree: nil,
            last_cursor_line: nil

  @doc "Creates render state with a fresh semantic message store."
  @spec new() :: t()
  def new, do: %__MODULE__{message_store: MessageStore.new()}

  @doc "Records the renderer process currently serving this editor."
  @spec connect_renderer(t(), pid() | nil) :: t()
  def connect_renderer(
        %__MODULE__{renderer: renderer, text_interaction_reader: nil} = render,
        renderer
      ),
      do: render

  def connect_renderer(%__MODULE__{} = render, renderer)
      when is_pid(renderer) or is_nil(renderer),
      do: %{
        render
        | renderer: renderer,
          transcript: TranscriptUpdate.unseeded(render.transcript),
          peek_transcript: TranscriptUpdate.unseeded(render.peek_transcript),
          text_interaction_reader: nil,
          submitted_highlights: nil,
          submitted_semantic_tokens: %{}
      }

  @doc "Atomically records one renderer generation and its interaction reader."
  @spec connect_renderer(t(), pid() | nil, Reader.t() | nil) :: t()
  def connect_renderer(
        %__MODULE__{renderer: renderer, text_interaction_reader: reader} = render,
        renderer,
        reader
      ),
      do: render

  def connect_renderer(%__MODULE__{} = render, renderer, reader)
      when (is_pid(renderer) and is_struct(reader, Reader)) or
             (is_nil(renderer) and is_nil(reader)),
      do: %{
        render
        | renderer: renderer,
          transcript: TranscriptUpdate.unseeded(render.transcript),
          peek_transcript: TranscriptUpdate.unseeded(render.peek_transcript),
          text_interaction_reader: reader,
          submitted_highlights: nil,
          submitted_semantic_tokens: %{}
      }

  @doc "Sends the next submission as a transcript seed after the named renderer lost its base."
  @spec require_transcript_seed(t(), pid()) :: t()
  def require_transcript_seed(%__MODULE__{renderer: renderer} = render, renderer)
      when is_pid(renderer),
      do: %{
        render
        | transcript: TranscriptUpdate.unseeded(render.transcript),
          peek_transcript: TranscriptUpdate.unseeded(render.peek_transcript)
      }

  def require_transcript_seed(%__MODULE__{} = render, _other_renderer), do: render

  @doc "Packs one frame and remembers source revisions sent to the connected renderer."
  @spec prepare_submission(t(), Intent.t(), Submission.revisions()) :: {t(), Submission.t()}
  def prepare_submission(%__MODULE__{} = render, %Intent{} = intent, semantic_revisions) do
    {transcript, update} = TranscriptUpdate.advance_base(render.transcript, intent)

    {peek, peek_update} = TranscriptUpdate.advance_peek_base(render.peek_transcript, intent)

    submission =
      case render.submitted_highlights do
        nil ->
          Submission.full(intent, update)

        previous ->
          Submission.delta(
            intent,
            previous,
            render.submitted_semantic_tokens,
            semantic_revisions,
            update
          )
      end

    {%{
       render
       | transcript: transcript,
         peek_transcript: peek,
         submitted_highlights: intent.frame.highlighting.revisions,
         submitted_semantic_tokens: semantic_revisions
     }, Submission.with_peek_transcript(submission, peek_update)}
  end

  @doc "Commits correlation state produced by a render scheduling transition."
  @spec accept_correlation(t(), RenderCorrelation.t()) :: t()
  def accept_correlation(%__MODULE__{} = render, correlation),
    do: %{render | render_correlation: correlation}

  @doc "Appends a structured editor log message to the per-editor message store."
  @spec append_message(
          t(),
          String.t(),
          MessageStore.level(),
          MessageStore.subsystem(),
          String.t() | nil,
          DateTime.t() | nil
        ) :: t()
  def append_message(
        %__MODULE__{} = render,
        text,
        level,
        subsystem,
        source \\ nil,
        occurred_at \\ nil
      ) do
    message_store =
      MessageStore.append(render.message_store, text, level, subsystem, source, occurred_at)

    %{render | message_store: message_store}
  end

  @doc "Assigns a stream instance before an empty store is offered to a frontend."
  @spec ensure_message_stream(t()) :: t()
  def ensure_message_stream(%__MODULE__{} = render),
    do: %{render | message_store: MessageStore.ensure_stream_instance(render.message_store)}

  @doc "Stages a layout while its focus tree is derived from the full editor state."
  @spec stage_layout(t(), Layout.t()) :: t()
  def stage_layout(%__MODULE__{} = render, %Layout{} = layout),
    do: %{render | layout: layout, focus_tree: nil}

  @doc "Commits layout and focus observations derived from the same editor revision."
  @spec cache_layout(t(), Layout.t() | nil, FocusTree.t() | nil) :: t()
  def cache_layout(%__MODULE__{} = render, layout, focus_tree)
      when (is_struct(layout, Layout) or is_nil(layout)) and
             (is_struct(focus_tree, FocusTree.Node) or is_nil(focus_tree)),
      do: %{render | layout: layout, focus_tree: focus_tree}

  @doc "Invalidates layout observations after a shell transition."
  @spec invalidate_layout(t()) :: t()
  def invalidate_layout(%__MODULE__{} = render), do: %{render | layout: nil, focus_tree: nil}

  @doc "Remembers the last cursor line included in frontend presentation."
  @spec observe_cursor_line(t(), non_neg_integer() | nil) :: t()
  def observe_cursor_line(%__MODULE__{} = render, line)
      when is_nil(line) or (is_integer(line) and line >= 0),
      do: %{render | last_cursor_line: line}
end
