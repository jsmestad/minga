defmodule MingaEditor.UI.Picker.ThemeSource do
  @moduledoc """
  Picker source for browsing and live-previewing editor themes.

  Lists all built-in themes with a dark/light label. Live preview is
  enabled: navigating the picker temporarily switches the entire UI
  to the highlighted theme. Cancelling restores the original.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item

  alias MingaEditor.UI.Theme

  @impl true
  @spec title() :: String.t()
  def title, do: "Theme"

  @impl true
  @spec preview?() :: boolean()
  def preview?, do: true

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(_ctx) do
    Theme.available()
    |> Enum.sort()
    |> Enum.map(fn name ->
      %Item{id: name, label: "󰏘 #{display_name(name)}", description: description(name)}
    end)
  end

  @impl true
  @spec on_select(Item.t(), EditorState.t()) :: EditorState.t()
  def on_select(%Item{id: name}, %EditorState{} = state) when is_atom(name) do
    put_theme(state, Theme.get!(name))
  end

  @impl true
  @spec on_cancel(EditorState.t()) :: EditorState.t()
  def on_cancel(%EditorState{} = state) do
    case state.shell_runtime.state.modal do
      {:picker, %{picker_ui: %{restore_theme: %Theme{} = theme}}} ->
        put_theme(state, theme)

      _ ->
        state
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec put_theme(EditorState.t(), Theme.t()) :: EditorState.t()
  defp put_theme(%EditorState{} = state, %Theme{} = theme) do
    state
    |> EditorState.apply_theme(theme)
    |> MingaEditor.AgentLifecycle.restyle_transcript()
    |> MingaEditor.Shell.Traditional.TaskReviewWorkflow.restyle()
    |> EditorState.reset_frontend_render_state()
  end

  @spec display_name(atom()) :: String.t()
  defp display_name(name) do
    name
    |> Atom.to_string()
    |> String.split("_")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  @spec description(atom()) :: String.t()
  defp description(name) do
    case name do
      :catppuccin_frappe -> "Dark, Catppuccin family"
      :catppuccin_latte -> "Light, Catppuccin family"
      :catppuccin_macchiato -> "Dark, Catppuccin family"
      :catppuccin_mocha -> "Dark, Catppuccin family"
      :doom_one -> "Dark, Doom Emacs"
      :one_dark -> "Dark, Atom"
      :one_light -> "Light, Atom"
      _ -> ""
    end
  end
end
