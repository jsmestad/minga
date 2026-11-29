defmodule MingaEditor.Shell.Traditional.SignatureHelpWorkflow do
  @moduledoc "Editor-state workflow for value-owned signature-help transitions."

  alias MingaEditor.HoverPopup
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.HoverPopupWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.SignatureHelp
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.WhichKey

  @doc "Shows signature help unless a higher interactive surface owns input."
  @spec show(EditorState.t(), SignatureHelp.t()) :: EditorState.t()
  def show(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{modal: modal}}} = state,
        %SignatureHelp{}
      )
      when modal != :none,
      do: state

  def show(
        %EditorState{
          shell_runtime: %Runtime{state: %ShellState{whichkey: %WhichKey{node: node}}}
        } = state,
        %SignatureHelp{}
      )
      when node != nil,
      do: state

  def show(
        %EditorState{
          shell_runtime: %Runtime{state: %ShellState{hover_popup: %HoverPopup{focused: true}}}
        } = state,
        %SignatureHelp{}
      ),
      do: state

  def show(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state,
        %SignatureHelp{} = signature_help
      ),
      do: update_shell_state(state, &ShellState.show_signature_help(&1, signature_help))

  def show(%EditorState{} = state, %SignatureHelp{}), do: state

  @doc "Cycles to the next signature overload."
  @spec next(EditorState.t()) :: EditorState.t()
  def next(%EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state),
    do: update_shell_state(state, &ShellState.next_signature_help/1)

  def next(%EditorState{} = state), do: state

  @doc "Cycles to the previous signature overload."
  @spec previous(EditorState.t()) :: EditorState.t()
  def previous(%EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state),
    do: update_shell_state(state, &ShellState.previous_signature_help/1)

  def previous(%EditorState{} = state), do: state

  @doc "Dismisses signature help."
  @spec dismiss(EditorState.t()) :: EditorState.t()
  def dismiss(%EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state),
    do: update_shell_state(state, &ShellState.dismiss_signature_help/1)

  def dismiss(%EditorState{} = state), do: state

  @doc "Opens the selected overload's documentation without moving the editor caret."
  @spec read_documentation(EditorState.t(), SignatureHelp.t()) :: EditorState.t()
  def read_documentation(state, %SignatureHelp{} = help) do
    case SignatureHelp.selection(help) do
      nil ->
        state

      {_signature_index, parameter_index, signature} ->
        parameter = Enum.at(signature.parameters, parameter_index)

        docs =
          [parameter && parameter.documentation, signature.documentation]
          |> Enum.reject(&(&1 in [nil, ""]))

        show_documentation(state, help, docs)
    end
  end

  @spec show_documentation(EditorState.t(), SignatureHelp.t(), [String.t()]) :: EditorState.t()
  defp show_documentation(state, _help, []), do: state

  defp show_documentation(state, help, docs) do
    lines =
      docs
      |> Enum.join("\n\n")
      |> String.split("\n")
      |> Enum.map(fn
        "" -> {[], :empty}
        line -> {[{line, :plain}], :text}
      end)

    popup =
      lines
      |> HoverPopup.from_parsed_lines(help.anchor_row, help.anchor_col)
      |> HoverPopup.focus()

    case state.frontend do
      %{capabilities: %{frontend_type: :tui}, terminal_viewport: vp} ->
        popup = HoverPopup.fit_terminal(popup, vp.cols)
        if popup.terminal, do: HoverPopupWorkflow.show(state, popup), else: state

      _frontend ->
        HoverPopupWorkflow.show(state, popup)
    end
  end

  @spec update_shell_state(EditorState.t(), (MingaEditor.Shell.Traditional.State.t() ->
                                               MingaEditor.Shell.Traditional.State.t())) ::
          EditorState.t()
  defp update_shell_state(%EditorState{} = state, transition) when is_function(transition, 1) do
    shell_state = state.shell_runtime |> Runtime.state() |> transition.()
    %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell_state)}
  end
end
