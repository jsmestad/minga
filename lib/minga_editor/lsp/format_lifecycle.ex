defmodule MingaEditor.LSP.FormatLifecycle do
  @moduledoc "Coordinates timers and LSP cancellation for formatting operations."

  alias Minga.LSP.Client
  alias Minga.LSP.DocumentContext
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.State.LSP.FormatOperation

  @spinner_delay 100
  @cancel_delay 1_000
  @timeout 5_000

  @doc "Arms Editor feedback timers and builds one operation value."
  @spec arm(DocumentContext.t(), reference(), BufferManagement.save_continuation() | nil) ::
          FormatOperation.t()
  def arm(%DocumentContext{buffer_file_path: path} = context, ref, continuation)
      when is_binary(path) and is_reference(ref) do
    identity = {path, context.buffer_revision, context.buffer_sequence}

    FormatOperation.new(
      client: context.client,
      ref: ref,
      buffer: context.buffer,
      identity: identity,
      encoding: context.encoding,
      continuation: continuation,
      spinner_timer: Process.send_after(self(), {:lsp_format_spinner, ref}, @spinner_delay),
      cancellable_timer:
        Process.send_after(self(), {:lsp_format_cancellable, ref}, @cancel_delay),
      timeout_timer: Process.send_after(self(), {:lsp_format_timeout, ref}, @timeout)
    )
  end

  @doc "Finishes Editor-owned timer lifecycle after a response."
  @spec finish(FormatOperation.t()) :: :ok
  def finish(%FormatOperation{} = operation) do
    Enum.each(FormatOperation.timer_refs(operation), &Process.cancel_timer/1)
  end

  @doc "Finishes timers and cancels the underlying LSP request."
  @spec cancel(FormatOperation.t()) :: :ok
  def cancel(%FormatOperation{} = operation) do
    finish(operation)
    Client.cancel_request(operation.client, operation.ref)
  end
end
