defmodule MingaEditor.State.SearchFocusLaws do
  # Lynx invokes Lake in an external process.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Minga.Mode.SearchState
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Windows
  alias MingaEditor.Window

  @moduletag timeout: 120_000

  @workspace %SessionState{}
  @viewport MingaEditor.Viewport.new(20, 40)
  @left %Window{id: 1, content: {:empty, :semantic}, viewport: @viewport}
  @right %Window{id: 2, content: {:empty, :semantic}, viewport: @viewport, cursor: {4, 8}}
  @tree {:split, :vertical, {:leaf, 1}, {:leaf, 2}, 0}

  laws "leaving a searching buffer for an empty pane saves its origin rather than the preview" do
    cutoff_impls(Enumerable, except: [List])
    # Invalid mode fallback constructs an inspected exception; neither mode here uses it.
    cutoff(&Kernel.inspect/1)
    cutoff(&ArgumentError.exception/1)
    cutoff(&KeyError.exception/1)
    # The workspace is in editor scope, so leaving the agent queue is unreachable.
    cutoff(&MingaEditor.Agent.UIState.blur_queue/1)
    # The destination is an empty pane; buffer-list selection is not reached.
    # The shared-buffer and different-buffer effects are covered by the editor key tests.

    law(switch(pid, origin_line, origin_col, preview_line, preview_col),
      requires: is_pid(pid),
      expects:
        focus_projection(pid, {origin_line, origin_col}, {preview_line, preview_col}) ===
          {2, {origin_line, origin_col}, 17, {4, 8}, :normal},
      proof: ~LEAN"""
      cases pid <;> simp [«switch:requires/5», Erlang.erlang.«is_pid/1»,
        Lynx.Term.true, Lynx.Term.false] at requires
      case pid identity =>
        refine ⟨0, fun depth _ => ?_⟩
        change Erlang.erlang.«=:=/2» _ _ = _
        simp [Erlang.erlang.«=:=/2»]
      """
    )
  end

  defp focus_projection(pid, origin, preview) do
    left = %{@left | content: {:buffer, pid}}
    right = @right
    windows = Windows.new(@tree, 1, 3, %{1 => left, 2 => right})
    buffers = %Buffers{active: pid, list: [pid]}

    workspace =
      %{@workspace | windows: windows, buffers: buffers}
      |> SessionState.transition_mode(:search, %SearchState{
        direction: :forward,
        original_cursor: origin
      })

    focused = SessionState.focus_window(workspace, 2, {preview, 17})
    first = Map.fetch!(focused.windows.map, 1)
    second = Map.fetch!(focused.windows.map, 2)

    {focused.windows.active, first.cursor, first.cursor_sequence, second.cursor,
     focused.editing.mode}
  end
end
