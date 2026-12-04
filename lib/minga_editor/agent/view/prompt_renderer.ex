defmodule MingaEditor.Agent.View.PromptRenderer do
  @moduledoc """
  Prompt-input layout math for the agent chat window.

  This module owns the geometry of the bordered prompt box: its width, inner
  text width, dynamic height, the vertical gap above the modeline, and the
  cursor position inside a bounded content rect. The render pipeline and
  `Input.AgentMouse` use these helpers for layout and hit-testing.

  The visible prompt is drawn by the semantic surfaces: the prompt buffer is a
  `RenderWindow` built by `MingaEditor.Agent.View.PromptRenderWindow`, and the
  surrounding chrome (model line, mode, completion) rides the `AgentChat`
  semantic model built by `MingaEditor.RenderModel.UI.AgentChatBuilder`. The
  cell-era draw path that previously lived here was retired in #2221 once both
  live frontends became semantic-only; this module keeps only the layout API
  those surfaces still depend on.
  """

  alias MingaEditor.Agent.ViewContext

  alias Minga.Core.WrapMap

  @max_input_lines 8
  @input_h_margin 2
  @input_pad_left 1
  @input_pad_right 1
  @input_v_gap 1

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Computes the input prompt height for a given chat width.

  Used by the Content stage to determine how much space to reserve for
  the prompt at the bottom of the agent chat window.
  """
  @spec prompt_height(ViewContext.t(), pos_integer()) :: pos_integer()
  def prompt_height(%ViewContext{} = ctx, chat_width) do
    columns = input_inner_width(input_box_width(chat_width))
    MingaEditor.Agent.View.PromptRenderWindow.visible_rows(ctx.ui_state.panel, columns) + 2
  end

  # ── Layout helpers (public for AgentMouse hit-testing) ──────────────────────

  @doc """
  Computes the text width inside the input box, excluding borders and padding.

  Layout: "│" (1) + padding_left + text + padding_right + "│" (1).
  """
  @spec input_inner_width(pos_integer()) :: pos_integer()
  def input_inner_width(box_width), do: max(box_width - input_chrome_width(), 1)

  @doc """
  Returns the prompt box width after applying horizontal margins.

  The box is inset by `@input_h_margin` on each side of the chat column.
  """
  @spec input_box_width(pos_integer()) :: pos_integer()
  def input_box_width(chat_width), do: max(chat_width - 2 * @input_h_margin, 10)

  @doc """
  Returns the vertical gap (in rows) between the prompt box and the modeline.
  """
  @spec input_v_gap() :: non_neg_integer()
  def input_v_gap, do: @input_v_gap

  @spec input_chrome_width() :: pos_integer()
  defp input_chrome_width, do: 2 + @input_pad_left + @input_pad_right

  @doc """
  Computes the dynamic input area height for the bordered box:
  top border(1) + visible lines + bottom border(1).

  Uses visual line count (accounting for soft-wrap at inner_width).
  """
  @spec compute_input_height([String.t()], pos_integer()) :: pos_integer()
  def compute_input_height(input_lines, inner_width) do
    visible =
      input_lines
      |> WrapMap.count_rows(inner_width, breakindent: false)
      |> min(@max_input_lines)
      |> max(1)

    visible + 2
  end
end
