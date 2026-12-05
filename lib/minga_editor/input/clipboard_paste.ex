defmodule MingaEditor.Input.ClipboardPaste do
  @moduledoc """
  An outstanding native editor paste and the durable frontend inputs behind it.

  Clipboard acquisition must not run on the editor. The continuation retains
  the original focus identity, and later input is dispatched only after the
  paste is resolved or cancelled.
  """

  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.Router
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.State
  alias MingaEditor.State.Interaction

  @enforce_keys [:request, :timer, :target, :events]
  defstruct [:request, :timer, :target, :events]

  @type t :: %__MODULE__{
          request: :gen_server.request_id(),
          timer: reference(),
          target: term(),
          events: :queue.queue(tuple())
        }
  @type result :: {:resolved, State.t(), :queue.queue(tuple())} | :unrelated

  @doc "Begins a nonblocking read for the currently focused paste target."
  @spec begin(State.t()) :: State.t()
  def begin(state) do
    target = target(state)
    request = Minga.Clipboard.request_read(state.interaction.clipboard_server)
    timer = Process.send_after(self(), {:clipboard_paste_timeout, request}, 6_000)
    put(state, %__MODULE__{request: request, timer: timer, target: target, events: :queue.new()})
  end

  @doc "Retains a later frontend event in arrival order."
  @spec defer(State.t(), tuple()) :: State.t()
  def defer(%{interaction: %{clipboard_paste: paste}} = state, event),
    do: put(state, %{paste | events: :queue.in(event, paste.events)})

  @doc "Resolves only the current outstanding request."
  @spec response(State.t(), term()) :: result()
  def response(%{interaction: %{clipboard_paste: nil}}, _message), do: :unrelated

  def response(%{interaction: %{clipboard_paste: paste}} = state, message) do
    case :gen_server.check_response(message, paste.request) do
      {:reply, text} -> resolve(state, paste, text)
      {:error, _reason} -> resolve(state, paste, nil)
      :no_reply -> :unrelated
    end
  end

  @doc "Abandons a timed-out read and releases later input; a late reply is inert."
  @spec timeout(State.t(), :gen_server.request_id()) :: result()
  def timeout(
        %{interaction: %{clipboard_paste: %__MODULE__{request: request} = paste}} = state,
        request
      ) do
    case :gen_server.receive_response(request, 0) do
      {:reply, text} -> resolve(state, paste, text)
      _ -> resolve(state, paste, nil)
    end
  end

  def timeout(_state, _request), do: :unrelated

  @spec resolve(State.t(), t(), Minga.Clipboard.read_result()) :: result()
  defp resolve(state, paste, text) do
    Process.cancel_timer(paste.timer)
    state = put(state, nil)

    state =
      if is_binary(text) and text != "" and paste.target != :unavailable and
           paste.target == target(state) do
        Router.dispatch_paste(state, text)
      else
        state
      end

    {:resolved, state, paste.events}
  end

  @spec put(State.t(), t() | nil) :: State.t()
  defp put(state, paste),
    do: %{state | interaction: Interaction.put_clipboard_paste(state.interaction, paste)}

  @spec target(State.t()) :: term()
  defp target(state) do
    workspace = state.workspace
    panel = workspace.agent_ui.panel
    owner = FocusOwner.derive(state)
    tab_bar = Runtime.traditional_tab_bar(state.shell_runtime)
    window = SessionState.active_window_struct(workspace)

    buffer =
      if panel.input_focused and owner.surface == :agent,
        do: panel.prompt_buffer,
        else: workspace.buffers.active

    # A buffer can close or a background operation can move its text while
    # clipboard acquisition is outstanding. Neither should retarget the paste.
    buffer_position =
      if is_pid(buffer), do: {Minga.Buffer.version(buffer), Minga.Buffer.cursor(buffer)}

    {Runtime.identity(state.shell_runtime), tab_bar && tab_bar.active_id, owner,
     window && window.content, buffer, buffer_position, workspace.editing.mode,
     panel.input_focused, state.last_conversation}
  catch
    :exit, _reason -> :unavailable
  end
end
