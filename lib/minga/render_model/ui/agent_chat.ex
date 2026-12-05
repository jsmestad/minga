defmodule Minga.RenderModel.UI.AgentChat do
  @moduledoc """
  Semantic agent chat model.

  Describes the agent conversation view: visibility, runtime status, the active
  model name and thinking level, the prompt buffer plus its cell-grid metadata
  (cursor, vim mode, line counts), an optional prompt completion popup, and the resident conversation messages with their stable BEAM-assigned IDs.
  Agent Help has its own semantic model and transport, so it remains available while chat is hidden.
  This is pure data with domain fields and **core types only**. It does not
  reference any product module; the editor builder pre-resolves every agent
  struct into the core views defined here before putting them on the model. The
  GUI adapters split the model across two commands:
  `Minga.Frontend.Adapter.GUI.AgentChatEncoder` owns `gui_agent_chat` (`0x78`)
  chrome encoding and chrome fingerprinting,
  `Minga.Frontend.Adapter.GUI.AgentTranscriptEncoder` owns
  `gui_agent_transcript` (`0x86`) resident framing, and
  `Minga.Frontend.Adapter.GUI.AgentChatMessageCodec` owns each transcript
  message body. A hidden panel is just `%AgentChat{visible?: false}`; the chrome
  encoder derives its change-detection fingerprint with `:erlang.phash2/1`, so
  no sentinel is needed.

  ## Messages

  `resident_messages` is a list of `{id, body}` tuples where `id` is a stable
  uint32 the GUI uses as a persistent identity. `body` is one of the resolved
  core message forms produced by the editor builder:

    * `{:user, text}` / `{:user, text, attachments}`
    * `{:assistant, text}`
    * `{:styled_assistant, styled_lines}`
    * `{:assistant_markdown, markdown_blocks}`
    * `{:thinking, text, collapsed?}`
    * `{:tool_call, %AgentChat.ToolCallView{}}`
    * `{:styled_tool_call, %AgentChat.ToolCallView{}, styled_lines}`
    * `{:approval_tool_call, %AgentChat.ApprovalView{}}`
    * `{:system, text, level}`
    * `{:usage, %AgentChat.Usage{}}`

  Bare body tuples (without an `id` wrapper) are also accepted and encode with
  ID `0`, matching the historical wire behaviour.

  ## Composer hints

  `composer_hints` are the keys the focused composer answers to, in the order the composer's border shows them. The editor builder takes them from `Minga.Keymap.Scope.Agent.composer_key_hints/2`, so they always name a bound key; frontends render them exactly as sent and show them only while the composer has focus.

  ## Lifecycle notice

  A chat without a live conversation shows a notice. `lifecycle_headline` names what happened to the tab and `draft_note` tells the user the draft survives and which key starts a new session. Both are authored by the editor builder; frontends render them exactly as sent, and an empty `draft_note` means no note line. Neither is sent for a live conversation.

  ## Resident transcript

  `resident_messages` rides the dedicated `gui_agent_transcript` (0x86) stream
  so the frontend can scroll from local data (#2654). The editor builder applies
  `:agent_transcript_resident_max_bytes` as a contiguous most-recent suffix and
  sets `resident_truncated?` when it omits older complete messages. The adapter
  serializes that already-selected model exactly. `transcript_epoch` is an opaque change token that flips on structural change
  (session switch, display-start/compaction), driving the resident stream's
  full-replace-vs-append decision. Both default empty/zero so hidden or
  non-transcript surfaces produce no resident frame.
  """

  alias __MODULE__.ApprovalView
  alias __MODULE__.MarkdownBlock
  alias __MODULE__.PromptCompletion
  alias __MODULE__.StartRemedy
  alias __MODULE__.ToolCallView
  alias __MODULE__.Usage

  @typedoc "A styled text run: {text, fg_rgb, bg_rgb, flags} or with a trailing url."
  @type styled_run ::
          {String.t(), non_neg_integer(), non_neg_integer(), non_neg_integer()}
          | {String.t(), non_neg_integer(), non_neg_integer(), non_neg_integer(), String.t()}

  @typedoc "A line of styled runs."
  @type styled_line :: [styled_run()]

  @typedoc "A conversation message body."
  @type message_body ::
          {:user, String.t()}
          | {:user, String.t(), term()}
          | {:assistant, String.t()}
          | {:styled_assistant, [styled_line()]}
          | {:assistant_markdown, [MarkdownBlock.t()]}
          | {:thinking, String.t(), boolean()}
          | {:tool_call, ToolCallView.t()}
          | {:styled_tool_call, ToolCallView.t(), [styled_line()]}
          | {:approval_tool_call, ApprovalView.t()}
          | {:system, String.t(), atom()}
          | {:usage, Usage.t()}

  @typedoc "One composer key hint: the keys as shown (`⌥↩`, `SPC a s`) and what they do."
  @type composer_hint :: {keys :: String.t(), action :: String.t()}

  @typedoc "A message with its stable GUI identity, or a bare body that encodes with ID 0."
  @type message :: {pos_integer(), message_body()} | message_body()

  @typedoc """
  Availability of the Agent pane, independent of turn execution.

  A failed pane carries one plain sentence about the cause and the action that can fix it, or nil when no action applies.
  """
  @type lifecycle ::
          :conversation
          | :starting
          | {:failed, String.t(), StartRemedy.t() | nil}
          | :unavailable

  @type t :: %__MODULE__{
          visible?: boolean(),
          title: String.t() | nil,
          lifecycle: lifecycle(),
          lifecycle_headline: String.t(),
          draft_note: String.t(),
          status: atom(),
          # Chrome fields are typed `| nil` defensively: defstruct defaults are non-nil
          # and the builder always populates them, but the encoder retains `|| default`
          # fallbacks for directly-constructed structs (tests do this), so the types
          # reflect what the encoder actually tolerates rather than builder guarantees.
          model_name: String.t() | nil,
          thinking_level: String.t() | nil,
          prompt: String.t() | nil,
          prompt_line_count: non_neg_integer() | nil,
          prompt_cursor_line: non_neg_integer() | nil,
          prompt_cursor_col: non_neg_integer() | nil,
          prompt_vim_mode: atom() | nil,
          prompt_visible_rows: non_neg_integer() | nil,
          prompt_presentation: pos_integer() | nil,
          draft_attachment_count: non_neg_integer(),
          draft_attachment_offer: pos_integer() | nil,
          pending_question: {pos_integer(), String.t()} | nil,
          stop_target: {String.t(), String.t()} | nil,
          continue_target: {String.t(), String.t()} | nil,
          queue_target: {String.t(), String.t(), pos_integer()} | nil,
          prompt_completion: PromptCompletion.t() | nil,
          input_focused: boolean(),
          composer_hints: [composer_hint()],
          resident_messages: [message()],
          resident_truncated?: boolean(),
          transcript_epoch: non_neg_integer()
        }

  defstruct visible?: false,
            title: nil,
            lifecycle: :conversation,
            lifecycle_headline: "",
            draft_note: "",
            status: :idle,
            model_name: "",
            thinking_level: "",
            prompt: "",
            draft_attachment_count: 0,
            draft_attachment_offer: nil,
            queue_target: nil,
            pending_question: nil,
            stop_target: nil,
            continue_target: nil,
            prompt_line_count: 1,
            prompt_cursor_line: 0,
            prompt_cursor_col: 0,
            prompt_vim_mode: nil,
            prompt_visible_rows: 1,
            prompt_presentation: nil,
            prompt_completion: nil,
            input_focused: false,
            composer_hints: [],
            resident_messages: [],
            resident_truncated?: false,
            transcript_epoch: 0

  @doc "Selects a contiguous newest resident suffix without shortening any message."
  @spec resident_suffix([message()], pos_integer(), (message() -> pos_integer())) ::
          {[message()], boolean()}
  def resident_suffix(messages, max_bytes, entry_size)
      when is_list(messages) and is_function(entry_size, 1) do
    select_resident_suffix(Enum.reverse(messages), max_bytes, entry_size, [], 0)
  end

  @spec select_resident_suffix(
          [message()],
          pos_integer(),
          (message() -> pos_integer()),
          [message()],
          non_neg_integer()
        ) :: {[message()], boolean()}
  defp select_resident_suffix([], _max_bytes, _entry_size, selected, _selected_bytes),
    do: {selected, false}

  defp select_resident_suffix([newest | older], max_bytes, entry_size, [], _selected_bytes) do
    select_resident_suffix(older, max_bytes, entry_size, [newest], entry_size.(newest))
  end

  defp select_resident_suffix([message | older], max_bytes, entry_size, selected, selected_bytes) do
    message_bytes = entry_size.(message)

    select_resident_suffix_if_fits(
      message,
      older,
      max_bytes,
      entry_size,
      selected,
      selected_bytes,
      message_bytes
    )
  end

  @spec select_resident_suffix_if_fits(
          message(),
          [message()],
          pos_integer(),
          (message() -> pos_integer()),
          [message()],
          non_neg_integer(),
          pos_integer()
        ) :: {[message()], boolean()}
  defp select_resident_suffix_if_fits(
         message,
         older,
         max_bytes,
         entry_size,
         selected,
         selected_bytes,
         message_bytes
       )
       when selected_bytes + message_bytes <= max_bytes do
    select_resident_suffix(
      older,
      max_bytes,
      entry_size,
      [message | selected],
      selected_bytes + message_bytes
    )
  end

  defp select_resident_suffix_if_fits(
         _message,
         _older,
         _max_bytes,
         _entry_size,
         selected,
         _selected_bytes,
         _message_bytes
       ),
       do: {selected, true}

  defmodule PromptCompletion do
    @moduledoc """
    Prompt completion popup state for @-mention or /slash completion.

    `candidates` are either `{name, description}` tuples or bare name strings.
    """

    @type candidate :: {String.t(), String.t()} | String.t()

    @type t :: %__MODULE__{
            type: :mention | :slash,
            candidates: [candidate()],
            selected: non_neg_integer(),
            # nil-tolerated by the GUI encoder's `anchor_line || 0` fallback.
            anchor_line: non_neg_integer() | nil,
            anchor_col: non_neg_integer() | nil
          }

    defstruct type: :mention,
              candidates: [],
              selected: 0,
              anchor_line: 0,
              anchor_col: 0
  end

  defmodule ToolCallView do
    @moduledoc """
    Pre-resolved core view of a tool call message.

    The editor builder converts the agent's tool-call struct into this core view
    so the GUI encoder never touches the agent struct: `summary` is already the
    resolved one-line summary string, `status` is a core atom
    (`:running | :complete | :error | :denied | :cancelled | :approval_expired`), and `auto_approved_scope` is a core atom
    (`:session | :turn | nil`).

    `step` is the one sentence the conversation shows for the call and `state` the shared state it is drawn in, both from `Minga.RenderModel.UI.AgentChat.ToolStep`, so no frontend maps a status to words.
    """

    @typedoc "Resolved tool-call outcome, including an explicitly expired approval."
    @type status :: :running | :complete | :error | :denied | :cancelled | :approval_expired

    @typedoc "Resolved scope that auto-approved this tool call."
    @type auto_approved_scope :: :session | :turn | nil

    @typedoc "Resolved preview kind for inline tool-call previews."
    @type preview_kind :: :diff | :command | :target | :args

    @type t :: %__MODULE__{
            name: String.t(),
            summary: String.t(),
            result: String.t(),
            status: status(),
            is_error: boolean(),
            collapsed: boolean(),
            duration_ms: non_neg_integer() | nil,
            auto_approved_scope: auto_approved_scope(),
            preview_kind: preview_kind(),
            preview_lines: [String.t()],
            retained_output_offer: <<_::128>> | nil,
            source_link: {offer :: <<_::128>>, label :: String.t()} | nil,
            folder_recovery: {offer :: <<_::128>>, label :: String.t(), hint :: String.t()} | nil,
            step: String.t(),
            state: Minga.RenderModel.UI.AgentChat.ToolStep.state()
          }

    defstruct name: "",
              step: "",
              state: :working,
              summary: "",
              result: "",
              status: :running,
              is_error: false,
              collapsed: true,
              duration_ms: nil,
              auto_approved_scope: nil,
              preview_kind: :args,
              preview_lines: [],
              folder_recovery: nil,
              source_link: nil,
              retained_output_offer: nil
  end

  defmodule ApprovalView do
    @moduledoc """
    Pre-resolved core view of an inline approval tool call card.

    The editor builder runs the agent's approval-preview builder (or reads a
    supplied preview), then stores the already-built `preview_kind`
    (`:diff | :command | :target | :args`) and `preview_lines` here. The GUI
    encoder serializes these resolved fields without touching any agent struct.

    `summary` is the card's headline: the question it asks, in the decision's own words ("Write notes.txt?", "Run `mix test`?"), from `Minga.RenderModel.UI.AgentChat.ToolStep.question/2`. Frontends draw it as the card's title and never show `name`, the tool's raw name, to the user.
    """

    @typedoc "Resolved preview kind for an approval card."
    @type preview_kind :: :diff | :command | :target | :args

    @type t :: %__MODULE__{
            name: String.t(),
            tool_call_id: String.t(),
            session_id: String.t(),
            request_id: String.t(),
            summary: String.t(),
            preview_kind: preview_kind(),
            preview_lines: [String.t()]
          }

    @enforce_keys [:tool_call_id, :session_id, :request_id]
    defstruct name: "",
              tool_call_id: "",
              session_id: nil,
              request_id: nil,
              summary: "",
              preview_kind: :args,
              preview_lines: []
  end

  defmodule Usage do
    @moduledoc """
    Pre-resolved core view of a turn-usage message.

    The editor builder copies the numeric fields out of the agent's turn-usage
    struct into this core view so the GUI encoder serializes plain numbers.
    """

    @type t :: %__MODULE__{
            input: non_neg_integer(),
            output: non_neg_integer(),
            cache_read: non_neg_integer(),
            cache_write: non_neg_integer(),
            cost: float()
          }

    defstruct input: 0,
              output: 0,
              cache_read: 0,
              cache_write: 0,
              cost: 0.0
  end
end
