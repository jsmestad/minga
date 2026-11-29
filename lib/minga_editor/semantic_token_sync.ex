defmodule MingaEditor.SemanticTokenSync do
  @moduledoc """
  Requests LSP semantic tokens, validates response identity, and stores accepted semantic layers.

  A buffer keeps its tokens while new ones are on their way: `MingaEditor.State.LSP.follow_buffer_change/4` carries them through each edit, and an accepted response replaces them line by line. They are dropped only when no request can be made, because the buffer has no file, no language server or no legend, so a server that went away leaves no tokens behind.

  An accepted response is converted where the text lives. This process gives each token an id in the layer's names and packs the tokens into one binary (`Minga.LSP.SemanticTokens.pack/2`); the buffer's process converts their columns to bytes of its lines (`Minga.Buffer.read_lines/3`) and returns one packed binary of per-line records, which is sliced here without copying.
  """

  alias Minga.Buffer
  alias Minga.Language.Highlight.LineSpans
  alias Minga.LSP.Client
  alias Minga.LSP.SemanticTokens
  alias Minga.LSP.SyncServer
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.LSP, as: LSPState

  @doc "Requests semantic tokens for the active buffer from the LSP server."
  @spec request_tokens(EditorState.t()) :: EditorState.t()
  def request_tokens(%EditorState{workspace: %{buffers: %{active: nil}}} = state), do: state

  def request_tokens(%EditorState{workspace: %{buffers: %{active: buffer}}} = state),
    do: request_tokens_for_buffer(state, buffer)

  @doc "Requests semantic tokens for a buffer and captures request-time identity."
  @spec request_tokens_for_buffer(EditorState.t(), pid()) :: EditorState.t()
  def request_tokens_for_buffer(%EditorState{} = state, buffer) when is_pid(buffer) do
    with {:ok, path, version} <- buffer_request_identity(buffer),
         client when is_pid(client) <- current_client(buffer),
         {_types, _mods} = legend <- safe_legend(client),
         encoding when encoding in [:utf8, :utf16, :utf32] <- safe_encoding(client) do
      ref = Client.request_semantic_tokens(client, SyncServer.path_to_uri(path))

      %{
        state
        | lsp:
            LSPState.track_semantic_tokens_request(
              state.lsp,
              ref,
              client,
              buffer,
              version,
              encoding,
              legend
            )
      }
    else
      _ -> %{state | lsp: LSPState.clear_semantic_tokens(state.lsp, buffer)}
    end
  end

  @doc "Handles a semantic token response using captured request identity."
  @spec handle_response(
          EditorState.t(),
          pid(),
          pid(),
          non_neg_integer(),
          Minga.LSP.PositionEncoding.encoding(),
          {[String.t()], [String.t()]},
          {:ok, map()} | {:error, term()} | term()
        ) :: EditorState.t()
  def handle_response(state, _client, _buffer, _version, _encoding, _legend, {:error, _}),
    do: state

  def handle_response(state, _client, _buffer, _version, _encoding, _legend, {:ok, nil}),
    do: state

  def handle_response(
        state,
        client,
        buffer,
        version,
        encoding,
        {types, mods},
        {:ok, %{"data" => data}}
      )
      when is_list(data) do
    if valid_data?(data) and current_client(buffer) == client do
      accept_tokens(state, buffer, version, encoding, SemanticTokens.decode(data, types, mods))
    else
      state
    end
  end

  def handle_response(state, _client, _buffer, _version, _encoding, _legend, _other), do: state

  # Accepted only while the buffer is still at the version the request captured. Only the packed tokens cross to the
  # buffer's process, and only one packed binary of records crosses back.
  defp accept_tokens(state, buffer, version, encoding, tokens) do
    {names, packed} = SemanticTokens.pack(tokens, layer_names(state.lsp, buffer))

    convert = fn line_count, line_at ->
      SemanticTokens.line_spans(packed, line_count, line_at, encoding)
    end

    case safe_read_lines(buffer, version, convert) do
      {:ok, records, sequence} ->
        lines = LineSpans.unpack(records)
        %{state | lsp: LSPState.accept_semantic_tokens(state.lsp, buffer, names, lines, sequence)}

      _stale_or_dead ->
        state
    end
  end

  # The names of the buffer's current layer, which a new result extends, so every id keeps its name.
  defp layer_names(lsp, buffer) do
    case Map.fetch(lsp.semantic_tokens, buffer) do
      {:ok, layer} -> layer.names
      :error -> {}
    end
  end

  defp buffer_request_identity(buffer) do
    with path when is_binary(path) <- Buffer.file_path(buffer),
         version when is_integer(version) and version >= 0 <- Buffer.version(buffer) do
      {:ok, path, version}
    else
      _ -> :error
    end
  catch
    :exit, _ -> :error
  end

  defp current_client(buffer) do
    case SyncServer.clients_for_buffer(buffer) do
      [client | _] when is_pid(client) -> client
      _ -> nil
    end
  end

  defp safe_legend(client) do
    Client.semantic_token_legend(client)
  catch
    :exit, _ -> nil
  end

  defp safe_encoding(client) do
    Client.encoding(client)
  catch
    :exit, _ -> nil
  end

  defp safe_read_lines(buffer, version, convert) do
    Buffer.read_lines(buffer, version, convert)
  catch
    :exit, _ -> :error
  end

  defp valid_data?(data),
    do: rem(length(data), 5) == 0 and Enum.all?(data, &(is_integer(&1) and &1 >= 0))
end
