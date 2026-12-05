defmodule MingaEditor.Input.ActMenu do
  @moduledoc "Routes keys to the shared act-menu offer before its parent surface."

  @behaviour MingaEditor.Input.Handler

  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.Handler
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.State

  @impl true
  @spec handle_key(State.t(), non_neg_integer(), non_neg_integer()) :: Handler.result()
  def handle_key(state, codepoint, modifiers) do
    case ActMenuWorkflow.current(state) do
      nil ->
        open_for_input(state, codepoint, modifiers)

      menu ->
        if ActMenu.bound_keys?(menu),
          do: {:handled, state},
          else: {:handled, route_key(state, menu, codepoint, modifiers, true)}
    end
  end

  @spec presented_key(State.t(), pos_integer(), non_neg_integer(), non_neg_integer(), boolean()) ::
          State.t()
  def presented_key(state, offer, cp, mods, visible?) do
    case bound_menu(state, offer) do
      nil -> state
      menu -> route_key(state, menu, cp, mods, visible?)
    end
  end

  @spec presented_text(State.t(), pos_integer(), String.t()) :: State.t()
  def presented_text(state, offer, text) do
    case bound_menu(state, offer) do
      nil -> state
      menu -> ActMenuWorkflow.replace(state, ActMenu.filter(menu, text))
    end
  end

  @spec bound_menu(State.t(), pos_integer()) :: ActMenu.t() | nil
  defp bound_menu(state, offer) do
    case ActMenuWorkflow.current(state) do
      nil ->
        nil

      menu ->
        if ActMenu.owns_bound_key?(menu, offer) and
             match?(%{surface: :act_menu}, FocusOwner.derive(state)),
           do: menu
    end
  end

  @impl true
  @spec handle_paste(State.t(), String.t()) :: Handler.result()
  def handle_paste(state, text) do
    case ActMenuWorkflow.current(state) do
      nil ->
        {:passthrough, state}

      menu ->
        if ActMenu.bound_keys?(menu),
          do: {:handled, state},
          else: {:handled, ActMenuWorkflow.replace(state, ActMenu.filter(menu, text))}
    end
  end

  @impl true
  @spec handle_mouse_at_node(
          State.t(),
          MingaEditor.FocusTree.Node.t(),
          integer(),
          integer(),
          atom(),
          non_neg_integer(),
          atom(),
          pos_integer()
        ) :: Handler.result()
  def handle_mouse_at_node(state, _node, _row, _column, _button, _modifiers, event, _count) do
    case ActMenuWorkflow.current(state) do
      nil -> {:passthrough, state}
      _menu when event == :press -> {:handled, ActMenuWorkflow.replace(state, nil)}
      _menu -> {:handled, state}
    end
  end

  @spec open_for_input(State.t(), non_neg_integer(), non_neg_integer()) :: Handler.result()
  defp open_for_input(state, ?., 0x02) do
    case ActMenuWorkflow.open_for_typing(state) do
      {:handled, _} = result -> result
      :unbound -> {:passthrough, state}
    end
  end

  defp open_for_input(state, _codepoint, _modifiers), do: {:passthrough, state}

  @spec route_key(State.t(), ActMenu.t(), non_neg_integer(), non_neg_integer(), boolean()) ::
          State.t()
  defp route_key(state, _menu, 27, 0, _may_choose?), do: ActMenuWorkflow.replace(state, nil)
  defp route_key(state, _menu, ?., 0x02, _may_choose?), do: ActMenuWorkflow.replace(state, nil)

  defp route_key(state, menu, 13, 0, may_choose?) do
    case {ActMenu.source(menu), ActMenu.selected(menu)} do
      # The offer identifies the menu, not which row was last painted.
      {{:review_confirmation, _generation}, {:prompt, "Yes"}} -> state
      {_source, action} -> choose(state, menu, action, may_choose?)
    end
  end

  defp route_key(state, menu, ?/, 0, _may_choose?),
    do: ActMenuWorkflow.replace(state, ActMenu.begin_filter(menu))

  defp route_key(state, menu, codepoint, 0, _may_choose?) when codepoint in [8, 127],
    do: ActMenuWorkflow.replace(state, ActMenu.backspace(menu))

  defp route_key(state, menu, codepoint, 0, _may_choose?) when codepoint in [57_352, 0xF700],
    do: ActMenuWorkflow.replace(state, ActMenu.move(menu, -1))

  defp route_key(state, menu, codepoint, 0, _may_choose?) when codepoint in [57_353, 0xF701],
    do: ActMenuWorkflow.replace(state, ActMenu.move(menu, 1))

  defp route_key(state, menu, ?k, 0x02, _may_choose?),
    do: ActMenuWorkflow.replace(state, ActMenu.move(menu, -1))

  defp route_key(state, menu, ?j, 0x02, _may_choose?),
    do: ActMenuWorkflow.replace(state, ActMenu.move(menu, 1))

  defp route_key(state, menu, codepoint, modifiers, may_choose?)
       when modifiers in [0, 1] and codepoint in 32..0x10FFFF and codepoint not in 0xD800..0xDFFF do
    key = <<codepoint::utf8>>

    cond do
      action = ActMenu.shortcut(menu, key) -> choose(state, menu, action, may_choose?)
      String.printable?(key) -> ActMenuWorkflow.replace(state, ActMenu.filter(menu, key))
      true -> state
    end
  end

  defp route_key(state, _menu, _codepoint, _modifiers, _may_choose?), do: state

  @spec choose(State.t(), ActMenu.t(), ActMenu.action() | nil, boolean()) :: State.t()
  defp choose(state, menu, action, visible?),
    do: ActMenuWorkflow.choose_presented(state, menu, action, visible?)
end
