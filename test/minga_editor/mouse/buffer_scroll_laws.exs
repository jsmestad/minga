defmodule MingaEditor.Mouse.BufferScrollLaws do
  # Lynx checks each group in an external Lake process.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias MingaEditor.Mouse.BufferScroll
  alias MingaEditor.RenderPipeline.WindowIntent
  alias MingaEditor.Renderer.{RenderWindow, WindowCache}
  alias MingaEditor.{Viewport, Window}

  @moduletag timeout: 120_000

  laws "inactive scrollbar detaches from the pane's restored cursor" do
    # On an inactive, unfolded pane none of these operations can be reached.
    cutoff(&Minga.Buffer.cursor/1)
    cutoff(&Minga.Buffer.get_option/2)
    # The unrelated folded branch also reaches stdlib sort recursion that
    # Lynx cannot translate. A cutoff fails if the branch is ever executed.
    cutoff(&MingaEditor.FoldMap.buffer_to_visible/2)

    law(parked_cursor(pid, line, col),
      requires: is_pid(pid) and is_integer(line) and is_integer(col),
      expects: holds_parked_cursor?(pid, line, col),
      proof: ~LEAN"""
      cases pid <;> simp [«parked_cursor:requires/3», Erlang.erlang.«is_pid/1»,
        Lynx.Except.andAlso, Lynx.Term.true, Lynx.Term.false] at requires
      cases line <;> simp [Erlang.erlang.«is_integer/1»,
        Lynx.Except.andAlso, Lynx.Term.true, Lynx.Term.false] at requires
      cases col <;> simp [Erlang.erlang.«is_integer/1»,
        Lynx.Except.andAlso, Lynx.Term.true, Lynx.Term.false] at requires
      rename_i p l c
      let cursor := Lynx.Term.tuple #[.integer l, .integer c]
      change Lynx.Except.andAlso
        (Lynx.Except.andAlso (Erlang.erlang.«=:=/2» cursor cursor) (.ok Lynx.Term.true))
        (do
          let follows ← Erlang.erlang.«=/=/2» cursor cursor
          Erlang.erlang.«not/1» follows) = _
      simp [Erlang.erlang.«=:=/2», Erlang.erlang.«=/=/2», Lynx.Except.andAlso,
        Erlang.erlang.«not/1», Lynx.Term.true, Lynx.Term.false]
      """
    )
  end

  defp holds_parked_cursor?(pid, line, col) do
    cursor = {line, col}
    state = %{workspace: %{buffers: %{active: pid}, windows: %{active: 1}}}
    pane = %Window{id: 2, content: {:buffer, pid}, viewport: Viewport.new(20, 40), cursor: cursor}
    scrolled = BufferScroll.seek_line(state, pane, 40, 1)
    rendered = RenderWindow.materialize(2, WindowIntent.from_window(scrolled, []), %WindowCache{})

    # The renderer sees the restored cursor after the gesture has decayed.
    scrolled.scroll_detach_cursor === cursor and
      scrolled.viewport.top === 40 and
      not RenderWindow.scroll_follow_cursor?(rendered, cursor, 1000)
  end
end
