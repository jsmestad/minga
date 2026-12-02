defmodule MingaEditor.UI.Picker.OutputFilterSource do
  @moduledoc "Toggles one level or subsystem on the output offer captured when the picker opened."

  @behaviour MingaEditor.UI.Picker.Source

  import Bitwise

  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow, as: Drawer
  alias MingaEditor.State
  alias MingaEditor.UI.Picker.{Context, Item}

  @typep group :: :level | :subsystem

  @levels ["Debug", "Info", "Warning", "Error"]
  @subsystems ["Editor", "LSP", "Parser", "Git", "Render", "Agent", "Zig", "GUI"]

  @spec open(State.t(), group()) :: State.t()
  def open(state, group) do
    case Drawer.target(state) do
      nil ->
        state

      target ->
        drawer = state.shell_runtime.state.output
        {names, mask} = options(drawer, group)

        PickerUI.open(state, __MODULE__, %{group: group, names: names, mask: mask, target: target})
    end
  end

  @impl true
  @spec title() :: String.t()
  def title, do: "Toggle an output filter"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{picker_ui: %{context: ctx}}) do
    Enum.with_index(ctx.names, fn name, index ->
      description = if (ctx.mask &&& 1 <<< index) == 0, do: "Hidden", else: "Shown"
      %Item{id: index, label: name, description: description, meta: ctx}
    end)
  end

  @impl true
  @spec on_select(Item.t(), State.t()) :: State.t()
  def on_select(%Item{id: index, meta: %{group: :level, target: {offer, stream}}}, state),
    do: Drawer.click(state, offer, stream, {:toggle_level, index})

  def on_select(%Item{id: index, meta: %{group: :subsystem, target: {offer, stream}}}, state),
    do: Drawer.click(state, offer, stream, {:toggle_subsystem, index})

  @spec options(MingaEditor.OutputDrawer.t(), group()) :: {[String.t()], non_neg_integer()}
  defp options(drawer, :level), do: {@levels, drawer.level_mask}
  defp options(drawer, :subsystem), do: {@subsystems, drawer.subsystem_mask}
end
