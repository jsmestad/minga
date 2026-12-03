defmodule MingaEditor.UI.Prompt.SaveAndRejectChange do
  @moduledoc """
  Confirms `SPC a d` in a buffer with unsaved edits: "Save <file> and reject the change? (y/n)" (ADR-0012, decision 6).

  A reject writes the file, and it must never write text you have not saved, so `y` saves first. `MingaEditor.Shell.Traditional.RejectWorkflow` drops the task's parked edits on the buffer, saves it through the normal save path, then rejects.
  """

  @behaviour MingaEditor.UI.Prompt.Handler

  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.RejectWorkflow
  alias MingaEditor.State, as: EditorState

  @impl true
  @spec label() :: String.t()
  def label, do: "Save the file and reject the change? (y/n)"

  @doc "The prompt for the file named `name`."
  @spec label(String.t()) :: String.t()
  def label(name), do: "Save #{name} and reject the change? (y/n)"

  @impl true
  @spec on_submit(String.t(), EditorState.t()) :: EditorState.t()
  def on_submit(_text, state),
    do: NoticeWorkflow.publish(state, "Nothing rejected. The original buffer is unavailable.")

  @impl true
  @spec on_submit(String.t(), EditorState.t(), map() | nil) :: EditorState.t()
  def on_submit(_text, state, %{buffer: _buffer, request: _request} = context),
    do: RejectWorkflow.confirm_change(state, context)

  def on_submit(text, state, _context), do: on_submit(text, state)
end
