defmodule Minga.Buffer.RenderSnapshot do
  @moduledoc """
  A bounded, version-qualified buffer line view for rendering.

  Unlike the historical render snapshot this value never contains a
  `Minga.Buffer.Document`. `lines` contains only the range requested from the
  buffer process. Renderer callers first atomically consume the ChangeLog and
  then fetch a range at that exact version; a concurrent edit returns `:stale`.
  """

  alias Minga.Buffer.State, as: BufState

  @enforce_keys [
    :cursor,
    :line_count,
    :lines,
    :first_line,
    :file_path,
    :filetype,
    :buffer_type,
    :dirty,
    :name,
    :read_only,
    :first_line_byte_offset,
    :version,
    :options,
    :decorations,
    :change_sequence,
    :revision_handle,
    :ends_with_newline
  ]
  defstruct [{:extra_ranges, []}, {:cursor_text, nil}, {:review_revision, nil} | @enforce_keys]

  @typedoc """
  A further changed line range read in the same buffer call: its first line, that line's byte offset,
  and its lines. Ranges are ascending, disjoint, and all after `lines`.
  """
  @type extra_range ::
          {first_line :: non_neg_integer(), first_line_byte_offset :: non_neg_integer(),
           lines :: [String.t()]}

  # `ends_with_newline` is true when the document's text ends with a newline. The empty line after it counts in
  # `line_count`, but it is not a line of text (`last_text_line/1`).
  #
  # `cursor_text` is the text of the cursor's line, set on a changed snapshot. The changed ranges need not
  # include that line, and the renderer needs it to place the caret.
  @type t :: %__MODULE__{
          cursor: Minga.Buffer.Document.position(),
          line_count: pos_integer(),
          lines: [String.t()],
          first_line: non_neg_integer(),
          file_path: String.t() | nil,
          filetype: atom(),
          buffer_type: BufState.buffer_type(),
          dirty: boolean(),
          name: String.t() | nil,
          read_only: boolean(),
          first_line_byte_offset: non_neg_integer(),
          version: non_neg_integer(),
          review_revision: pos_integer() | nil,
          options: %{atom() => term()},
          decorations: Minga.Core.Decorations.t(),
          change_sequence: non_neg_integer(),
          revision_handle: :ets.tid(),
          extra_ranges: [extra_range()],
          cursor_text: String.t() | nil,
          ends_with_newline: boolean()
        }

  @doc """
  Returns the index of the document's last line of text.

  A newline at the end of the document ends its last line rather than starting another, as in Neovim, so the empty
  line after it is not a line of text, though `line_count` counts it. `"a\\nb\\n"` has 3 lines and its last line of
  text is 1. An empty document, and one that is only a newline, have line 0 as their last line of text.
  """
  @spec last_text_line(t()) :: non_neg_integer()
  def last_text_line(%__MODULE__{line_count: line_count, ends_with_newline: true})
      when line_count > 1,
      do: line_count - 2

  def last_text_line(%__MODULE__{line_count: line_count}), do: max(line_count - 1, 0)

  @doc "Returns every line range the snapshot holds, ascending."
  @spec line_ranges(t()) :: [{non_neg_integer(), non_neg_integer()}]
  def line_ranges(%__MODULE__{first_line: first, lines: lines, extra_ranges: extras}) do
    extra =
      for {extra_first, _offset, extra_lines} <- extras, do: range_of(extra_first, extra_lines)

    if lines == [], do: extra, else: [range_of(first, lines) | extra]
  end

  @spec range_of(non_neg_integer(), [String.t()]) :: {non_neg_integer(), non_neg_integer()}
  defp range_of(first, lines), do: {first, first + max(length(lines) - 1, 0)}
end
