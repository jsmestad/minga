defmodule MingaEditor.Commands.Formatting do
  @moduledoc """
  Buffer formatting command.

  Supports formatting via LSP (if available) or external formatters.
  Attempts LSP formatting first if the language server is ready and supports formatting.
  Falls back to configured external formatters if LSP is unavailable.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias Minga.Buffer.TextSnapshot
  alias Minga.LSP.TextEdit
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Effects.ExternalFormat
  alias MingaEditor.LSP.FormatLifecycle
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.ToolPrompts
  alias MingaEditor.Shell.Traditional.ToolPromptWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.OperationFeedback
  alias Minga.Tool.Recipe.Registry, as: RecipeRegistry
  alias Minga.LSP.Client
  alias Minga.LSP.SyncServer

  @typedoc "Internal editor state."
  @type state :: EditorState.t()
  @type format_commit_error :: :invalid_edits | :not_alive | :read_only | :stale
  @type application_quit_setup_failure ::
          {:formatter_not_found, String.t()}
          | {:lsp_request_rejected, atom()}
          | :scheduler_unavailable
          | {:scheduling_rejected, term()}

  @spec format_buffer(state()) :: state()
  def format_buffer(%{workspace: %{buffers: %{active: buf}}} = state) when is_pid(buf) do
    case try_lsp_format(state, buf, nil) do
      {:ok, state} ->
        state

      {:failed, _reason, state} ->
        state

      :not_available ->
        case start_external_format(state, buf, nil) do
          {:pending, state} ->
            state

          {:not_configured, filetype} ->
            NoticeWorkflow.publish(state, "No formatter configured for #{filetype}")

          {:failed, _reason, state} ->
            state
        end
    end
  end

  def format_buffer(state),
    do: NoticeWorkflow.publish(state, "No buffer to format")

  @spec format_for_save(state(), pid(), BufferManagement.save_continuation()) ::
          {:pending, state()} | {:ready, state()} | {:rejected, state()}
  def format_for_save(state, buf, continuation) when is_pid(buf) do
    case try_lsp_format(state, buf, continuation) do
      {:ok, state} ->
        {:pending, state}

      {:failed, _reason, state} ->
        {:rejected, BufferManagement.continue_after_format(state, continuation, :stale)}

      :not_available ->
        case start_external_format(state, buf, continuation) do
          {:pending, _state} = pending -> pending
          {:not_configured, _filetype} -> {:ready, state}
          {:failed, _reason, state} -> {:ready, state}
        end
    end
  end

  @doc "Starts format-on-save for native quit while preserving setup failures."
  @spec format_for_application_quit(state(), pid(), BufferManagement.save_continuation()) ::
          {:pending, state()}
          | {:not_configured, state()}
          | {:failed, application_quit_setup_failure(), state()}
  def format_for_application_quit(state, buf, continuation) when is_pid(buf) do
    case try_lsp_format(state, buf, continuation) do
      {:ok, state} ->
        {:pending, state}

      {:failed, _reason, _state} = failure ->
        failure

      :not_available ->
        case start_external_format(state, buf, continuation) do
          {:pending, _state} = pending -> pending
          {:not_configured, _filetype} -> {:not_configured, state}
          {:failed, _reason, _state} = failure -> failure
        end
    end
  end

  # ── LSP Formatting ────────────────────────────────────────────────────────

  @spec try_lsp_format(state(), pid(), BufferManagement.save_continuation() | nil) ::
          {:ok, state()} | {:failed, application_quit_setup_failure(), state()} | :not_available
  defp try_lsp_format(state, buf, continuation) when is_pid(buf) do
    buf
    |> SyncServer.clients_for_buffer()
    |> Enum.find_value(:not_available, fn client ->
      if supports_formatting?(client) do
        request_lsp_format(state, buf, client, continuation)
      end
    end)
  end

  @spec supports_formatting?(pid()) :: boolean()
  defp supports_formatting?(client) do
    provider = get_in(Client.capabilities(client), ["documentFormattingProvider"])
    is_map(provider) or provider == true
  catch
    :exit, _reason -> false
  end

  @spec request_lsp_format(
          state(),
          pid(),
          pid(),
          BufferManagement.save_continuation() | nil
        ) ::
          {:ok, state()} | {:failed, application_quit_setup_failure(), state()}
  defp request_lsp_format(state, buf, client, continuation) do
    state = cancel_buffer_format(state, buf)
    file_path = Buffer.file_path(buf)
    uri = SyncServer.path_to_uri(file_path)
    tab_width = Buffer.get_option(buf, :tab_width) || 2
    insert_spaces = Buffer.get_option(buf, :indent_with) != :tabs

    params = %{
      "textDocument" => %{"uri" => uri},
      "options" => %{"tabSize" => tab_width, "insertSpaces" => insert_spaces}
    }

    version =
      case continuation do
        {:save_after_format, ^buf, requested_version, _action} -> requested_version
        nil -> Buffer.version(buf)
      end

    case SyncServer.request_document(buf, client, version, "textDocument/formatting", params) do
      {:ok, ref, context} ->
        operation = FormatLifecycle.arm(context, ref, continuation)

        {:ok, %{state | lsp: (&LSPState.track_format(&1, operation)).(state.lsp)}}

      {:error, reason} ->
        state = NoticeWorkflow.publish(state, "Format request rejected: #{reason}")
        {:failed, {:lsp_request_rejected, reason}, state}
    end
  end

  @spec cancel_pending_format(state()) :: {:canceled, state()} | :none
  def cancel_pending_format(state) do
    case LSPState.newest_format(state.lsp) do
      nil ->
        :none

      operation ->
        state =
          %{state | lsp: (&LSPState.drop_format(&1, operation.ref)).(state.lsp)}

        FormatLifecycle.cancel(operation)
        state = continue_canceled_format(state, operation)
        {:canceled, state}
    end
  end

  @spec apply_lsp_edits(
          pid(),
          [map()],
          TextSnapshot.identity(),
          Minga.LSP.PositionEncoding.encoding()
        ) ::
          {:ok, non_neg_integer()} | {:error, format_commit_error()}
  def apply_lsp_edits(buf, [], {_path, version, _sequence} = identity, _encoding) do
    safely_commit(fn ->
      if Buffer.file_sync_revision(buf) == identity,
        do: {:ok, version},
        else: {:error, :stale}
    end)
  end

  def apply_lsp_edits(buf, edits, {path, version, sequence} = identity, encoding)
      when is_pid(buf) and is_list(edits) and encoding in [:utf8, :utf16, :utf32] do
    safely_commit(fn ->
      with %TextSnapshot{
             file_path: ^path,
             version: ^version,
             sequence: ^sequence,
             content: content
           } <- Buffer.text_snapshot(buf),
           {:ok, new_content} <- TextEdit.apply(content, edits, encoding) do
        Buffer.replace_content_if_snapshot(buf, identity, new_content, :formatter)
      else
        %TextSnapshot{} -> {:error, :stale}
        {:error, _reason} -> {:error, :invalid_edits}
      end
    end)
  end

  @spec cancel_buffer_format(state(), pid()) :: state()
  defp cancel_buffer_format(state, buffer) do
    case LSPState.format_for_buffer(state.lsp, buffer) do
      nil ->
        state

      operation ->
        state =
          %{state | lsp: (&LSPState.drop_format(&1, operation.ref)).(state.lsp)}

        FormatLifecycle.cancel(operation)
        continue_canceled_format(state, operation)
    end
  end

  defp continue_canceled_format(state, %{continuation: nil}), do: state

  defp continue_canceled_format(state, operation),
    do: BufferManagement.continue_after_format(state, operation.continuation, :canceled)

  # ── External Formatter ────────────────────────────────────────────────────

  @spec start_external_format(state(), pid(), BufferManagement.save_continuation() | nil) ::
          {:pending, state()}
          | {:not_configured, atom()}
          | {:failed, application_quit_setup_failure(), state()}
  defp start_external_format(state, buf, continuation) do
    filetype = Buffer.filetype(buf)

    case Minga.Editing.resolve_formatter(filetype, Buffer.file_path(buf)) do
      nil ->
        {:not_configured, filetype}

      spec ->
        command = spec |> String.split() |> List.first()

        if System.find_executable(command) do
          {state, operation_id} = start_external_format_operation(state, buf)
          schedule_external_format(state, buf, spec, operation_id, continuation)
        else
          state = maybe_prompt_formatter_install(state, command)
          {:failed, {:formatter_not_found, command}, state}
        end
    end
  end

  defp start_external_format_operation(state, buf) do
    resource = "buffer:" <> inspect(buf)

    {operation_feedback, operation} =
      OperationFeedback.start(
        state.feedback.operation_feedback,
        :external_format,
        resource,
        "Formatting…"
      )

    state = %{
      state
      | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
    }

    {state, operation.id}
  end

  @spec schedule_external_format(
          state(),
          pid(),
          Minga.Editing.Formatter.formatter_spec(),
          pos_integer(),
          BufferManagement.save_continuation() | nil
        ) ::
          {:pending, state()} | {:failed, application_quit_setup_failure(), state()}
  defp schedule_external_format(
         %{effect_scheduler: nil} = state,
         _buf,
         _spec,
         operation_id,
         _continuation
       ) do
    state = finish_format_setup_failure(state, operation_id, "Formatter scheduler unavailable")
    {:failed, :scheduler_unavailable, state}
  end

  defp schedule_external_format(state, buf, spec, operation_id, continuation) do
    # The formatter runs in the open project's root, the same root a config reload passes on.
    directory = state.workspace.file_tree.project_root
    request = ExternalFormat.request(buf, spec, operation_id, continuation, directory)

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _request_id, disposition} when disposition in [:queued, :running] ->
        {:pending, state}

      {:error, reason} ->
        state =
          finish_format_setup_failure(state, operation_id, "Format not scheduled: #{reason}")

        {:failed, {:scheduling_rejected, reason}, state}
    end
  end

  @spec finish_format_setup_failure(state(), pos_integer(), String.t()) :: state()
  defp finish_format_setup_failure(state, operation_id, message) do
    operation_feedback =
      OperationFeedback.finish(
        state.feedback.operation_feedback,
        operation_id,
        :error,
        message
      )

    %{state | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)}
  end

  @spec safely_commit((-> term())) :: term()
  defp safely_commit(fun) do
    fun.()
  catch
    :exit, _reason -> {:error, :not_alive}
  end

  # When the formatter binary is missing and a tool recipe exists for it,
  # queue a tool install prompt. Since this runs inside the Editor process,
  # we modify state directly instead of broadcasting an event.
  @spec maybe_prompt_formatter_install(state(), String.t()) :: state()
  defp maybe_prompt_formatter_install(state, command) do
    case RecipeRegistry.for_command(command) do
      nil ->
        NoticeWorkflow.publish(state, "Formatter not found: #{command}")

      recipe ->
        if ToolPromptWorkflow.skip?(state, recipe.name) do
          NoticeWorkflow.publish(state, "Formatter not found: #{command}")
        else
          queue_and_show_prompt(state, recipe.name)
        end
    end
  end

  @spec queue_and_show_prompt(state(), atom()) :: state()
  defp queue_and_show_prompt(%{workspace: %{editing: %{mode: :normal}}} = state, tool_name) do
    state = ToolPromptWorkflow.enqueue(state, tool_name)
    prompts = ToolPromptWorkflow.prompts(state)

    ms =
      ToolPromptWorkflow.confirm_state(ToolPrompts.queue(prompts), ToolPrompts.declined(prompts))

    %{
      state
      | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :tool_confirm, ms)
    }
  end

  defp queue_and_show_prompt(state, tool_name), do: ToolPromptWorkflow.enqueue(state, tool_name)

  command(:format_buffer, "Format buffer", requires_buffer: true, execute: &format_buffer/1)
end
