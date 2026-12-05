defmodule MingaEditor.State.Mouse do
  @moduledoc """
  Mouse interaction state: drag tracking, anchor position, separator resize,
  multi-click detection, and hover tracking.

  ## Multi-click detection

  The TUI always sends `click_count: 1` because libvaxis doesn't track
  multi-clicks. The BEAM detects double/triple-clicks by comparing press
  timestamps and positions. GUI frontends send the native click count
  directly, so BEAM detection is skipped when `click_count > 1`.

  Two presses within `@double_click_ms` milliseconds at the same position
  (within `@click_distance` cells) increment the click count. The count
  resets on motion, timeout, or a click at a different position.
  """

  alias MingaEditor.WindowTree
  alias MingaEditor.Mouse.TextEvent

  # Double-click timing window (milliseconds)
  @double_click_ms 400
  # Maximum cell distance between clicks to count as multi-click
  @click_distance 2
  defstruct drag: :idle,
            resize: :idle,
            clicks: :idle,
            hover: :idle

  @type drag ::
          :idle
          | {:active,
             %{
               anchor: {non_neg_integer(), non_neg_integer()},
               origin_window: MingaEditor.Window.id(),
               source: {:buffer, pid()} | {:text, pid(), non_neg_integer()},
               click_count: pos_integer()
             }}
  @type resize :: :idle | {:active, WindowTree.separator()}
  @typedoc """
  Where a press landed. A text press names the presented row and offset. A fold capsule press names only the header's
  window, buffer and line: opening the fold replaces the row that the series' next press lands on.
  """
  @type click_position ::
          {integer(), integer()}
          | {:text, MingaEditor.Window.id(), pid(), non_neg_integer(), non_neg_integer(),
             non_neg_integer()}
          | {:fold_capsule, MingaEditor.Window.id(), pid(), non_neg_integer()}
          | {:buffer_control, MingaEditor.Window.id(), pid(), term()}
  @typedoc "Whether a press starts a click series or continues one."
  @type series_press :: :first | :repeat
  @type clicks ::
          :idle
          | {:pressed,
             %{
               time: integer(),
               pos: click_position(),
               count: pos_integer()
             }}
  @type hover_sample :: {integer(), integer()} | TextEvent.t()
  @type hover :: :idle | {:active, hover_sample(), reference() | nil}

  @type t :: %__MODULE__{
          drag: drag(),
          resize: resize(),
          clicks: clicks(),
          hover: hover()
        }

  @doc "Begins a content drag bound to its originating window and buffer."
  @spec start_drag(t(), {non_neg_integer(), non_neg_integer()}, MingaEditor.Window.id(), pid()) ::
          t()
  def start_drag(%__MODULE__{} = mouse, anchor, origin_window, buffer) when is_pid(buffer) do
    %{
      mouse
      | drag:
          {:active,
           %{
             anchor: anchor,
             origin_window: origin_window,
             source: {:buffer, buffer},
             click_count: max(click_count(mouse), 1)
           }}
    }
  end

  @doc "Begins a source-version-bound drag from an immutable text presentation."
  @spec start_text_drag(
          t(),
          {non_neg_integer(), non_neg_integer()},
          MingaEditor.Window.id(),
          pid(),
          non_neg_integer()
        ) :: t()
  def start_text_drag(%__MODULE__{} = mouse, anchor, origin_window, buffer, source_version)
      when is_pid(buffer) and is_integer(source_version) and source_version >= 0 do
    %{
      mouse
      | drag:
          {:active,
           %{
             anchor: anchor,
             origin_window: origin_window,
             source: {:text, buffer, source_version},
             click_count: max(click_count(mouse), 1)
           }}
    }
  end

  @spec stop_drag(t()) :: t()
  def stop_drag(%__MODULE__{} = mouse), do: %{mouse | drag: :idle}

  @doc "Retires an invalid capture, including its multi-click series."
  @spec retire_drag(t()) :: t()
  def retire_drag(%__MODULE__{} = mouse), do: %{mouse | drag: :idle, clicks: :idle}

  @doc "Checks the identity of a coordinate-based buffer capture against its current owner."
  @spec owns_buffer_drag?(t(), MingaEditor.Window.id(), pid()) :: boolean()
  def owns_buffer_drag?(
        %__MODULE__{drag: {:active, %{origin_window: window, source: {:buffer, captured}}}},
        window,
        buffer
      ),
      do: captured === buffer

  def owns_buffer_drag?(%__MODULE__{}, _window, _buffer), do: false

  @spec dragging?(t()) :: boolean()
  def dragging?(%__MODULE__{drag: {:active, _}}), do: true
  def dragging?(%__MODULE__{drag: :idle}), do: false

  @spec active_drag(t()) ::
          {:active, {non_neg_integer(), non_neg_integer()}, MingaEditor.Window.id(),
           pos_integer()}
          | :idle
  def active_drag(%__MODULE__{
        drag: {:active, %{anchor: anchor, origin_window: origin_window, click_count: click_count}}
      }) do
    {:active, anchor, origin_window, click_count}
  end

  def active_drag(%__MODULE__{drag: :idle}), do: :idle

  @spec active_text_drag(t()) ::
          {:active, {non_neg_integer(), non_neg_integer()}, MingaEditor.Window.id(), pid(),
           non_neg_integer(), pos_integer()}
          | :idle
  def active_text_drag(%__MODULE__{
        drag:
          {:active,
           %{
             anchor: anchor,
             origin_window: origin_window,
             source: {:text, buffer, source_version},
             click_count: click_count
           }}
      }) do
    {:active, anchor, origin_window, buffer, source_version, click_count}
  end

  def active_text_drag(%__MODULE__{}), do: :idle

  @spec start_resize(t(), WindowTree.separator()) :: t()
  def start_resize(%__MODULE__{} = mouse, target) do
    %{mouse | resize: {:active, target}}
  end

  @spec update_resize(t(), WindowTree.separator()) :: t()
  def update_resize(%__MODULE__{resize: {:active, _}} = mouse, target) do
    %{mouse | resize: {:active, target}}
  end

  def update_resize(%__MODULE__{resize: :idle} = mouse, _target), do: mouse

  @spec stop_resize(t()) :: t()
  def stop_resize(%__MODULE__{} = mouse), do: %{mouse | resize: :idle}

  @spec resizing?(t()) :: boolean()
  def resizing?(%__MODULE__{resize: {:active, _}}), do: true
  def resizing?(%__MODULE__{resize: :idle}), do: false

  # ── Multi-click detection ──────────────────────────────────────────────────

  @doc """
  Records a mouse press and computes the effective click count.

  If `native_click_count > 1`, uses that directly (GUI frontend).
  Otherwise, detects multi-clicks by timing and position (TUI fallback).

  Returns the updated mouse state with the effective click count set.
  """
  @spec record_press(t(), integer(), integer(), pos_integer()) :: t()
  def record_press(%__MODULE__{} = mouse, row, col, native_click_count),
    do: record_press_at(mouse, row, col, native_click_count, 0)

  @spec record_press_at(t(), integer(), integer(), pos_integer(), integer()) :: t()
  def record_press_at(%__MODULE__{} = mouse, row, col, native_click_count, now)
      when is_integer(now) do
    record_press_identity(mouse, {row, col}, native_click_count, now)
  end

  @doc "Records a press against immutable presented text identity, scoped to its window."
  @spec record_text_press_at(
          t(),
          MingaEditor.Window.id(),
          pid(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          pos_integer(),
          integer()
        ) :: t()
  def record_text_press_at(
        %__MODULE__{} = mouse,
        window_id,
        buffer,
        source_version,
        row_id,
        utf16_offset,
        native_click_count,
        now
      )
      when is_integer(window_id) and window_id > 0 and is_pid(buffer) and
             is_integer(source_version) and source_version >= 0 and is_integer(row_id) and
             row_id >= 0 and is_integer(utf16_offset) and utf16_offset >= 0 and is_integer(now) do
    record_press_identity(
      mouse,
      {:text, window_id, buffer, source_version, row_id, utf16_offset},
      native_click_count,
      now
    )
  end

  @doc "Admits only the first press on a control, even if activating it repaints the buffer."
  @spec press_buffer_control(
          t(),
          MingaEditor.Window.id(),
          pid(),
          term(),
          pos_integer(),
          integer()
        ) ::
          {series_press(), t()}
  def press_buffer_control(%__MODULE__{} = mouse, window, buffer, control, native_count, now) do
    position = {:buffer_control, window, buffer, control}

    press =
      if native_count == 1 and not single_press_repeat?(mouse, position, 1, now),
        do: :first,
        else: :repeat

    {press, record_single_press(mouse, position, now)}
  end

  @doc """
  Records a plain press on a closed fold's capsule and says whether it starts a click series.

  Only the first press of a series acts. A press with a native click count above 1, or one that repeats a capsule press
  on the same header line within the double-click interval, is a repeat. Every capsule press restarts the interval, so the
  whole series acts once.
  """
  @spec press_fold_capsule(
          t(),
          MingaEditor.Window.id(),
          pid(),
          non_neg_integer(),
          pos_integer(),
          integer()
        ) :: {series_press(), t()}
  def press_fold_capsule(%__MODULE__{} = mouse, window_id, buffer, line, native_click_count, now)
      when is_integer(now) do
    position = {:fold_capsule, window_id, buffer, line}

    press =
      if native_click_count == 1 and not single_press_repeat?(mouse, position, 1, now),
        do: :first,
        else: :repeat

    {press, record_single_press(mouse, position, now)}
  end

  @doc """
  Absorbs a text press that continues a click series begun on a fold capsule.

  Opening the fold replaces the capsule row, so the series' next press lands on the header's own text. It is a repeat
  when it is on the capsule's line and either carries a native click count above 1 or falls within the double-click
  interval. A repeat restarts the interval; any other press is `:new_press` and leaves the state alone.
  """
  @spec continue_fold_capsule_series(
          t(),
          MingaEditor.Window.id(),
          pid(),
          non_neg_integer(),
          pos_integer(),
          integer()
        ) :: {:repeat, t()} | :new_press
  def continue_fold_capsule_series(
        %__MODULE__{} = mouse,
        window_id,
        buffer,
        line,
        native_click_count,
        now
      )
      when is_integer(now) do
    position = {:fold_capsule, window_id, buffer, line}

    if single_press_repeat?(mouse, position, native_click_count, now),
      do: {:repeat, record_single_press(mouse, position, now)},
      else: :new_press
  end

  @spec single_press_repeat?(t(), click_position(), pos_integer(), integer()) :: boolean()
  defp single_press_repeat?(
         %__MODULE__{clicks: {:pressed, %{time: previous_time, pos: position}}},
         position,
         native_click_count,
         now
       ),
       do: native_click_count > 1 or now - previous_time <= @double_click_ms

  defp single_press_repeat?(%__MODULE__{}, _position, _native_click_count, _now), do: false

  @spec record_single_press(t(), click_position(), integer()) :: t()
  defp record_single_press(mouse, position, now),
    do: %{mouse | clicks: {:pressed, %{time: now, pos: position, count: 1}}}

  @spec record_press_identity(t(), click_position(), pos_integer(), integer()) :: t()
  defp record_press_identity(mouse, position, native_click_count, now) do
    effective_count =
      if native_click_count > 1 do
        min(native_click_count, 3)
      else
        compute_click_count(mouse, position, now)
      end

    %{mouse | clicks: {:pressed, %{time: now, pos: position, count: effective_count}}}
  end

  @spec click_count(t()) :: non_neg_integer()
  def click_count(%__MODULE__{clicks: {:pressed, %{count: count}}}), do: count
  def click_count(%__MODULE__{clicks: :idle}), do: 0

  @spec compute_click_count(t(), click_position(), integer()) :: pos_integer()
  defp compute_click_count(
         %__MODULE__{
           clicks:
             {:pressed, %{time: previous_time, pos: previous_position, count: previous_count}}
         },
         position,
         now
       ) do
    repeat? =
      now - previous_time <= @double_click_ms and
        nearby_click_position?(previous_position, position)

    next_click_count(previous_count, repeat?)
  end

  defp compute_click_count(%__MODULE__{clicks: :idle}, _position, _now), do: 1

  @spec nearby_click_position?(click_position(), click_position()) :: boolean()
  defp nearby_click_position?({previous_row, previous_col}, {row, col}) do
    abs(row - previous_row) <= @click_distance and abs(col - previous_col) <= @click_distance
  end

  defp nearby_click_position?(
         {:text, window_id, buffer, source_version, row_id, previous_offset},
         {:text, window_id, buffer, source_version, row_id, offset}
       ),
       do: abs(offset - previous_offset) <= @click_distance

  defp nearby_click_position?(_previous, _current), do: false

  @spec next_click_count(pos_integer(), boolean()) :: pos_integer()
  defp next_click_count(3, true), do: 1
  defp next_click_count(count, true), do: count + 1
  defp next_click_count(_count, false), do: 1

  @spec double_click_ms() :: pos_integer()
  def double_click_ms, do: @double_click_ms

  # ── Hover tracking ─────────────────────────────────────────────────────────

  @spec set_hover(t(), integer(), integer(), keyword()) :: t()
  def set_hover(%__MODULE__{} = mouse, row, col, _opts \\ []) do
    {mouse, _timer, _schedule?} = prepare_hover(mouse, row, col, backend: :headless)

    mouse
  end

  @spec prepare_hover(t(), integer(), integer(), keyword()) :: {t(), reference() | nil, boolean()}
  def prepare_hover(%__MODULE__{} = mouse, row, col, opts \\ []) do
    {
      %{mouse | hover: {:active, Keyword.get(opts, :text_event, {row, col}), nil}},
      hover_timer(mouse),
      Keyword.get(opts, :backend) != :headless
    }
  end

  @spec accept_hover_timer(t(), reference()) :: t()
  def accept_hover_timer(%__MODULE__{hover: {:active, pos, nil}} = mouse, timer)
      when is_reference(timer),
      do: %{mouse | hover: {:active, pos, timer}}

  def accept_hover_timer(%__MODULE__{} = mouse, timer) when is_reference(timer), do: mouse

  @doc "Consumes only the active dwell timer, retaining the position for response validation."
  @spec dwell_elapsed(t(), reference()) :: {:ready, t()} | :stale
  def dwell_elapsed(%__MODULE__{hover: {:active, pos, timer}} = mouse, timer)
      when is_reference(timer),
      do: {:ready, %{mouse | hover: {:active, pos, nil}}}

  def dwell_elapsed(%__MODULE__{}, _timer), do: :stale

  @spec clear_hover(t()) :: t()
  def clear_hover(%__MODULE__{} = mouse), do: %{mouse | hover: :idle}

  @spec prepare_clear_hover(t()) :: {t(), reference() | nil}
  def prepare_clear_hover(%__MODULE__{} = mouse),
    do: {%{mouse | hover: :idle}, hover_timer(mouse)}

  @spec hover_position(t()) :: {integer(), integer()} | nil
  def hover_position(%__MODULE__{hover: {:active, %TextEvent{anchor: anchor}, _timer}}),
    do: anchor

  def hover_position(%__MODULE__{hover: {:active, pos, _timer}}), do: pos
  def hover_position(%__MODULE__{hover: :idle}), do: nil

  @spec hover_sample(t()) :: hover_sample() | nil
  def hover_sample(%__MODULE__{hover: {:active, sample, _timer}}), do: sample
  def hover_sample(%__MODULE__{hover: :idle}), do: nil

  @spec hover_timer(t()) :: reference() | nil
  defp hover_timer(%__MODULE__{hover: {:active, _pos, timer}}), do: timer
  defp hover_timer(%__MODULE__{hover: :idle}), do: nil
end
