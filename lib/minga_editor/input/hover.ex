defmodule MingaEditor.Input.Hover do
  @moduledoc """
  Input handler for the hover popup.

  When a hover popup is visible, this handler intercepts keys:

  - **K** (when not focused): focuses into the hover for scrolling
  - **j/k** or **Ctrl-D/Ctrl-U** (when focused): scrolls the hover content
  - **y** (when focused): yanks the whole displayed document
  - **q/Escape** (when focused): dismisses the hover
  - **Any other key** (when not focused): dismisses the hover and passes through

  Follows the LazyVim pattern: press K once to show hover, press K
  again to focus into it for scrolling, press q to dismiss.
  """

  @behaviour MingaEditor.Input.Handler

  @type state :: MingaEditor.Input.Handler.handler_state()

  alias MingaEditor.Commands.Helpers
  alias MingaEditor.HoverPopup
  alias MingaEditor.Shell.Traditional.HoverPopupWorkflow

  # Escape and Enter codepoints from the port protocol
  @key_escape 27
  @key_enter 13
  @key_tab 9
  @shift 0x01
  @control 0x02
  # Control, Alt and Command: a key held with any of them is a chord.
  @chord_mods 0x0E

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(%{shell_runtime: %{state: %{hover_popup: nil}}} = state, _codepoint, _modifiers) do
    {:passthrough, state}
  end

  def handle_key(
        %{shell_runtime: %{state: %{hover_popup: %HoverPopup{} = popup}}} = state,
        codepoint,
        mods
      ) do
    popup_key(popup, codepoint, mods, state)
  end

  @spec popup_key(HoverPopup.t(), non_neg_integer(), non_neg_integer(), state()) ::
          MingaEditor.Input.Handler.result()
  # The normal-state trie owns g. and all other g commands. Keep the offer alive only for g.
  defp popup_key(
         %HoverPopup{code_source: source},
         ?g,
         0,
         %{
           workspace: %{editing: %{mode: :normal, mode_state: %Minga.Mode.State{prefix_keys: []}}}
         } = state
       )
       when source != nil,
       do: {:passthrough, state}

  defp popup_key(
         %HoverPopup{code_source: source},
         codepoint,
         mods,
         %{
           workspace: %{
             editing: %{mode: :normal, mode_state: %Minga.Mode.State{prefix_keys: ["g"]}}
           }
         } = state
       )
       when source != nil do
    if codepoint == ?. and mods == 0, do: {:passthrough, state}, else: dismiss_and_pass(state)
  end

  # The frontend sends uppercase K with no shift modifier, matching the Normal mode binding.
  defp popup_key(%HoverPopup{focused: false}, ?K, 0, state),
    do: {:handled, HoverPopupWorkflow.focus(state)}

  defp popup_key(%HoverPopup{focused: true}, codepoint, mods, state)
       when (codepoint == ?j and mods == 0) or (codepoint == ?d and mods == @control),
       do: {:handled, HoverPopupWorkflow.scroll_down(state)}

  defp popup_key(%HoverPopup{focused: true}, codepoint, mods, state)
       when (codepoint == ?k and mods == 0) or (codepoint == ?u and mods == @control),
       do: {:handled, HoverPopupWorkflow.scroll_up(state)}

  defp popup_key(%HoverPopup{focused: true} = popup, ?y, 0, state) do
    case HoverPopup.copy_text(popup) do
      "" -> {:handled, state}
      text -> {:handled, Helpers.put_register(state, text, :yank)}
    end
  end

  defp popup_key(%HoverPopup{focused: true, links: links}, @key_tab, mods, state)
       when tuple_size(links) > 0 and mods in [0, @shift] do
    direction = if mods == @shift, do: :previous, else: :next
    {:handled, HoverPopupWorkflow.select_link(state, direction)}
  end

  defp popup_key(
         %HoverPopup{focused: true, selected_link: id, offer_id: offer},
         @key_enter,
         mods,
         state
       )
       when id != nil do
    if Bitwise.band(mods, @chord_mods) == 0,
      do: {:handled, HoverPopupWorkflow.activate_offer(state, offer, {:link, id})},
      else: {:handled, state}
  end

  # An attributed code hover offers its conversation immediately. Other popups require focus.
  defp popup_key(
         %HoverPopup{focused: focused, code_source: source, open_action: action},
         @key_enter,
         mods,
         state
       )
       when action != nil and (focused or source != nil),
       do: open_unless_chorded(state, mods)

  # When focused, o toggles an expandable popup (e.g. full vs truncated thinking).
  defp popup_key(%HoverPopup{focused: true} = popup, ?o, 0, state) do
    if HoverPopup.expandable?(popup),
      do: {:handled, HoverPopupWorkflow.toggle_expand(state)},
      else: dismiss_and_pass(state)
  end

  defp popup_key(%HoverPopup{focused: true}, ?q, 0, state),
    do: {:handled, HoverPopupWorkflow.dismiss(state)}

  defp popup_key(%HoverPopup{focused: true}, @key_escape, _mods, state),
    do: {:handled, HoverPopupWorkflow.dismiss(state)}

  defp popup_key(%HoverPopup{focused: focused}, _codepoint, _mods, state)
       when focused in [true, false],
       do: dismiss_and_pass(state)

  # A terminal without enhanced key reporting can deliver Esc then Enter together as Alt+Enter.
  @spec open_unless_chorded(state(), non_neg_integer()) :: MingaEditor.Input.Handler.result()
  defp open_unless_chorded(state, mods) when Bitwise.band(mods, @chord_mods) == 0,
    do: {:handled, HoverPopupWorkflow.activate_open(state)}

  defp open_unless_chorded(state, _mods), do: {:handled, state}

  @spec dismiss_and_pass(state()) :: MingaEditor.Input.Handler.result()
  defp dismiss_and_pass(state), do: {:passthrough, HoverPopupWorkflow.dismiss(state)}

  # ── Mouse handling ──────────────────────────────────────────────────────

  @impl true
  @spec handle_mouse(
          state(),
          integer(),
          integer(),
          atom(),
          non_neg_integer(),
          atom(),
          pos_integer()
        ) :: MingaEditor.Input.Handler.result()

  def handle_mouse(
        %{shell_runtime: %{state: %{hover_popup: nil}}} = state,
        _row,
        _col,
        _btn,
        _mods,
        _type,
        _cc
      ) do
    {:passthrough, state}
  end

  # Scroll wheel over the popup scrolls its content. The popup node only receives
  # wheel events when the pointer is inside its rect (scroll routing), so scrolling
  # works whether or not the popup is keyboard-focused (#2629, AC-3).
  def handle_mouse(
        %{shell_runtime: %{state: %{hover_popup: %HoverPopup{}}}} = state,
        _r,
        _c,
        :wheel_down,
        _m,
        _t,
        _cc
      ) do
    {:handled, HoverPopupWorkflow.scroll_down(state)}
  end

  def handle_mouse(
        %{shell_runtime: %{state: %{hover_popup: %HoverPopup{}}}} = state,
        _r,
        _c,
        :wheel_up,
        _m,
        _t,
        _cc
      ) do
    {:handled, HoverPopupWorkflow.scroll_up(state)}
  end

  # A click inside the popup focuses it for scrolling rather than dismissing it
  # (#2629, AC-4). This clause only runs when the pointer hit the popup rect, so a
  # click outside still falls through to the buffer (which dismisses on motion).
  def handle_mouse(
        %{shell_runtime: %{state: %{hover_popup: %HoverPopup{}}}} = state,
        _r,
        _c,
        :left,
        _m,
        :press,
        _cc
      ) do
    {:handled, HoverPopupWorkflow.focus(state)}
  end

  # Pointer motion inside the popup keeps it alive (#2629, AC-1). Swallowing the
  # event here stops it bubbling to the buffer handler that would dismiss it.
  def handle_mouse(
        %{shell_runtime: %{state: %{hover_popup: %HoverPopup{}}}} = state,
        _r,
        _c,
        _btn,
        _m,
        :motion,
        _cc
      ) do
    {:handled, state}
  end

  def handle_mouse(state, _row, _col, _btn, _mods, _type, _cc) do
    {:passthrough, state}
  end
end
