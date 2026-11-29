defmodule MingaEditor.Input.SignatureHelp do
  @moduledoc """
  Input handler for signature help overlay.

  When signature help is visible, C-j/C-k cycle overloads, Page Down opens
  documentation, and Escape dismisses the popup. Other keys pass through.
  """

  @behaviour MingaEditor.Input.Handler

  @type state :: MingaEditor.Input.Handler.handler_state()

  alias MingaEditor.Shell.Traditional.SignatureHelpWorkflow
  alias MingaEditor.SignatureHelp, as: SigHelp

  import Bitwise

  @ctrl MingaEditor.Input.mod_ctrl()
  @key_escape 27
  @page_down 57_363

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(%{shell_runtime: %{state: %{signature_help: nil}}} = state, _cp, _mods) do
    {:passthrough, state}
  end

  # C-j: next signature overload
  def handle_key(%{shell_runtime: %{state: %{signature_help: %SigHelp{}}}} = state, ?j, mods)
      when band(mods, @ctrl) != 0 do
    {:handled, SignatureHelpWorkflow.next(state)}
  end

  # C-k: previous signature overload
  def handle_key(%{shell_runtime: %{state: %{signature_help: %SigHelp{}}}} = state, ?k, mods)
      when band(mods, @ctrl) != 0 do
    {:handled, SignatureHelpWorkflow.previous(state)}
  end

  def handle_key(
        %{shell_runtime: %{state: %{signature_help: %SigHelp{} = help}}} = state,
        @page_down,
        0
      ) do
    case SignatureHelpWorkflow.read_documentation(state, help) do
      ^state -> {:passthrough, state}
      next -> {:handled, next}
    end
  end

  # Editing or moving across an argument boundary invalidates the cached selection.
  def handle_key(%{shell_runtime: %{state: %{signature_help: %SigHelp{}}}} = state, cp, _mods)
      when cp in [8, 127, 57_350, 57_351, 57_352, 57_353, 0xF700, 0xF701, 0xF702, 0xF703],
      do: {:passthrough, SignatureHelpWorkflow.dismiss(state)}

  # Escape: dismiss signature help
  def handle_key(
        %{shell_runtime: %{state: %{signature_help: %SigHelp{}}}} = state,
        @key_escape,
        _mods
      ) do
    {:handled, SignatureHelpWorkflow.dismiss(state)}
  end

  # All other keys: pass through (signature help stays visible while typing)
  def handle_key(state, _cp, _mods) do
    {:passthrough, state}
  end
end
