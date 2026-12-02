defmodule MingaEditor.MessageLog do
  @moduledoc """
  Ingests ordinary log text and captures private source targets from known
  local file operations. The daemon-wide raw archive still receives its
  ordinary prose, never the structured target.
  """

  alias Minga.Log
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Render
  alias MingaEditor.UI.Panel.MessageStore

  @doc "Appends a prose-only log message from the event stream."
  @spec append_to_store(
          EditorState.t(),
          String.t(),
          MessageStore.level() | nil,
          DateTime.t() | nil,
          atom() | nil
        ) :: EditorState.t()
  def append_to_store(state, text, level, occurred_at \\ nil, subsystem \\ nil) do
    {parsed_level, parsed_subsystem, clean_text} = MessageStore.parse_prefix(text)

    append(
      state,
      clean_text,
      level || parsed_level,
      output_subsystem(subsystem, parsed_subsystem),
      nil,
      occurred_at
    )
  end

  @doc "Records a known file operation and preserves its original public log prose."
  @spec log_file(EditorState.t(), String.t(), String.t(), String.t() | nil) :: EditorState.t()
  def log_file(state, operation, public_text, "/" <> _rest = path) do
    Log.info_recorded(:editor, public_text)
    record_file(state, operation, path)
  end

  def log_file(state, _operation, public_text, _unavailable) do
    Log.info(:editor, public_text)
    state
  end

  @doc "Records private authority from an exact absolute path captured by a local operation."
  @spec record_file(EditorState.t(), String.t(), String.t() | nil) :: EditorState.t()
  def record_file(state, operation, "/" <> _rest = path) do
    if Log.effective_level(:editor) in [:debug, :info] do
      append(state, operation <> ": " <> Path.basename(path), :info, :editor, path, nil)
    else
      state
    end
  end

  def record_file(state, _operation, _path), do: state

  @doc "Projects the tracked buffer's save event into the editor's local history."
  @spec record_save(EditorState.t(), Minga.Events.BufferEvent.t()) :: EditorState.t()
  def record_save(state, %Minga.Events.BufferEvent{author: :you, save_origin: :auto, path: path}) do
    path = Path.expand(path)
    append(state, "Auto-saved: " <> Path.basename(path), :info, :editor, path, nil)
  end

  def record_save(state, %Minga.Events.BufferEvent{author: :you, path: path}) do
    record_file(state, "Saved", path)
  end

  def record_save(state, %Minga.Events.BufferEvent{}), do: state

  @spec output_subsystem(atom() | nil, MessageStore.subsystem()) :: MessageStore.subsystem()
  defp output_subsystem(subsystem, _fallback)
       when subsystem in [:editor, :lsp, :parser, :git, :render, :agent, :zig, :gui],
       do: subsystem

  defp output_subsystem(_subsystem, fallback), do: fallback

  @spec append(
          EditorState.t(),
          String.t(),
          MessageStore.level(),
          MessageStore.subsystem(),
          String.t() | nil,
          DateTime.t() | nil
        ) :: EditorState.t()
  defp append(state, text, level, subsystem, source, occurred_at) do
    render = Render.append_message(state.render, text, level, subsystem, source, occurred_at)
    state = %{state | render: render}

    case Runtime.state(state.shell_runtime) do
      %ShellState{} = shell ->
        case ShellState.output_appended(shell, render.message_store) do
          ^shell ->
            state

          next ->
            %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, next)}
        end

      _other ->
        state
    end
  end

  @doc """
  Returns the appropriate log prefix for the frontend type.
  """
  @spec frontend_prefix(EditorState.t()) :: String.t()
  def frontend_prefix(%{frontend: %{capabilities: %{frontend_type: :native_gui}}}), do: "GUI"
  def frontend_prefix(%{capabilities: %{frontend_type: :native_gui}}), do: "GUI"
  def frontend_prefix(_state), do: "ZIG"
end
