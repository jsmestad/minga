defmodule MingaEditor.RenderModel.UI.EditTimelineBuilder do
  @moduledoc false

  alias Minga.Buffer
  alias Minga.RenderModel.UI.EditTimeline
  alias MingaEditor.Agent.EditTimeline, as: EditTimelineState
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Window.Content

  @spec build(Context.t()) :: EditTimeline.t()
  def build(ctx) do
    timeline = get_timeline(ctx)

    if timeline != nil and mounted?(ctx) do
      build_visible(timeline, active_buffer_path(ctx))
    else
      build_hidden()
    end
  end

  @spec build_visible(EditTimelineState.t(), String.t() | nil) :: EditTimeline.t()
  defp build_visible(timeline, path) do
    entries = active_entries(timeline, path)
    viewing = active_viewing_index(timeline, path)

    first_ts =
      case entries do
        [%{timestamp: ts} | _] -> ts
        _ -> 0
      end

    timeline_entries = timeline_entries(entries, path, first_ts)

    %EditTimeline{
      visible?: true,
      generation: timeline.generation,
      viewing_index: viewing,
      entries: timeline_entries,
      files: file_entries(timeline, timeline_entries)
    }
  end

  @spec timeline_entries([EditTimelineState.Entry.t()], String.t() | nil, integer()) ::
          [EditTimeline.Entry.t()]
  defp timeline_entries(entries, path, first_timestamp) do
    entries
    |> Enum.take(255)
    |> Enum.reduce_while({[], 32_768}, fn entry, {projected, remaining} ->
      id = EditTimelineState.entry_id(path, entry)
      tool_bytes = byte_size(entry.tool_name)
      size = 8 + tool_bytes + byte_size(id)
      age = abs(entry.timestamp - first_timestamp)

      if size <= remaining and tool_bytes <= 255 and age <= 4_294_967_295 do
        item = %EditTimeline.Entry{
          entry_id: id,
          index: entry.index,
          tool_name: entry.tool_name,
          timestamp_delta: age
        }

        {:cont, {[item | projected], remaining - size}}
      else
        {:halt, {projected, remaining}}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  @spec build_hidden() :: EditTimeline.t()
  defp build_hidden do
    %EditTimeline{visible?: false}
  end

  @spec get_timeline(Context.t()) :: EditTimelineState.t() | nil
  defp get_timeline(%Context{
         workspace: %{
           agent_ui: %{
             edit_timeline:
               %EditTimelineState{entries: entries, recovered_files: recovered} = timeline
           }
         }
       })
       when map_size(entries) > 0 or map_size(recovered) > 0,
       do: timeline

  defp get_timeline(_ctx), do: nil

  @spec active_buffer_path(Context.t()) :: String.t() | nil
  defp active_buffer_path(%Context{workspace: %{buffers: %{active: buf}}}) when is_pid(buf) do
    Buffer.file_path(buf)
  catch
    :exit, _ -> nil
  end

  defp active_buffer_path(_ctx), do: nil

  @spec mounted?(Context.t()) :: boolean()
  defp mounted?(%Context{windows: windows}) do
    case Map.get(windows.map, windows.active) do
      %{content: content} -> Content.agent_chat?(content)
      _ -> false
    end
  end

  @spec active_entries(EditTimelineState.t(), String.t() | nil) :: [EditTimelineState.Entry.t()]
  defp active_entries(_timeline, nil), do: []
  defp active_entries(timeline, path), do: EditTimelineState.entries_for(timeline, path)

  @spec active_viewing_index(EditTimelineState.t(), String.t() | nil) :: non_neg_integer() | nil
  defp active_viewing_index(_timeline, nil), do: nil
  defp active_viewing_index(timeline, path), do: EditTimelineState.viewing_index(timeline, path)

  @spec file_entries(EditTimelineState.t(), [EditTimeline.Entry.t()]) :: [
          EditTimeline.FileEntry.t()
        ]
  defp file_entries(timeline, entries) do
    # The strip shares a 16-bit payload with entry history. The searchable
    # Changes picker retains access to paths that do not fit this frame.
    budget =
      Enum.reduce(entries, 65_535 - 9, fn entry, remaining ->
        remaining - 8 - byte_size(entry.tool_name) - byte_size(entry.entry_id)
      end)

    {files, _budget, _count} =
      timeline
      |> EditTimelineState.file_summaries()
      |> Enum.reduce_while({[], budget, 0}, fn
        _summary, {_, _, 255} = acc ->
          {:halt, acc}

        summary, {files, bytes, count} = acc ->
          size = 12 + byte_size(summary.path)

          if size <= bytes and summary.entry_count <= 255 do
            {:cont, {[file_entry(summary) | files], bytes - size, count + 1}}
          else
            {:cont, acc}
          end
      end)

    Enum.reverse(files)
  end

  @spec file_entry(EditTimelineState.file_summary()) :: EditTimeline.FileEntry.t()
  defp file_entry(summary) do
    %EditTimeline.FileEntry{
      path: summary.path,
      entry_count: summary.entry_count,
      lines_added: summary.lines_added,
      lines_removed: summary.lines_removed,
      review_status: summary.review_status
    }
  end
end
