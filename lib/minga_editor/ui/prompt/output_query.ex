defmodule MingaEditor.UI.Prompt.OutputQuery do
  @moduledoc "Edits the query of the output offer captured when the prompt opened."

  @behaviour MingaEditor.UI.Prompt.Handler

  alias MingaEditor.PromptUI
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow, as: Drawer
  alias MingaEditor.State

  @spec open(State.t()) :: State.t()
  def open(state) do
    case Drawer.target(state) do
      nil ->
        state

      target ->
        PromptUI.open(state, __MODULE__,
          default: state.shell_runtime.state.output.query,
          context: %{target: target}
        )
    end
  end

  @impl true
  @spec label() :: String.t()
  def label, do: "Filter output: "

  @impl true
  @spec on_submit(String.t(), State.t()) :: State.t()
  def on_submit(_query, state), do: state

  @impl true
  @spec on_submit(String.t(), State.t(), map() | nil) :: State.t()
  def on_submit(query, state, %{target: {offer, stream}}),
    do: Drawer.click(state, offer, stream, {:query, query})

  def on_submit(query, state, _context), do: on_submit(query, state)
end
