defmodule MingaEditor.UI.Picker.RemoteFileConflictSource do
  @moduledoc "Picker source for resolving dirty remote file conflicts."

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Buffer
  alias Minga.Buffer.TextSnapshot
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item

  @impl true
  @spec title() :: String.t()
  def title, do: "Remote file changed"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{
        picker_ui: %{
          context: %{
            buffer: buffer,
            snapshot: %TextSnapshot{file_path: path, content: local} = snapshot,
            content: content
          }
        }
      })
      when is_pid(buffer) and is_binary(path) and is_binary(local) and is_binary(content) do
    [
      %Item{
        id: {:remote_conflict_reload, buffer, TextSnapshot.identity(snapshot), content},
        label: "Reload, discard my changes",
        description: "Replace the buffer with the agent's version"
      },
      %Item{
        id: {:remote_conflict_keep, path},
        label: "Keep editing",
        description: "Keep local edits; save will check for conflicts"
      },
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
  def on_select(
        %Item{id: {:remote_conflict_reload, buffer, {path, _, _} = identity, content}},
        state
      ) do
    case Buffer.reload_if_offered(buffer, identity, content) do
      :ok ->
        NoticeWorkflow.publish(state, "Reloaded #{Path.basename(path)} from remote")

      {:error, :stale} ->
        NoticeWorkflow.publish(
          state,
          "The file changed again. Save again to review the current conflict."
        )

      {:error, reason} ->
        NoticeWorkflow.publish(state, "Remote reload failed: #{inspect(reason)}")
    end
  catch
    :exit, reason ->
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "Remote reload failed: #{inspect(reason)}"
      )
  end

  def on_select(%Item{id: {:remote_conflict_keep, path}}, state) do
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
end
