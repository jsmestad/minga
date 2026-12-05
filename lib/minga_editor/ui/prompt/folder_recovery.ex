defmodule MingaEditor.UI.Prompt.FolderRecovery do
  @moduledoc "Chooses a folder and confirms the effective root for a new Agent conversation."
  @behaviour MingaEditor.UI.Prompt.Handler

  alias MingaEditor.Agent.FolderRecovery
  alias MingaEditor.{PromptUI, State}
  alias MingaEditor.UI.Prompt.ProjectAdd

  @doc "Asks for a folder without switching the editor's project."
  @spec open(State.t(), FolderRecovery.t(), String.t()) :: State.t()
  def open(state, target, path \\ "~/") do
    PromptUI.open(state, __MODULE__, default: path, context: %{target: target})
  end

  @doc "Shows the full canonical path as navigable input, never in the clipped prompt label."
  @spec review(State.t(), FolderRecovery.t(), FolderRecovery.selection(), String.t()) :: State.t()
  def review(state, target, selection, root) do
    text = inspect(root, printable_limit: :infinity)

    PromptUI.open(state, __MODULE__,
      kind: :review_value,
      label: "Confirm working folder: ",
      default: text,
      context: %{target: target, selection: selection}
    )
  end

  @impl true
  @spec label() :: String.t()
  def label, do: "Folder for new conversation: "

  @impl true
  @spec on_tab(String.t()) :: String.t()
  def on_tab(input), do: ProjectAdd.on_tab(input)

  @impl true
  @spec on_submit(String.t(), State.t()) :: State.t()
  def on_submit(_input, state), do: state

  @impl true
  @spec on_submit(String.t(), State.t(), map()) :: State.t()
  def on_submit(_text, state, %{target: target, selection: selection}),
    do: FolderRecovery.confirm(state, target, selection)

  def on_submit(input, state, %{target: target}),
    do: FolderRecovery.choose_folder(state, target, input)
end
