defmodule MingaEditor.State.LSP.SemanticRequests do
  @moduledoc """
  Where each buffer's semantic token request stands, so only the answer for the newest text a server holds is painted (#4483).

  For each buffer this keeps the latest synced state its language server announced (`Minga.LSP.DocumentSyncedEvent`): the `Minga.LSP.DocumentContext` naming the text the server holds, by buffer change sequence, and the server's token legend. Beside it is the phase of the one request for that state:

  * `:due`: the state is not requested yet. A buffer a window shows requests it at once; a hidden buffer requests it when it is shown.
  * `{:requested, ref}`: the request is with the client.
  * `{:converting, ref, names}`: the answer arrived and the buffer's process is converting it at the state's change sequence; `names` are the capture names the converted records index.
  * `:settled`: nothing more will come for this state. It was converted, the server failed it, or the buffer changed past it.

  A newer synced state replaces the old one in any phase, so an answer for older text, or from a client that was replaced, matches no phase and is dropped. A buffer change past the synced state settles it: its answer could only describe text the buffer has left, and the server is sent that change and announces the state that follows it. Requests are correlated by reference only; `Minga.Buffer.version/1` repeats after an undo and identifies nothing here.

  The transitions are pure. `MingaEditor.SemanticTokenSync` sends the requests, cancellations and conversions they ask for.
  """

  alias Minga.Buffer.ChangeLog
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.DocumentSyncedEvent

  defstruct buffers: %{}, refs: %{}

  @typedoc "Where the request for a buffer's latest synced state stands."
  @type phase ::
          :due | {:requested, reference()} | {:converting, reference(), tuple()} | :settled

  @typedoc "A buffer's latest synced state, its server's legend, and the phase of its request."
  @type entry :: %{
          context: DocumentContext.t(),
          legend: DocumentSyncedEvent.legend() | nil,
          phase: phase()
        }

  @typedoc "A request the client still holds and no one will read: cancel it there."
  @type cancel :: {:cancel, client :: pid(), reference()} | :none

  @type t :: %__MODULE__{
          buffers: %{pid() => entry()},
          refs: %{reference() => pid()}
        }

  @doc "Returns no requests."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Records the latest synced state of a buffer's document, named by `context`, with its server's `legend`.

  It replaces the buffer's previous state in any phase and becomes `:due`; a request the client still holds for the previous state is returned for cancellation. The same state announced again changes nothing.
  """
  @spec synced(t(), DocumentContext.t(), DocumentSyncedEvent.legend() | nil) :: {t(), cancel()}
  def synced(%__MODULE__{} = requests, %DocumentContext{buffer: buffer} = context, legend) do
    case Map.fetch(requests.buffers, buffer) do
      {:ok, %{context: ^context, legend: ^legend}} ->
        {requests, :none}

      {:ok, entry} ->
        {dropped, cancel} = drop_phase(requests, entry)
        {put_entry(dropped, buffer, context, legend, :due), cancel}

      :error ->
        {put_entry(requests, buffer, context, legend, :due), :none}
    end
  end

  @doc """
  Returns the state to request for `buffer`, when its latest synced state is `:due` and its server offers semantic tokens.
  """
  @spec due(t(), pid()) :: {:ok, DocumentContext.t()} | :not_due
  def due(%__MODULE__{} = requests, buffer) do
    case Map.fetch(requests.buffers, buffer) do
      {:ok, %{phase: :due, legend: {_types, _mods}, context: context}} -> {:ok, context}
      _other -> :not_due
    end
  end

  @doc "Records that the due state of `buffer` was requested under `ref`."
  @spec requested(t(), pid(), reference()) :: t()
  def requested(%__MODULE__{} = requests, buffer, ref) when is_reference(ref) do
    case Map.fetch(requests.buffers, buffer) do
      {:ok, %{phase: :due} = entry} ->
        %{
          requests
          | buffers: Map.put(requests.buffers, buffer, %{entry | phase: {:requested, ref}}),
            refs: Map.put(requests.refs, ref, buffer)
        }

      _other ->
        requests
    end
  end

  @doc """
  Finds the request an answer under `ref` belongs to: its buffer, the state it was made for and the server's legend.

  Only the request a buffer is waiting for matches. An answer for a superseded or settled request is `:unknown`.
  """
  @spec fetch_requested(t(), reference()) ::
          {:ok, pid(), DocumentContext.t(), DocumentSyncedEvent.legend()} | :unknown
  def fetch_requested(%__MODULE__{} = requests, ref) when is_reference(ref) do
    with {:ok, buffer} <- Map.fetch(requests.refs, ref),
         {:ok, %{phase: {:requested, ^ref}, context: context, legend: legend}} <-
           Map.fetch(requests.buffers, buffer) do
      {:ok, buffer, context, legend}
    else
      _unknown -> :unknown
    end
  end

  @doc "Records that the answer under `ref` is being converted in the buffer's process into records indexing `names`."
  @spec converting(t(), reference(), tuple()) :: t()
  def converting(%__MODULE__{} = requests, ref, names) when is_tuple(names) do
    update_requested(requests, ref, &{:converting, &1, names})
  end

  @doc "Settles the request under `ref` without a result: the server failed it or sent nothing usable."
  @spec settle(t(), reference()) :: t()
  def settle(%__MODULE__{} = requests, ref),
    do: update_requested(requests, ref, fn _ref -> :settled end)

  @doc """
  Takes the conversion under `ref`: the capture names its records index and the change sequence of the text they describe.

  Only the conversion a buffer is waiting for matches; it settles.
  """
  @spec converted(t(), reference()) ::
          {:ok, pid(), tuple(), ChangeLog.sequence(), t()} | :unknown
  def converted(%__MODULE__{} = requests, ref) when is_reference(ref) do
    with {:ok, buffer} <- Map.fetch(requests.refs, ref),
         {:ok, %{phase: {:converting, ^ref, names}, context: context} = entry} <-
           Map.fetch(requests.buffers, buffer) do
      requests = %{
        requests
        | buffers: Map.put(requests.buffers, buffer, %{entry | phase: :settled}),
          refs: Map.delete(requests.refs, ref)
      }

      {:ok, buffer, names, context.buffer_sequence, requests}
    else
      _unknown -> :unknown
    end
  end

  @doc """
  Follows a change of `buffer` to change sequence `sequence`.

  A change past the buffer's synced state settles it: an answer for that state describes text the buffer has left. A request the client still holds for it is returned for cancellation.
  """
  @spec buffer_changed(t(), pid(), ChangeLog.sequence()) :: {t(), cancel()}
  def buffer_changed(%__MODULE__{} = requests, buffer, sequence) when is_integer(sequence) do
    case Map.fetch(requests.buffers, buffer) do
      {:ok, %{phase: phase, context: %{buffer_sequence: synced}} = entry}
      when phase != :settled and sequence > synced ->
        {dropped, cancel} = drop_phase(requests, entry)
        {put_entry(dropped, buffer, entry.context, entry.legend, :settled), cancel}

      _behind_or_settled ->
        {requests, :none}
    end
  end

  @doc "Forgets a buffer. A request the client still holds for it is returned for cancellation."
  @spec forget(t(), pid()) :: {t(), cancel()}
  def forget(%__MODULE__{} = requests, buffer) do
    case Map.pop(requests.buffers, buffer) do
      {nil, _buffers} ->
        {requests, :none}

      {entry, buffers} ->
        drop_phase(%{requests | buffers: buffers}, entry)
    end
  end

  @doc "Returns whether a buffer has a synced state recorded."
  @spec tracked?(t(), pid()) :: boolean()
  def tracked?(%__MODULE__{} = requests, buffer), do: Map.has_key?(requests.buffers, buffer)

  @doc "Returns the buffers whose latest synced state came from `client`."
  @spec buffers_of_client(t(), pid()) :: [pid()]
  def buffers_of_client(%__MODULE__{} = requests, client),
    do: for({buffer, %{context: %{client: ^client}}} <- requests.buffers, do: buffer)

  # Drops the reference of an entry's phase.
  # Only a request the client still holds needs cancelling there; a conversion's answer already arrived.
  @spec drop_phase(t(), entry()) :: {t(), cancel()}
  defp drop_phase(requests, %{phase: {:requested, ref}, context: context}),
    do: {%{requests | refs: Map.delete(requests.refs, ref)}, {:cancel, context.client, ref}}

  defp drop_phase(requests, %{phase: {:converting, ref, _names}}),
    do: {%{requests | refs: Map.delete(requests.refs, ref)}, :none}

  defp drop_phase(requests, %{phase: phase}) when phase in [:due, :settled], do: {requests, :none}

  @spec put_entry(t(), pid(), DocumentContext.t(), DocumentSyncedEvent.legend() | nil, phase()) ::
          t()
  defp put_entry(requests, buffer, context, legend, phase),
    do: %{
      requests
      | buffers:
          Map.put(requests.buffers, buffer, %{context: context, legend: legend, phase: phase})
    }

  # Moves the request a buffer is waiting for under `ref` to the phase `next` makes of the reference.
  @spec update_requested(t(), reference(), (reference() -> phase())) :: t()
  defp update_requested(requests, ref, next) do
    with {:ok, buffer} <- Map.fetch(requests.refs, ref),
         {:ok, %{phase: {:requested, ^ref}} = entry} <- Map.fetch(requests.buffers, buffer) do
      phase = next.(ref)
      refs = if phase == :settled, do: Map.delete(requests.refs, ref), else: requests.refs

      %{
        requests
        | buffers: Map.put(requests.buffers, buffer, %{entry | phase: phase}),
          refs: refs
      }
    else
      _unknown -> requests
    end
  end
end
