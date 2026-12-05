defmodule MingaEditor.Commands.Operators do
  @moduledoc """
  Operator commands: delete/change/yank with motions, text objects, and
  line-wise variants (dd/yy/cc/S).
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias MingaEditor.Commands.Helpers
  alias MingaEditor.State, as: EditorState
  alias Minga.Mode

  @type state :: EditorState.t()

  @command_specs [
    {:delete_line, "Delete current line", true},
    {:change_line, "Change current line", true},
    {:yank_line, "Yank current line", true}
  ]

  @spec execute(state(), Mode.command()) :: state()

  # ── Operator + motion ─────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:delete_motion, motion}) do
    if read_only?(buf),
      do: read_only_msg(state),
      else: Helpers.apply_operator_motion(buf, state, motion, :delete)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:delete_motion_counted, motion, count}
      )
      when is_integer(count) and count >= 2 do
    if read_only?(buf),
      do: read_only_msg(state),
      else: Helpers.apply_operator_motion_counted(buf, state, motion, count, :delete)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:change_motion, motion}) do
    if read_only?(buf),
      do: read_only_msg(state),
      else: Helpers.apply_operator_motion(buf, state, change_motion(motion), :delete)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:change_motion_counted, motion, count}
      )
      when is_integer(count) and count >= 2 do
    if read_only?(buf),
      do: read_only_msg(state),
      else:
        Helpers.apply_operator_motion_counted(
          buf,
          state,
          change_motion(motion),
          count,
          :change
        )
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:yank_motion, motion}) do
    Helpers.apply_operator_motion(buf, state, motion, :yank)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:yank_motion_counted, motion, count}
      )
      when is_integer(count) and count >= 2 do
    Helpers.apply_operator_motion_counted(buf, state, motion, count, :yank)
  end

  # ── Line-wise operators (dd / yy / cc / S) ────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: _buf}}} = state, :delete_line) do
    execute(state, {:delete_lines_counted, 1})
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:delete_lines_counted, count})
      when is_integer(count) and count >= 1 do
    if read_only?(buf) do
      read_only_msg(state)
    else
      {line, _col} = Buffer.cursor(buf)
      total = Buffer.line_count(buf)
      end_line = min(line + count - 1, total - 1)
      yanked = Buffer.linewise_register_text(buf, line, end_line)
      Buffer.delete_lines(buf, line, end_line)
      Helpers.put_register(state, yanked, :delete, :linewise)
    end
  end

  def execute(%{workspace: %{buffers: %{active: _buf}}} = state, :change_line) do
    execute(state, {:change_lines_counted, 1})
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:change_lines_counted, count})
      when is_integer(count) and count >= 1 do
    if read_only?(buf) do
      read_only_msg(state)
    else
      {line, _col} = Buffer.cursor(buf)
      total = Buffer.line_count(buf)
      end_line = min(line + count - 1, total - 1)

      # Yank all lines first, then clear/delete
      yanked = Buffer.linewise_register_text(buf, line, end_line)

      # Delete extra lines (all but the first), then clear the remaining one
      delete_trailing_lines(buf, line, end_line)
      {:ok, _} = Buffer.clear_line(buf, line)
      Helpers.put_register(state, yanked, :delete, :linewise)
    end
  end

  def execute(%{workspace: %{buffers: %{active: _buf}}} = state, :yank_line) do
    execute(state, {:yank_lines_counted, 1})
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:yank_lines_counted, count})
      when is_integer(count) and count >= 1 do
    {line, _col} = Buffer.cursor(buf)
    total = Buffer.line_count(buf)
    end_line = min(line + count - 1, total - 1)
    yanked = Buffer.linewise_register_text(buf, line, end_line)
    state = Helpers.put_register(state, yanked, :yank, :linewise)
    Helpers.maybe_start_yank_flash(state, buf, {line, 0}, {end_line, 0}, :linewise)
  end

  # ── Text object operators ─────────────────────────────────────────────────

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:delete_text_object, modifier, spec}
      )
      when is_pid(buf) do
    if read_only?(buf),
      do: read_only_msg(state),
      else: Helpers.apply_text_object(state, modifier, spec, :delete)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:change_text_object, modifier, spec}
      )
      when is_pid(buf) do
    if read_only?(buf),
      do: read_only_msg(state),
      else: Helpers.apply_text_object(state, modifier, spec, :change)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:yank_text_object, modifier, spec}
      )
      when is_pid(buf) do
    Helpers.apply_text_object(state, modifier, spec, :yank)
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  @spec delete_trailing_lines(pid(), non_neg_integer(), non_neg_integer()) :: :ok
  defp delete_trailing_lines(_buf, same, same), do: :ok

  defp delete_trailing_lines(buf, start_line, end_line) do
    Buffer.delete_lines(buf, start_line + 1, end_line)
    :ok
  end

  @spec read_only?(pid()) :: boolean()
  defp read_only?(buf), do: Buffer.read_only?(buf)

  @spec read_only_msg(state()) :: state()
  defp read_only_msg(state),
    do: MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Buffer is read-only")
  @spec change_motion(atom()) :: atom()
  defp change_motion(:word_forward), do: :word_end
  defp change_motion(:word_forward_big), do: :word_end_big
  defp change_motion(motion), do: motion

  commands(@command_specs)
end
