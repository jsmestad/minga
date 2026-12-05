defmodule MingaEditor.Shell.Traditional.ModalWorkflow do
  @moduledoc "Editor-state workflow around the pure `ModalOverlay` value owner."

  alias MingaEditor.CompletionTrigger
  alias MingaEditor.KeyDispatch
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Workflow, as: ShellWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.WhichKeyWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.State.ModalOverlay.CommandCompletion, as: CommandCompletionPayload
  alias MingaEditor.State.ModalOverlay.Completion, as: CompletionPayload
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Tab

  @doc "Opens an exact modal value, preserving conflict stickiness and suppressing lower transients."
  @spec open(EditorState.t(), ModalOverlay.active()) :: EditorState.t()
  def open(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state,
        modal
      ) do
    previous = state.shell_runtime.state.modal
    next = ModalOverlay.open(previous, modal)
    variant = ModalOverlay.tag(modal)

    if next == previous and ModalOverlay.match(previous, :conflict) and variant != :conflict do
      Minga.Log.info(
        :editor,
        "ModalOverlay.open(#{inspect(variant)}) suppressed: conflict prompt is active"
      )

      state
    else
      state = suppress_lower_surfaces(state, variant)
      state = if variant == :picker, do: KeyDispatch.cancel_pending(state), else: state
      update_shell_state(state, &ShellState.open_modal(&1, modal, output_reveal_offer(&1, next)))
    end
  end

  def open(%EditorState{} = state, _modal), do: state

  @doc "Transitions to an exact modal value unconditionally and suppresses lower transients."
  @spec transition(EditorState.t(), ModalOverlay.active()) :: EditorState.t()
  def transition(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state,
        modal
      ) do
    state
    |> suppress_lower_surfaces(ModalOverlay.tag(modal))
    |> update_shell_state(&ShellState.transition_modal(&1, modal, output_reveal_offer(&1, modal)))
  end

  def transition(%EditorState{} = state, _modal), do: state

  @doc "Closes a completed modal."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(%EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state) do
    state
    |> WhichKeyWorkflow.dismiss_scope()
    |> update_shell_state(&ShellState.close_modal(&1, output_reveal_offer(&1, :none)))
  end

  def close(%EditorState{} = state), do: state

  @doc "Dismisses a canceled modal and clears all completion lifecycle ownership."
  @spec dismiss(EditorState.t()) :: EditorState.t()
  def dismiss(%EditorState{shell_runtime: %Runtime{state: %ShellState{modal: modal}}} = state) do
    cancel_completion_timers(modal)

    state
    |> WhichKeyWorkflow.dismiss_scope()
    |> drop_completion_requests(modal)
    |> update_shell_state(&ShellState.dismiss_modal(&1, output_reveal_offer(&1, :none)))
  end

  def dismiss(%EditorState{} = state), do: state

  @spec output_reveal_offer(ShellState.t(), ModalOverlay.t()) ::
          MingaEditor.OutputDrawer.offer() | nil
  defp output_reveal_offer(shell, next) do
    unless ShellState.switcher_modal?(next),
      do: OutputDrawerWorkflow.offer_on_uncover(shell, :switcher)
  end

  @doc "Returns the active inner completion value."
  @spec completion(EditorState.t() | Input.t()) :: Minga.Editing.Completion.t() | nil
  def completion(%EditorState{shell_runtime: %Runtime{state: %ShellState{} = shell_state}}),
    do: shell_state |> ShellState.modal() |> ModalOverlay.completion()

  def completion(%Input{intent: %{frame: %{shell_state: %ShellState{} = shell_state}}}),
    do: shell_state |> ShellState.modal() |> ModalOverlay.completion()

  def completion(%EditorState{}), do: nil
  def completion(%Input{}), do: nil

  @doc "Returns the source-owned generation of the active completion presentation."
  @spec completion_generation(EditorState.t() | Input.t()) :: non_neg_integer()
  def completion_generation(%EditorState{
        shell_runtime: %Runtime{state: %ShellState{} = shell_state}
      }),
      do: shell_state |> ShellState.modal() |> ModalOverlay.completion_generation()

  def completion_generation(%Input{
        intent: %{frame: %{shell_state: %ShellState{} = shell_state}}
      }),
      do: shell_state |> ShellState.modal() |> ModalOverlay.completion_generation()

  def completion_generation(%EditorState{}), do: 0
  def completion_generation(%Input{}), do: 0

  @doc "Returns the active completion trigger or a fresh trigger."
  @spec completion_trigger(EditorState.t() | Input.t()) :: MingaEditor.CompletionTrigger.t()
  def completion_trigger(%EditorState{
        shell_runtime: %Runtime{state: %ShellState{} = shell_state}
      }),
      do: shell_state |> ShellState.modal() |> ModalOverlay.completion_trigger()

  def completion_trigger(%Input{intent: %{frame: %{shell_state: %ShellState{} = shell_state}}}),
    do: shell_state |> ShellState.modal() |> ModalOverlay.completion_trigger()

  def completion_trigger(%EditorState{}), do: MingaEditor.CompletionTrigger.new()
  def completion_trigger(%Input{}), do: MingaEditor.CompletionTrigger.new()

  @doc "Updates the active completion value."
  @spec update_completion(EditorState.t(), (Minga.Editing.Completion.t() ->
                                              Minga.Editing.Completion.t())) ::
          EditorState.t()
  def update_completion(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state,
        update
      ),
      do: update_shell_state(state, &ShellState.update_modal_completion(&1, update))

  def update_completion(%EditorState{} = state, _update), do: state

  @doc "Updates completion after explicit user navigation."
  @spec navigate_completion(EditorState.t(), (Minga.Editing.Completion.t() ->
                                                Minga.Editing.Completion.t())) ::
          EditorState.t()
  def navigate_completion(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state,
        update
      ),
      do: update_shell_state(state, &ShellState.navigate_modal_completion(&1, update))

  def navigate_completion(%EditorState{} = state, _update), do: state

  @doc "Records completion-trigger lifecycle with current tab context."
  @spec put_completion_trigger(EditorState.t(), MingaEditor.CompletionTrigger.t()) ::
          EditorState.t()
  def put_completion_trigger(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state,
        trigger
      ) do
    {state, active_tab} = ShellWorkflow.resolve_active_tab(state)
    active_tab_id = if match?(%Tab{}, active_tab), do: active_tab.id, else: nil

    update_shell_state(
      state,
      &ShellState.put_modal_completion_trigger(
        &1,
        trigger,
        active_tab_id,
        next_completion_generation()
      )
    )
  end

  def put_completion_trigger(%EditorState{} = state, _trigger), do: state

  @doc "Builds a new completion presentation with a source-owned generation."
  @spec new_completion_payload(Tab.id() | nil, keyword()) :: CompletionPayload.t()
  def new_completion_payload(active_tab_id, opts \\ []) do
    CompletionPayload.new(
      active_tab_id,
      Keyword.put(opts, :presentation_generation, next_completion_generation())
    )
  end

  @spec next_completion_generation() :: pos_integer()
  defp next_completion_generation,
    do: Integer.mod(System.unique_integer([:positive, :monotonic]), 4_294_967_295) + 1

  @doc "Builds command completion, retaining identity only while its input and candidates match."
  @spec new_command_completion_payload(EditorState.t(), keyword()) :: CommandCompletionPayload.t()
  def new_command_completion_payload(state, opts) do
    input = Keyword.get(opts, :filter_text, "")
    candidates = Keyword.get(opts, :candidates, [])

    generation =
      case command_completion(state) do
        %CommandCompletionPayload{
          filter_text: ^input,
          candidates: ^candidates,
          generation: generation
        }
        when generation > 0 ->
          generation

        _ ->
          next_completion_generation()
      end

    CommandCompletionPayload.new(Keyword.put(opts, :generation, generation))
  end

  @doc "Returns the active command-completion payload."
  @spec command_completion(EditorState.t() | Input.t()) ::
          MingaEditor.State.ModalOverlay.CommandCompletion.t() | nil
  def command_completion(%EditorState{
        shell_runtime: %Runtime{state: %ShellState{} = shell_state}
      }),
      do: shell_state |> ShellState.modal() |> ModalOverlay.command_completion()

  def command_completion(%Input{intent: %{frame: %{shell_state: %ShellState{} = shell_state}}}),
    do: shell_state |> ShellState.modal() |> ModalOverlay.command_completion()

  def command_completion(%EditorState{}), do: nil
  def command_completion(%Input{}), do: nil

  @doc "Dismisses completion owned by a different active tab."
  @spec dismiss_if_stale(EditorState.t()) :: EditorState.t()
  def dismiss_if_stale(%EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state) do
    {state, active_tab} = ShellWorkflow.resolve_active_tab(state)
    active_tab_id = if match?(%Tab{}, active_tab), do: active_tab.id, else: nil
    dismiss_stale_completion(state, state.shell_runtime.state.modal, active_tab_id)
  end

  def dismiss_if_stale(%EditorState{} = state), do: state

  @spec dismiss_stale_completion(EditorState.t(), ModalOverlay.t(), Tab.id() | nil) ::
          EditorState.t()
  defp dismiss_stale_completion(
         state,
         {:completion, %CompletionPayload{owner: owner}} = modal,
         active_tab_id
       )
       when owner != active_tab_id do
    cancel_completion_timers(modal)

    state
    |> Map.update!(:lsp, &LSPState.drop_completion_requests/1)
    |> update_shell_state(&ShellState.dismiss_stale_modal_completion(&1, active_tab_id))
  end

  defp dismiss_stale_completion(state, _modal, active_tab_id),
    do: update_shell_state(state, &ShellState.dismiss_stale_modal_completion(&1, active_tab_id))

  @spec suppress_lower_surfaces(EditorState.t(), atom()) :: EditorState.t()
  defp suppress_lower_surfaces(state, next_tag) do
    state
    |> WhichKeyWorkflow.dismiss_under_modal(next_tag)
    |> update_shell_state(&ShellState.suppress_lower_transients/1)
  end

  @spec cancel_completion_timers(ModalOverlay.t()) :: :ok
  defp cancel_completion_timers(modal) do
    case ModalOverlay.completion(modal) do
      %{resolve_timer: timer} when is_reference(timer) -> Process.cancel_timer(timer)
      _completion -> :ok
    end

    _trigger = modal |> ModalOverlay.completion_trigger() |> CompletionTrigger.dismiss()
    :ok
  end

  @spec drop_completion_requests(EditorState.t(), ModalOverlay.t()) :: EditorState.t()
  defp drop_completion_requests(state, {:completion, %CompletionPayload{}}),
    do: Map.update!(state, :lsp, &LSPState.drop_completion_requests/1)

  defp drop_completion_requests(state, _modal), do: state

  @spec update_shell_state(EditorState.t(), (MingaEditor.Shell.Traditional.State.t() ->
                                               MingaEditor.Shell.Traditional.State.t())) ::
          EditorState.t()
  defp update_shell_state(%EditorState{} = state, transition) when is_function(transition, 1) do
    shell_state = state.shell_runtime |> MingaEditor.Shell.Runtime.state() |> transition.()

    %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }
  end
end
