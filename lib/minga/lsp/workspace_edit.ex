defmodule Minga.LSP.WorkspaceEdit do
  @moduledoc """
  Validates an LSP WorkspaceEdit without losing its document contracts.

  Parsing is effect-free. Unsupported resource operations and malformed outer data fail the whole parse so callers can reject them before opening or changing any file.
  """

  alias Minga.LSP.SyncServer
  alias Minga.LSP.WorkspaceEdit.Document

  @type error ::
          :invalid_workspace_edit
          | :invalid_document_change
          | :invalid_text_edit
          | :unsupported_resource_operation

  @doc "Parses a WorkspaceEdit into ordered per-document values."
  @spec parse(map()) :: {:ok, [Document.t()]} | {:error, error()}
  def parse(%{"documentChanges" => changes}) when is_list(changes),
    do: parse_documents(changes, &parse_document_change/1, [])

  def parse(%{"documentChanges" => _}), do: {:error, :invalid_workspace_edit}

  def parse(%{"changes" => changes}) when is_map(changes) do
    changes
    |> Enum.sort_by(fn {uri, _edits} -> uri end)
    |> parse_documents(fn {uri, edits} -> build_document(uri, nil, edits) end, [])
  end

  def parse(%{"changes" => _}), do: {:error, :invalid_workspace_edit}
  def parse(edit) when is_map(edit) and map_size(edit) == 0, do: {:ok, []}
  def parse(_), do: {:error, :invalid_workspace_edit}

  @spec parse_documents(
          [term()],
          (term() -> {:ok, Document.t()} | {:error, error()}),
          [Document.t()]
        ) :: {:ok, [Document.t()]} | {:error, error()}
  defp parse_documents([], _parse_one, documents), do: {:ok, Enum.reverse(documents)}

  defp parse_documents([entry | rest], parse_one, documents) do
    with {:ok, document} <- parse_one.(entry) do
      parse_documents(rest, parse_one, [document | documents])
    end
  end

  @spec parse_document_change(term()) :: {:ok, Document.t()} | {:error, error()}
  defp parse_document_change(%{"kind" => kind}) when kind in ["create", "rename", "delete"],
    do: {:error, :unsupported_resource_operation}

  defp parse_document_change(%{
         "textDocument" => %{"uri" => uri} = text_document,
         "edits" => edits
       }) do
    build_document(uri, Map.get(text_document, "version"), edits)
  end

  defp parse_document_change(_), do: {:error, :invalid_document_change}

  @spec build_document(term(), term(), term()) :: {:ok, Document.t()} | {:error, error()}
  defp build_document(uri, version, edits)
       when is_binary(uri) and is_list(edits) and
              (is_nil(version) or (is_integer(version) and version >= 0)) do
    if Enum.all?(edits, &valid_text_edit?/1) do
      {:ok,
       %Document{uri: uri, path: SyncServer.uri_to_path(uri), version: version, edits: edits}}
    else
      {:error, :invalid_text_edit}
    end
  end

  defp build_document(_uri, _version, _edits), do: {:error, :invalid_document_change}

  @spec valid_text_edit?(term()) :: boolean()
  defp valid_text_edit?(%{
         "range" => %{
           "start" => %{"line" => start_line, "character" => start_character},
           "end" => %{"line" => end_line, "character" => end_character}
         },
         "newText" => new_text
       }) do
    valid_position?(start_line, start_character) and valid_position?(end_line, end_character) and
      is_binary(new_text)
  end

  defp valid_text_edit?(_), do: false

  @spec valid_position?(term(), term()) :: boolean()
  defp valid_position?(line, character),
    do: is_integer(line) and line >= 0 and is_integer(character) and character >= 0
end
