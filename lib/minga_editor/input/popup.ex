defmodule MingaEditor.Input.Popup do
  @moduledoc """
  Input handler for popup window dismissal.

  In a focused popup, the quit key (`q` by default) or Escape returns focus to the previous window. A pending edit, command or macro recording still owns its keys.
  """

  @behaviour MingaEditor.Input.Handler

  @type state :: MingaEditor.Input.Handler.handler_state()

  alias Minga.Editing
  alias MingaEditor.Editing, as: VimEditing
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.LSP
  alias MingaEditor.UI.Popup.Lifecycle
  alias MingaEditor.Window

  @escape 27
  @chord_mods Bitwise.bor(
                Protocol.mod_ctrl(),
                Bitwise.bor(Protocol.mod_alt(), Protocol.mod_super())
              )

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(state, codepoint, modifiers) do
    case active_popup_meta(state) do
      nil ->
        {:passthrough, state}

      meta ->
        if closes?(state, meta.rule.quit_key, codepoint, modifiers) do
          {:handled, Lifecycle.close_active_popup(state)}
        else
          {:passthrough, state}
        end
    end
  end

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
  def handle_mouse(state, row, col, :left, _mods, :press, _cc) do
    # Check if any float popups are visible. Clicks outside their box
    # dismiss them; clicks inside are passed through to the buffer.
    case find_float_popup_id(state) do
      nil ->
        {:passthrough, state}

      popup_id ->
        if Lifecycle.click_inside_float?(state, row, col) do
          {:passthrough, state}
        else
          {:handled, Lifecycle.close_popup(state, popup_id)}
        end
    end
  end

  def handle_mouse(state, _row, _col, _button, _mods, _event_type, _cc) do
    {:passthrough, state}
  end

  # ── Private ────────────────────────────────────────────────────────────────

  @spec find_float_popup_id(EditorState.t()) :: integer() | nil
  defp find_float_popup_id(%{workspace: %{windows: %{map: map}}}) do
    Enum.find_value(map, fn
      {id,
       %Window{
         popup_meta: %MingaEditor.UI.Popup.Active{
           rule: %Minga.Popup.Rule{display: :float}
         }
       }} ->
        id

      _ ->
        nil
    end)
  end

  @spec active_popup_meta(EditorState.t()) :: MingaEditor.UI.Popup.Active.t() | nil
  defp active_popup_meta(%{workspace: %{windows: %{map: map, active: active_id}}}) do
    case Map.fetch(map, active_id) do
      {:ok, %Window{popup_meta: meta}} -> meta
      _ -> nil
    end
  end

  @spec closes?(state(), String.t(), non_neg_integer(), non_neg_integer()) :: boolean()
  defp closes?(state, quit_key, codepoint, modifiers) do
    (codepoint == @escape or matches_quit_key?(quit_key, codepoint)) and
      Bitwise.band(modifiers, @chord_mods) == 0 and not Editing.owns_next_key?(state) and
      editing_allows_close?(state, codepoint, Editing.binding_state(state))
  end

  @spec editing_allows_close?(state(), non_neg_integer(), atom()) :: boolean()
  defp editing_allows_close?(state, @escape, :cua),
    do: not Editing.selecting?(state) and LSP.newest_format(state.lsp) == nil

  defp editing_allows_close?(state, codepoint, :normal) do
    case VimEditing.mode_state(state) do
      %{pending: nil, count: nil} ->
        Editing.macro_recording_status(state) == false and
          (codepoint != @escape or escape_available?(state))

      _ ->
        false
    end
  end

  defp editing_allows_close?(_state, _codepoint, _mode), do: false

  @spec escape_available?(state()) :: boolean()
  defp escape_available?(state),
    do: VimEditing.active_register(state) == "" and LSP.newest_format(state.lsp) == nil

  @spec matches_quit_key?(String.t(), non_neg_integer()) :: boolean()
  defp matches_quit_key?(quit_key, codepoint) when is_binary(quit_key) do
    # Supports single-character keys like "q", "x", etc.
    case quit_key do
      <<char::utf8>> -> char == codepoint
      _ -> false
    end
  end
end
