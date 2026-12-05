defmodule MingaEditor.Commands.Diagnostics do
  @moduledoc """
  Commands for navigating diagnostics.

  `]e` jumps to the next diagnostic, `[e` to the previous.
  Both wrap around at buffer boundaries.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias Minga.Buffer.Cursor
  alias MingaEditor.Shell.Traditional.DiagnosticsDrawerWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias MingaEditor.UI.Picker.Sources.Diagnostics, as: DiagPickerSource
  alias MingaEditor.State, as: EditorState
  alias Minga.LSP.SyncServer

  @command_specs [
    {:next_diagnostic, "Jump to next diagnostic", true},
    {:prev_diagnostic, "Jump to previous diagnostic", true},
    {:diagnostic_list, "Open the diagnostics drawer", true},
    {:diagnostic_picker, "Show diagnostic list picker", true}
  ]

  @doc "Executes a diagnostic command."
  @spec execute(
          EditorState.t(),
          :next_diagnostic | :prev_diagnostic | :diagnostic_list | :diagnostic_picker
        ) :: EditorState.t()
  def execute(%{workspace: %{buffers: %{active: nil}}} = state, _cmd), do: state

  def execute(state, :diagnostic_list), do: DiagnosticsDrawerWorkflow.open(state)

  def execute(state, :diagnostic_picker), do: DiagPickerSource.open(state)

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :next_diagnostic) do
    navigate(state, buf, :next)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :prev_diagnostic) do
    navigate(state, buf, :prev)
  end

  @typep direction :: :next | :prev
  @spec navigate(EditorState.t(), pid(), direction()) :: EditorState.t()
  defp navigate(state, buf, direction) do
    file_path = Buffer.file_path(buf)

    case file_path do
      nil ->
        NoticeWorkflow.publish(state, "No file — no diagnostics")

      path ->
        uri = SyncServer.path_to_uri(path)
        {version, cursor} = Buffer.inspection_marker(buf)

        with {_, _} = position <- destination(Diagnostics.for_uri(uri), buf, cursor, direction),
             {:ok, _point} <- Buffer.move_to_if_version(buf, version, position) do
          %{
            state
            | workspace: MingaEditor.Session.State.mark_authoritative_scroll(state.workspace)
          }
        else
          nil -> NoticeWorkflow.publish(state, "No diagnostics")
          {:error, _reason} -> state
        end
    end
  end

  @spec destination([Diagnostic.t()], pid(), Diagnostic.position(), direction()) ::
          Diagnostic.position() | nil
  defp destination([], _buf, _cursor, _direction), do: nil

  defp destination(diagnostics, buf, {row, _} = cursor, direction) do
    count = Buffer.line_count(buf)

    # Only the cursor row and the next distinct row (including wraparound) can win.
    adjacent =
      for %{range: %{start_line: line}} <- diagnostics,
          line != row and line < count,
          reduce: nil do
        best -> nearer({line, 0}, best, {row, 0}, direction)
      end

    rows =
      case adjacent do
        nil -> [row]
        {other, _} -> [row, other]
      end

    lines = Buffer.lines_at(buf, rows)

    for diag <- diagnostics, line = diag.range.start_line, text = lines[line], reduce: nil do
      best ->
        content = if line + 1 < count, do: String.replace_suffix(text, "\r", ""), else: text
        {^line, byte} = Diagnostic.start_position(diag, content)
        nearer({line, Cursor.caret_column(content, byte)}, best, cursor, direction)
    end
  end

  @spec nearer(
          Diagnostic.position(),
          Diagnostic.position() | nil,
          Diagnostic.position(),
          direction()
        ) ::
          Diagnostic.position()
  defp nearer(position, nil, _cursor, _direction), do: position

  defp nearer(position, best, cursor, :next) do
    if {position <= cursor, position} < {best <= cursor, best}, do: position, else: best
  end

  defp nearer(position, best, cursor, :prev) do
    if {position < cursor, position} > {best < cursor, best}, do: position, else: best
  end

  commands(@command_specs)
end
