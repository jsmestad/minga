defmodule MingaEditor.LspLocationNavigation do
  @moduledoc "Moves to a file location before presenting it as a completed jump."

  alias Minga.Buffer
  alias Minga.Core.PositionEncoding
  alias MingaEditor.BufferActivation
  alias MingaEditor.Editing
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.HugeFile
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Session

  @typep failure :: :target_changed | {:could_not_open, String.t()}
  @typep check :: PositionEncoding.encoding() | {:matching_line, String.t()}
  @type result :: {:ok, State.t()} | {:error, failure(), State.t()}

  @doc """
  Jumps to a file location and reports any failure in the editor's notice area.

  For a captured search row, `{:matching_line, text}` checks the original
  line exactly (without LF, retaining any CR) and uses byte coordinates.
  """
  @spec open(State.t(), String.t(), Buffer.position(), check() | nil) :: State.t()
  def open(state, path, position, check) do
    case jump(state, path, position, check) do
      {:ok, state} -> state
      {:error, reason, state} -> NoticeWorkflow.publish(state, failure_message(reason))
    end
  end

  @doc "Moves to a location, leaving the original file focused if the open or move fails."
  @spec jump(State.t(), String.t(), Buffer.position(), check() | nil) :: result()
  def jump(state, path, position, check) do
    origin = Editing.record_jump_here(state)

    case acquire_target(state, path) do
      {:ok, buffer, acquired} ->
        case move_to_location(buffer, position, check) do
          :ok ->
            presented = present(origin, buffer)
            :ok = publish_staged_file(presented, buffer, path, acquired)
            {:ok, presented}

          {:error, _reason} ->
            {:error, :target_changed, release_rejected(state, buffer, path, acquired)}
        end

      {:error, _reason} ->
        {:error, {:could_not_open, path}, state}
    end
  end

  @doc "Returns a user-facing explanation for a destination failure."
  @spec failure_message(failure()) :: String.t()
  def failure_message(:target_changed), do: "Location target changed"
  def failure_message({:could_not_open, path}), do: "Could not open #{path}"

  @spec acquire_target(State.t(), String.t()) ::
          {:ok, pid(), :existing | :started} | {:error, term()}
  defp acquire_target(state, path) do
    case BufferRegistry.find_open_path_buffer(state, path) do
      nil -> acquire_file(state, path)
      buffer -> {:ok, buffer, :existing}
    end
  end

  @spec acquire_file(State.t(), String.t()) ::
          {:ok, pid(), :existing | :started} | {:error, term()}
  defp acquire_file(state, path) do
    options = state.interaction.options_server || Minga.Config.Options.default_server()

    case HugeFile.oversize(path, HugeFile.limit(options)) do
      :ok ->
        opts =
          [options_server: options, reuse_backing_file: true] ++ Session.swap_opts(state.session)

        Buffer.stage_existing_file(path, state.extension_surfaces.events_registry, opts)

      {:refuse, _, _} ->
        {:error, :file_too_large}
    end
  end

  @spec move_to_location(pid(), Buffer.position(), check() | nil) :: :ok | {:error, term()}
  defp move_to_location(buffer, position, nil), do: Buffer.move_to(buffer, position)

  defp move_to_location(buffer, {line, column}, check) do
    with %{lines: [text], version: version} <- Buffer.render_snapshot(buffer, line, 1),
         {:ok, byte_column} <- checked_byte_column(text, column, check),
         {:ok, _position} <- Buffer.move_to_if_version(buffer, version, {line, byte_column}) do
      :ok
    else
      %{lines: []} -> {:error, :line_out_of_range}
      {:error, _reason} = error -> error
    end
  catch
    :exit, reason -> {:error, reason}
  end

  @spec checked_byte_column(String.t(), non_neg_integer(), check()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  defp checked_byte_column(text, column, {:matching_line, text}),
    do: PositionEncoding.exact_byte_column(text, column, :utf8)

  defp checked_byte_column(_text, _column, {:matching_line, _expected}),
    do: {:error, :target_changed}

  defp checked_byte_column(text, column, encoding),
    do: PositionEncoding.exact_byte_column(text, column, encoding)

  @spec present(State.t(), pid()) :: State.t()
  defp present(state, buffer) do
    buffers = state.workspace.buffers

    state =
      case BufferRegistry.open_from_conversation(state, buffer, :positioned_cursor) do
        {:ok, opened} ->
          opened

        :not_from_conversation ->
          cond do
            buffers.active == buffer ->
              state

            buffer in buffers.list ->
              BufferActivation.activate(state, Buffers.switch_to_pid(buffers, buffer))

            true ->
              BufferRegistry.add_buffer(state, buffer)
          end
      end

    %{state | workspace: SessionState.mark_authoritative_scroll(state.workspace)}
  end

  @spec release_rejected(State.t(), pid(), String.t(), :existing | :started) :: State.t()
  defp release_rejected(state, _buffer, _path, :existing), do: state

  defp release_rejected(state, buffer, path, :started) do
    case Buffer.close_if_clean(buffer) do
      {:error, _reason} ->
        retained = BufferRegistry.retain_unplaced_file(state, buffer)
        :ok = publish_staged_file(retained, buffer, path, :started)
        retained

      _closed ->
        state
    end
  end

  @spec publish_staged_file(State.t(), pid(), String.t(), :existing | :started) :: :ok
  defp publish_staged_file(state, buffer, path, :started) do
    Buffer.publish_file_opened(
      buffer,
      path,
      :active_workspace,
      state.extension_surfaces.events_registry
    )
  end

  defp publish_staged_file(_state, _buffer, _path, :existing), do: :ok
end
