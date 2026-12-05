defmodule Minga.Frontend.Adapter.GUI.AgentChatMessageCodec do
  @moduledoc """
  Shared wire codec for a single agent-chat transcript message body.

  The resident `gui_agent_transcript` (0x86) stream uses this codec, so every
  data-derived bounded field is validated before it is written. Invalid values
  raise an encoding error rather than being truncated, dropped, or downgraded.
  """

  import Bitwise

  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Design.Tokens
  alias Minga.RenderModel.UI.AgentChat
  alias Minga.RenderModel.UI.AgentChat.ApprovalView
  alias Minga.RenderModel.UI.AgentChat.MarkdownBlock
  alias Minga.RenderModel.UI.AgentChat.ToolCallView
  alias Minga.RenderModel.UI.AgentChat.Usage

  @command :gui_agent_chat_message
  @max_run_text_bytes 65_535

  @doc "Stable uint32 id for a message, or 0 for a bare (unwrapped) body."
  @spec message_id(AgentChat.message()) :: non_neg_integer()
  def message_id({id, _body}) when is_integer(id), do: id
  def message_id(_body), do: 0

  @doc "Returns the 0x86 byte cost of one resident transcript entry."
  @spec resident_entry_size(AgentChat.message()) :: pos_integer()
  def resident_entry_size({id, body}) when is_integer(id),
    do: 8 + byte_size(encode_message_body(body))

  def resident_entry_size(body), do: 8 + byte_size(encode_message_body(body))

  @spec encode_message_body(AgentChat.message_body()) :: binary()
  def encode_message_body({:user, text}), do: encode_text_message(0x01, text)
  def encode_message_body({:user, text, _attachments}), do: encode_text_message(0x01, text)
  def encode_message_body({:assistant, text}), do: encode_text_message(0x02, text)

  def encode_message_body({:styled_assistant, styled_lines}) do
    Writer.new(@command)
    |> Writer.uint8(:message_kind, 0x07)
    |> Writer.uint16(:line_count, Enum.count(styled_lines))
    |> Writer.append(Enum.map(styled_lines, &encode_styled_line/1))
    |> Writer.finish()
  end

  def encode_message_body({:assistant_markdown, blocks}) do
    Writer.new(@command)
    |> Writer.uint8(:message_kind, 0x0A)
    |> Writer.uint16(:block_count, Enum.count(blocks))
    |> Writer.append(Enum.map(blocks, &encode_markdown_block/1))
    |> Writer.finish()
  end

  def encode_message_body({:thinking, text, collapsed}) do
    Writer.new(@command)
    |> Writer.uint8(:message_kind, 0x03)
    |> Writer.uint8(:collapsed, bool_byte(collapsed))
    |> Writer.string32(:text, text)
    |> Writer.finish()
  end

  def encode_message_body({:tool_call, %ToolCallView{} = tc}) do
    Writer.new(@command)
    |> plain_tool_header(tc)
    |> Writer.uint8(:status, tool_call_status_byte(tc.status))
    |> Writer.uint8(:is_error, bool_byte(tc.is_error))
    |> Writer.uint8(:collapsed, bool_byte(tc.collapsed))
    |> Writer.uint32(:duration_ms, tc.duration_ms || 0)
    |> Writer.string16(:tool_name, tc.name)
    |> Writer.string16(:summary, tc.summary)
    |> encode_tool_step(tc)
    |> Writer.string32(:result, tc.result)
    |> Writer.uint8(:auto_approved_scope, auto_approved_scope_byte(tc.auto_approved_scope))
    |> Writer.append(encode_preview_payload(tc.preview_kind, tc.preview_lines))
    |> Writer.finish()
  end

  def encode_message_body({:approval_tool_call, %ApprovalView{} = approval}) do
    Writer.new(@command)
    |> Writer.uint8(:message_kind, 0x09)
    |> Writer.uint8(:status, 0)
    |> Writer.string16(:tool_name, approval.name)
    |> Writer.string16(:summary, approval.summary || "")
    |> Writer.string16(:tool_call_id, approval.tool_call_id)
    |> Writer.string16(:session_id, approval.session_id)
    |> Writer.string16(:request_id, approval.request_id)
    |> Writer.uint8(:preview_kind, preview_kind_byte(approval.preview_kind))
    |> Writer.uint16(:preview_line_count, Enum.count(approval.preview_lines))
    |> Writer.append(Enum.map(approval.preview_lines, &encode_preview_line/1))
    |> Writer.finish()
  end

  def encode_message_body({:styled_tool_call, %ToolCallView{} = tc, styled_lines}) do
    Writer.new(@command)
    |> styled_tool_header(tc)
    |> Writer.uint8(:status, tool_call_status_byte(tc.status))
    |> Writer.uint8(:is_error, bool_byte(tc.is_error))
    |> Writer.uint8(:collapsed, bool_byte(tc.collapsed))
    |> Writer.uint32(:duration_ms, tc.duration_ms || 0)
    |> Writer.string16(:tool_name, tc.name)
    |> Writer.string16(:summary, tc.summary)
    |> encode_tool_step(tc)
    |> Writer.uint16(:line_count, Enum.count(styled_lines))
    |> Writer.append(Enum.map(styled_lines, &encode_styled_line/1))
    |> Writer.uint8(:auto_approved_scope, auto_approved_scope_byte(tc.auto_approved_scope))
    |> Writer.append(encode_preview_payload(tc.preview_kind, tc.preview_lines))
    |> Writer.finish()
  end

  def encode_message_body({:system, text, level}) do
    Writer.new(@command)
    |> Writer.uint8(:message_kind, 0x05)
    |> Writer.uint8(:level, if(level == :error, do: 1, else: 0))
    |> Writer.string32(:text, text)
    |> Writer.finish()
  end

  def encode_message_body({:usage, %Usage{} = usage}) do
    cost_int = round((usage.cost || 0.0) * 1_000_000)

    Writer.new(@command)
    |> Writer.uint8(:message_kind, 0x06)
    |> Writer.uint32(:input_tokens, usage.input)
    |> Writer.uint32(:output_tokens, usage.output)
    |> Writer.uint32(:cache_read_tokens, usage.cache_read)
    |> Writer.uint32(:cache_write_tokens, usage.cache_write)
    |> Writer.uint32(:cost_micros, cost_int)
    |> Writer.finish()
  end

  # The conversation's one line for the call: its state (a shared state byte,
  # `Minga.Design.Tokens.state_wire/1`) and its sentence.
  @spec encode_tool_step(Writer.t(), ToolCallView.t()) :: Writer.t()
  defp encode_tool_step(writer, %ToolCallView{state: state, step: step}) do
    writer
    |> Writer.uint8(:state, Tokens.state_wire(state))
    |> Writer.string16(:step, step || "")
  end

  @spec tool_message_header(Writer.t(), byte(), byte(), <<_::128>> | nil) :: Writer.t()
  defp tool_message_header(writer, plain, _offered, nil),
    do: Writer.uint8(writer, :message_kind, plain)

  defp tool_message_header(writer, _plain, offered, <<_::128>> = offer) do
    writer
    |> Writer.uint8(:message_kind, offered)
    |> Writer.append(offer)
  end

  @spec source_tool_header(Writer.t(), byte(), ToolCallView.t()) :: Writer.t()
  defp source_tool_header(
         writer,
         kind,
         %ToolCallView{source_link: {<<_::128>> = offer, label}, retained_output_offer: retained}
       )
       when offer != <<0::128>> and is_binary(label) and byte_size(label) > 0 and
              (is_nil(retained) or
                 (is_binary(retained) and byte_size(retained) == 16 and retained != <<0::128>>)) do
    writer
    |> Writer.uint8(:message_kind, kind)
    |> Writer.append(offer)
    |> Writer.string16(:source_label, label)
    |> Writer.uint8(:retained_output_present, bool_byte(not is_nil(retained)))
    |> Writer.append(retained || <<>>)
  end

  @spec styled_tool_header(Writer.t(), ToolCallView.t()) :: Writer.t()
  defp styled_tool_header(writer, %ToolCallView{source_link: nil, retained_output_offer: offer}),
    do: tool_message_header(writer, 0x08, 0x0C, offer)

  defp styled_tool_header(writer, %ToolCallView{} = tc), do: source_tool_header(writer, 0x0F, tc)

  @spec plain_tool_header(Writer.t(), ToolCallView.t()) :: Writer.t()
  defp plain_tool_header(writer, %ToolCallView{folder_recovery: {<<_::128>> = offer, label, hint}}) do
    writer
    |> Writer.uint8(:message_kind, 0x0D)
    |> Writer.append(offer)
    |> Writer.string16(:folder_recovery_label, label)
    |> Writer.string16(:folder_recovery_key_hint, hint)
  end

  defp plain_tool_header(writer, %ToolCallView{source_link: {_, _}} = tc),
    do: source_tool_header(writer, 0x0E, tc)

  defp plain_tool_header(writer, %ToolCallView{retained_output_offer: offer}),
    do: tool_message_header(writer, 0x04, 0x0B, offer)

  @spec encode_text_message(non_neg_integer(), String.t()) :: binary()
  defp encode_text_message(kind, text) do
    Writer.new(@command)
    |> Writer.uint8(:message_kind, kind)
    |> Writer.string32(:text, text)
    |> Writer.finish()
  end

  @spec encode_preview_payload(ToolCallView.preview_kind(), [String.t()]) :: binary()
  defp encode_preview_payload(kind, lines) when is_list(lines) do
    Writer.new(@command)
    |> Writer.uint8(:preview_kind, preview_kind_byte(kind))
    |> Writer.uint16(:preview_line_count, Enum.count(lines))
    |> Writer.append(Enum.map(lines, &encode_preview_line/1))
    |> Writer.finish()
  end

  @spec encode_preview_line(String.t()) :: binary()
  defp encode_preview_line(line) do
    Writer.new(@command)
    |> Writer.string16(:preview_line, line)
    |> Writer.finish()
  end

  @spec encode_markdown_block(MarkdownBlock.t()) :: binary()
  defp encode_markdown_block(%MarkdownBlock{kind: :paragraph} = block),
    do: encode_block_header(block, 0x01) <> encode_styled_lines(block.lines)

  defp encode_markdown_block(%MarkdownBlock{kind: :heading} = block) do
    encode_block_header(block, 0x02) <>
      (Writer.new(@command)
       |> Writer.uint8(:heading_level, block.level)
       |> Writer.append(encode_styled_lines(block.lines))
       |> Writer.finish())
  end

  defp encode_markdown_block(%MarkdownBlock{kind: :list_item} = block) do
    Writer.new(@command)
    |> Writer.append(encode_block_header(block, 0x03))
    |> Writer.uint8(:list_indent, block.indent)
    |> Writer.uint8(:list_ordered, bool_byte(block.ordered))
    |> Writer.uint32(:list_ordinal, block.ordinal)
    |> Writer.append(encode_styled_lines(block.lines))
    |> Writer.finish()
  end

  defp encode_markdown_block(%MarkdownBlock{kind: :blockquote} = block),
    do: encode_block_header(block, 0x04) <> encode_styled_lines(block.lines)

  defp encode_markdown_block(%MarkdownBlock{kind: :rule} = block),
    do: encode_block_header(block, 0x05)

  defp encode_markdown_block(%MarkdownBlock{kind: :spacer} = block) do
    Writer.new(@command)
    |> Writer.append(encode_block_header(block, 0x06))
    |> Writer.uint8(:spacer_height, block.height)
    |> Writer.finish()
  end

  defp encode_markdown_block(%MarkdownBlock{kind: :code_block} = block) do
    Writer.new(@command)
    |> Writer.append(encode_block_header(block, 0x07))
    |> Writer.string16(:code_language, block.language)
    |> Writer.string16(:code_label, block.label)
    |> Writer.string16(:code_target_path, block.target_path)
    |> Writer.uint8(:code_capability_flags, block.capability_flags)
    |> Writer.append(encode_styled_lines(block.lines))
    |> Writer.finish()
  end

  @spec encode_block_header(MarkdownBlock.t(), non_neg_integer()) :: binary()
  defp encode_block_header(%MarkdownBlock{} = block, kind) do
    Writer.new(@command)
    |> Writer.uint32(:block_id, block.id)
    |> Writer.uint8(:block_kind, kind)
    |> Writer.uint8(:block_flags, block.flags)
    |> Writer.finish()
  end

  @spec encode_styled_lines([AgentChat.styled_line()]) :: binary()
  defp encode_styled_lines(styled_lines) do
    Writer.new(@command)
    |> Writer.uint16(:line_count, Enum.count(styled_lines))
    |> Writer.append(Enum.map(styled_lines, &encode_styled_line/1))
    |> Writer.finish()
  end

  @spec encode_styled_line(AgentChat.styled_line()) :: binary()
  defp encode_styled_line(runs) do
    {encoded, count} = Enum.map_reduce(runs, 0, &encode_run_parts/2)

    Writer.new(@command)
    |> Writer.uint16(:run_count, count)
    |> Writer.append(encoded)
    |> Writer.finish()
  end

  @spec encode_run_parts(AgentChat.styled_run(), non_neg_integer()) :: {iodata(), pos_integer()}
  defp encode_run_parts(run, count) when byte_size(elem(run, 0)) <= @max_run_text_bytes,
    do: {encode_styled_run(run), count + 1}

  defp encode_run_parts(run, count) do
    text = elem(run, 0)

    case preceding_grapheme_end(text, 0) do
      {:oversized_grapheme, size} ->
        <<grapheme::binary-size(^size), tail::binary>> = text
        {encoded_grapheme, count} = encode_oversized_grapheme(grapheme, run, count)
        encode_run_tail(encoded_grapheme, run, tail, count)

      size ->
        <<prefix::binary-size(^size), tail::binary>> = text
        encode_run_tail(encode_styled_run(put_elem(run, 0, prefix)), run, tail, count + 1)
    end
  end

  @spec encode_run_tail(iodata(), AgentChat.styled_run(), String.t(), pos_integer()) ::
          {iodata(), pos_integer()}
  defp encode_run_tail(encoded, _run, "", count), do: {encoded, count}

  defp encode_run_tail(encoded, run, tail, count) do
    {encoded_tail, count} = encode_run_parts(put_elem(run, 0, tail), count)
    {[encoded, encoded_tail], count}
  end

  @spec preceding_grapheme_end(String.t(), non_neg_integer()) ::
          pos_integer() | {:oversized_grapheme, pos_integer()}
  defp preceding_grapheme_end(_text, @max_run_text_bytes), do: @max_run_text_bytes

  defp preceding_grapheme_end(text, position) do
    case String.next_grapheme_size(text) do
      {size, tail} when position + size <= @max_run_text_bytes ->
        preceding_grapheme_end(tail, position + size)

      {size, _tail} when position == 0 ->
        {:oversized_grapheme, size}

      _past_limit ->
        position
    end
  end

  # The grapheme extent is already known. Only inspect the bytes at each wire cut.
  @spec encode_oversized_grapheme(String.t(), AgentChat.styled_run(), non_neg_integer()) ::
          {iodata(), pos_integer()}
  defp encode_oversized_grapheme(text, run, count)
       when byte_size(text) <= @max_run_text_bytes,
       do: {encode_styled_run(put_elem(run, 0, text)), count + 1}

  defp encode_oversized_grapheme(text, run, count) do
    size = preceding_utf8_boundary(text, @max_run_text_bytes)
    <<prefix::binary-size(^size), tail::binary>> = text
    encoded = encode_styled_run(put_elem(run, 0, prefix))
    {encoded_tail, count} = encode_oversized_grapheme(tail, run, count + 1)
    {[encoded, encoded_tail], count}
  end

  @spec preceding_utf8_boundary(String.t(), pos_integer()) :: pos_integer()
  defp preceding_utf8_boundary(text, position) do
    if :binary.at(text, position) in 0x80..0xBF,
      do: preceding_utf8_boundary(text, position - 1),
      else: position
  end

  @spec encode_styled_run(AgentChat.styled_run()) :: binary()
  defp encode_styled_run({text, fg, bg, flags, url}) do
    Writer.new(@command)
    |> Writer.check_uint8(:run_flags, flags)
    |> Writer.string16(:run_text, text)
    |> Writer.rgb24(:run_foreground, fg)
    |> Writer.rgb24(:run_background, bg)
    |> Writer.uint8(:run_flags, set_link_flag(flags))
    |> Writer.string16(:run_url, url)
    |> Writer.finish()
  end

  defp encode_styled_run({text, fg, bg, flags}) do
    Writer.new(@command)
    |> Writer.check_uint8(:run_flags, flags)
    |> Writer.string16(:run_text, text)
    |> Writer.rgb24(:run_foreground, fg)
    |> Writer.rgb24(:run_background, bg)
    |> Writer.uint8(:run_flags, clear_link_flag(flags))
    |> Writer.finish()
  end

  @spec set_link_flag(non_neg_integer()) :: non_neg_integer()
  defp set_link_flag(flags), do: flags ||| 0x08

  @spec clear_link_flag(non_neg_integer()) :: non_neg_integer()
  defp clear_link_flag(flags) when rem(flags, 16) >= 8, do: flags - 8
  defp clear_link_flag(flags), do: flags

  @spec preview_kind_byte(atom()) :: non_neg_integer()
  defp preview_kind_byte(:diff), do: 1
  defp preview_kind_byte(:command), do: 2
  defp preview_kind_byte(:target), do: 3
  defp preview_kind_byte(_), do: 0

  @spec tool_call_status_byte(ToolCallView.status()) :: 0..5
  defp tool_call_status_byte(:running), do: 0
  defp tool_call_status_byte(:complete), do: 1
  defp tool_call_status_byte(:error), do: 2
  defp tool_call_status_byte(:denied), do: 3
  defp tool_call_status_byte(:cancelled), do: 4
  defp tool_call_status_byte(:approval_expired), do: 5

  @spec auto_approved_scope_byte(ToolCallView.auto_approved_scope()) :: 0 | 1 | 2
  defp auto_approved_scope_byte(:session), do: 1
  defp auto_approved_scope_byte(:turn), do: 2
  defp auto_approved_scope_byte(nil), do: 0

  @spec bool_byte(boolean()) :: 0 | 1
  defp bool_byte(true), do: 1
  defp bool_byte(false), do: 0
end
