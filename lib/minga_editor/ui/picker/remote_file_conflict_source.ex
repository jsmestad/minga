defmodule MingaEditor.UI.Picker.RemoteFileConflictSource do
  @moduledoc "Picker source for resolving dirty remote file conflicts."

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Buffer
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item

  @type action :: :reload | :keep | :show_diff

  @impl true
  @spec title() :: String.t()
  def title, do: "Remote file changed"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{
        picker_ui: %{
          context: %{buffer: buffer, path: path, local_content: local, content: content}
        }
      })
      when is_pid(buffer) and is_binary(path) and is_binary(local) and is_binary(content) do
    [
      item(
        :reload,
        buffer,
        path,
        content,
        "Reload, discard my changes",
        "Replace the buffer with the agent's version"
      ),
      item(
        :keep,
        buffer,
        path,
        content,
        "Keep editing",
        "Keep local edits; save will check for conflicts"
      ),
      %Item{
        id: {:remote_conflict_diff, buffer, path, local, content},
        label: "Show diff",
        description: "Compare your unsaved text with the remote copy"
      }
    ]
  end

  def candidates(_ctx), do: []

  @impl true
  @spec on_select(Item.t(), EditorState.t()) :: EditorState.t()
  def on_select(%Item{id: {:remote_conflict, :reload, buffer, path, content}}, state) do
    Buffer.accept_saved_content(buffer, content)

    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
      state,
      "Reloaded #{Path.basename(path)} from remote"
    )
  catch
    :exit, reason ->
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "Remote reload failed: #{inspect(reason)}"
      )
  end

  def on_select(%Item{id: {:remote_conflict, :keep, _buffer, path, _content}}, state) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
      state,
      "Keeping local edits for #{Path.basename(path)}; save will check for conflicts"
    )
  end

  def on_select(%Item{id: {:remote_conflict_diff, buffer, path, local, remote}}, state) do
    if Buffer.file_path(buffer) == path do
      MingaEditor.Commands.Help.show_comparison(
        state,
        "Remote comparison for #{path}",
        local,
        remote
      )
    else
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "The remote file is no longer available"
      )
    end
  catch
    :exit, _reason ->
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "The remote file is no longer available"
      )
  end

  @spec item(action(), pid(), String.t(), String.t(), String.t(), String.t()) :: Item.t()
  defp item(action, buffer, path, content, label, description) do
    %Item{
      id: {:remote_conflict, action, buffer, path, content},
      label: label,
      description: description
    }
  end
end
