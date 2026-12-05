defmodule Minga.Test.Storyboard.Model do
  @moduledoc """
  One committed semantic frame, with the facts the storyboard checks read from it.

  `from_ui/1` is pure: it takes the `Minga.RenderModel.UI` that the render pipeline hands both frontends and derives the modeline segment order, the open transient surfaces, the focus owner, which-key entries and the echo line. Nothing here reads pixels or cells, so classification compares semantic models only.

  The raw `ui` stays on the struct for checks that need a field the summary does not carry.

  `window` holds the focused buffer window's cursor and committed viewport when the session renders (`observe_window/2`); navigation checks read it. A session without rendering has no committed viewport, so it is `nil` there.
  """

  alias Minga.RenderModel.UI
  alias Minga.RenderModel.UI.StatusBar.Segment

  @typedoc "A surface that is open in the frame, by its semantic name."
  @type surface ::
          :which_key
          | :picker
          | :act_menu
          | :minibuffer
          | :completion
          | :signature_help
          | :hover_popup
          | :float_popup
          | :file_tree
          | :git_status
          | :agent_chat
          | :agent_queue
          | :subagent_peek
          | :empty_state
          | :edit_timeline
          | :tasks_drawer
          | :diagnostics_drawer
          | :quickfix_drawer
          | :output_drawer
          | :task_review
          | :observatory
          | :extension_overlay

  @typedoc "One which-key entry: its key, label, kind, section, and live count with the colour role it draws in."
  @type which_key_entry :: %{
          key: String.t(),
          label: String.t(),
          kind: :command | :group,
          section: String.t(),
          count: String.t(),
          count_tone: Minga.RenderModel.UI.WhichKey.tone()
        }

  @typedoc "The which-key panel, when open."
  @type which_key :: %{prefix: String.t(), entries: [which_key_entry()]}

  @typedoc "Who owns the keyboard in this frame."
  @type focus :: %{surface: atom(), responder: atom(), window_id: pos_integer()}

  @typedoc """
  The conversation as the frontends draw it: each message's speaker in order (`:you` or `:minga`; a tool step is `{:step, state, sentence}`; a notice from Minga is `{:notice, level, text}`), and the composer's key hints.
  """
  @type conversation :: %{
          blocks: [
            :you
            | :minga
            | {:step, atom(), String.t()}
            | {:folder_recovery, String.t(), String.t(), String.t()}
            | {:source_link, String.t(), String.t()}
            | {:notice, atom(), String.t()}
            | atom()
          ],
          hints: [{String.t(), String.t()}],
          status: atom()
        }

  @typedoc """
  The focused buffer window as the last committed frame shows it.

  `cursor` is the buffer cursor as a 0-indexed `{line, byte_col}`. `top` is the first line the viewport shows and `row_offset` the wrapped row of that line it starts at; `left` is the first display column. `rows` is the number of rows the window shows and `text_cols` the columns its text area has. `lines` is the buffer's line count. `shown` lists the buffer lines of the rows a frontend paints, top to bottom (a closed fold shows its first line only), and `last_line_shown?` is true when the bottom of the buffer is among them.
  """
  @type window :: %{
          cursor: {non_neg_integer(), non_neg_integer()},
          top: non_neg_integer(),
          row_offset: non_neg_integer(),
          left: non_neg_integer(),
          rows: pos_integer(),
          text_cols: pos_integer(),
          lines: pos_integer(),
          shown: [non_neg_integer()],
          last_line_shown?: boolean()
        }

  @type t :: %__MODULE__{
          ui: UI.t(),
          conversation: conversation() | nil,
          theme: MingaEditor.UI.Theme.t() | nil,
          mode: atom(),
          pending_keys: String.t(),
          modeline: [atom()],
          surfaces: [surface()],
          which_key: which_key() | nil,
          focus: focus() | nil,
          echo: String.t() | nil,
          picker_title: String.t() | nil,
          minibuffer_prompt: String.t() | nil,
          help_text: String.t() | nil,
          review_text: String.t() | nil,
          window: window() | nil
        }

  @enforce_keys [:ui]
  defstruct [
    :ui,
    :theme,
    :conversation,
    :which_key,
    :focus,
    :echo,
    :picker_title,
    :help_text,
    :review_text,
    :minibuffer_prompt,
    :window,
    mode: :normal,
    pending_keys: "",
    modeline: [],
    surfaces: []
  ]

  @transient [
    :which_key,
    :picker,
    :act_menu,
    :minibuffer,
    :completion,
    :signature_help,
    :hover_popup,
    :float_popup,
    :extension_overlay,
    :tasks_drawer,
    :diagnostics_drawer,
    :quickfix_drawer,
    :output_drawer
  ]

  @doc """
  Derives the storyboard summary from one semantic UI model.

  `theme` is the editor theme the frame was built with; checks use it to resolve design-token colour roles (`MingaEditor.UI.Theme.role_color/2`).
  """
  @spec from_ui(UI.t(), MingaEditor.UI.Theme.t() | nil) :: t()
  def from_ui(%UI{} = ui, theme \\ nil) do
    data = status_data(ui)

    %__MODULE__{
      ui: ui,
      theme: theme,
      mode: if(data, do: data.mode, else: :normal),
      pending_keys: if(data, do: data.pending_keys || "", else: ""),
      modeline: modeline_order(data),
      surfaces: open_surfaces(ui),
      which_key: which_key(ui.which_key),
      focus: focus(ui.focus_owner),
      echo: data && data.message,
      picker_title: visible_field(ui.picker, :title),
      minibuffer_prompt: visible_field(ui.minibuffer, :prompt),
      conversation: conversation(ui.agent_chat)
    }
  end

  @spec conversation(term()) :: conversation() | nil
  defp conversation(%{visible?: true} = chat) do
    %{
      blocks: Enum.map(chat.resident_messages, &block/1),
      hints: chat.composer_hints,
      status: chat.status
    }
  end

  defp conversation(_chat), do: nil

  @spec block(term()) ::
          :you
          | :minga
          | {:step, atom(), String.t()}
          | {:folder_recovery, String.t(), String.t(), String.t()}
          | {:source_link, String.t(), String.t()}
          | {:notice, atom(), String.t()}
          | atom()
  defp block({id, body}) when is_integer(id), do: block(body)
  defp block({:user, _text}), do: :you
  defp block({:user, _text, _attachments}), do: :you

  defp block({kind, _body}) when kind in [:assistant, :styled_assistant, :assistant_markdown],
    do: :minga

  defp block({:tool_call, %{folder_recovery: {_offer, label, hint}, step: step}}),
    do: {:folder_recovery, step, label, hint}

  defp block({:tool_call, %{source_link: {_offer, label}, step: step}}),
    do: {:source_link, step, label}

  defp block({:styled_tool_call, %{source_link: {_offer, label}, step: step}, _lines}),
    do: {:source_link, step, label}

  defp block({:tool_call, view}), do: {:step, view.state, view.step}
  defp block({:styled_tool_call, view, _lines}), do: {:step, view.state, view.step}
  defp block({:system, text, level}), do: {:notice, level, text}
  defp block(body) when is_tuple(body), do: elem(body, 0)

  @doc "Transient surfaces: the ones that exist to be acted on and closed."
  @spec transient_surfaces() :: [surface()]
  def transient_surfaces, do: @transient

  @doc "True when the surface is open in this frame."
  @spec open?(t(), surface()) :: boolean()
  def open?(%__MODULE__{surfaces: surfaces}, surface), do: surface in surfaces

  @doc "True when the echo line shows a notice that names next steps, such as an empty answer from code actions."
  @spec notice_with_next_steps?(t()) :: boolean()
  def notice_with_next_steps?(%__MODULE__{
        ui: %UI{status_bar: %{data: %{message_actions: [_ | _]}}}
      }),
      do: true

  def notice_with_next_steps?(%__MODULE__{}), do: false

  @spec observe_review(t(), String.t() | nil) :: t()
  def observe_review(%__MODULE__{} = model, nil), do: model

  def observe_review(%__MODULE__{} = model, text) when is_binary(text),
    do: %{model | review_text: text, surfaces: [:task_review | model.surfaces]}

  @doc "Keeps the text of the focused generated Help page for scenario identification."
  @spec observe_help(t(), String.t() | nil) :: t()
  def observe_help(%__MODULE__{} = model, text), do: %{model | help_text: text}

  @doc "Adds the focused buffer window's cursor and committed viewport, or `nil` when there is none to observe."
  @spec observe_window(t(), window() | nil) :: t()
  def observe_window(%__MODULE__{} = model, window), do: %{model | window: window}

  @doc "The title of the empty state an open picker shows instead of results, or `nil`."
  @spec picker_empty_title(t()) :: String.t() | nil
  def picker_empty_title(%__MODULE__{ui: %UI{picker: %{visible?: true, empty: %{title: title}}}}),
    do: title

  def picker_empty_title(%__MODULE__{}), do: nil

  @doc "True when an open picker titled like `title` shows an empty state titled like `empty`."
  @spec empty_picker?(t(), Regex.t(), Regex.t()) :: boolean()
  def empty_picker?(%__MODULE__{} = model, title, empty) do
    empty_title = picker_empty_title(model)
    is_binary(empty_title) and model.picker_title =~ title and empty_title =~ empty
  end

  @doc """
  True when any transient surface is open.

  The quickfix drawer stays on screen after `↩` jumps to an item, with the keyboard back in the file. The design calls that state plain editing (`search.quickfix` exits to `edit.plain`), so only a drawer that has the keyboard counts as open here.
  """
  @spec transient_open?(t()) :: boolean()
  def transient_open?(%__MODULE__{surfaces: surfaces} = model),
    do: Enum.any?(surfaces, &(&1 in @transient and not resting?(model, &1)))

  @spec resting?(t(), surface()) :: boolean()
  defp resting?(%__MODULE__{ui: %{quickfix_drawer: %{focused?: false}}}, :quickfix_drawer),
    do: true

  defp resting?(%__MODULE__{}, _surface), do: false

  @doc "True when a key sequence (leader or prefix) is still pending."
  @spec key_pending?(t()) :: boolean()
  def key_pending?(%__MODULE__{pending_keys: keys}), do: String.trim(keys) != ""

  @doc "A short, stable description of the frame for reports of unclassified states."
  @spec signature(t()) :: String.t()
  def signature(%__MODULE__{} = model) do
    parts =
      [
        "mode=#{model.mode}",
        "focus=#{model.focus && model.focus.surface}",
        "open=#{Enum.join(model.surfaces, "+")}",
        model.which_key && "which_key=#{model.which_key.prefix}",
        model.picker_title && "picker=#{model.picker_title}",
        model.minibuffer_prompt && "prompt=#{model.minibuffer_prompt}",
        key_pending?(model) && "pending=#{String.trim(model.pending_keys)}"
      ]

    parts |> Enum.filter(&is_binary/1) |> Enum.join(" ")
  end

  @spec status_data(UI.t() | nil) :: Minga.RenderModel.UI.StatusBar.Data.t() | nil
  defp status_data(%UI{status_bar: %{data: data}}), do: data
  defp status_data(%UI{}), do: nil
  defp status_data(nil), do: nil

  @doc "The modeline segments, left to right, as the BEAM sends them."
  @spec modeline_segments(t()) :: [Segment.t()]
  def modeline_segments(%__MODULE__{ui: ui}) do
    case status_data(ui) do
      %{modeline_segments: %{left: left, right: right}} -> left ++ right
      _ -> []
    end
  end

  @spec modeline_order(Minga.RenderModel.UI.StatusBar.Data.t() | nil) :: [atom()]
  defp modeline_order(%{modeline_segments: %{left: left, right: right}}) do
    (left ++ right)
    |> Enum.map(& &1.id)
    |> Enum.dedup()
  end

  defp modeline_order(_data), do: []

  @spec open_surfaces(UI.t()) :: [surface()]
  defp open_surfaces(%UI{} = ui) do
    [
      which_key: match?(%{visible: true}, ui.which_key),
      picker: visible?(ui.picker),
      act_menu: match?(%Minga.RenderModel.UI.ActMenu{}, ui.act_menu),
      minibuffer: visible?(ui.minibuffer),
      completion: visible?(ui.completion),
      signature_help: visible?(ui.signature_help),
      hover_popup: visible?(ui.hover_popup),
      float_popup: visible?(ui.float_popup),
      file_tree: match?(%{status: status} when status != :hidden, ui.file_tree),
      git_status: match?(%{panel_id: id} when id != 0, ui.git_status),
      agent_chat: visible?(ui.agent_chat),
      agent_queue: visible?(ui.agent_queue),
      subagent_peek: match?(%{pane: pane} when not is_nil(pane), ui.subagent_peek),
      empty_state: visible?(ui.empty_state),
      edit_timeline: visible?(ui.edit_timeline),
      tasks_drawer: visible?(ui.tasks_drawer),
      diagnostics_drawer: match?(%{offer: offer} when offer > 0, ui.diagnostics_drawer),
      quickfix_drawer: match?(%{offer: offer} when offer > 0, ui.quickfix_drawer),
      output_drawer: match?(%{offer: offer} when offer > 0, ui.output_drawer),
      observatory: visible?(ui.observatory),
      extension_overlay: visible?(ui.extension_overlay)
    ]
    |> Enum.filter(fn {_surface, open?} -> open? end)
    |> Enum.map(fn {surface, _open?} -> surface end)
  end

  @spec visible?(term()) :: boolean()
  defp visible?(%{visible?: true}), do: true
  defp visible?(_part), do: false

  @spec visible_field(term(), atom()) :: String.t() | nil
  defp visible_field(%{visible?: true} = part, field), do: Map.get(part, field)
  defp visible_field(_part, _field), do: nil

  @spec which_key(Minga.RenderModel.UI.WhichKey.t() | nil) :: which_key() | nil
  defp which_key(%{visible: true, path: path, entries: entries}) do
    %{
      prefix: path,
      entries:
        Enum.map(
          entries,
          &%{
            key: &1.key,
            label: &1.label,
            kind: &1.kind,
            section: &1.section,
            count: &1.count.text,
            count_tone: &1.count.tone
          }
        )
    }
  end

  defp which_key(_which_key), do: nil

  @spec focus(Minga.RenderModel.UI.FocusOwner.t() | nil) :: focus() | nil
  defp focus(%{surface: surface, responder: responder, window_id: window_id}),
    do: %{surface: surface, responder: responder, window_id: window_id}

  defp focus(_owner), do: nil
end
