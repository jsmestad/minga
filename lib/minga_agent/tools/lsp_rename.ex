defmodule MingaAgent.Tools.LspRename do
  @moduledoc """
  Agent tool that performs semantic renames using LSP.

  Replaces dangerous find-and-replace with compiler-verified rename that
  knows every location that needs to change (including aliases, imports,
  re-exports) and nothing else. Catches false positives in comments,
  strings, and similarly-named variables.

  This tool is classified as destructive (requires approval) because it
  modifies multiple files.

  Part of epic #1241. See #1246.
  """

  alias MingaAgent.Tool.Context, as: ToolContext
  alias MingaAgent.Tools.LspBridge
  alias MingaAgent.Tools.WorkspaceEditApplier
  alias Minga.LSP.Client
  alias Minga.LSP.WorkspaceEdit

  @doc """
  Renames the symbol at the given position to `new_name`.

  Flow:
  1. `textDocument/prepareRename` validates the position is renameable
  2. `textDocument/rename` returns a WorkspaceEdit
  3. The edit is applied across all affected files through `context`, and refused whole if any file is outside its project root

  Line and column are 0-indexed.
  """
  @spec execute(ToolContext.t(), String.t(), non_neg_integer(), non_neg_integer(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def execute(%ToolContext{} = context, path, line, col, new_name)
      when is_binary(path) and is_integer(line) and is_integer(col) and is_binary(new_name) do
    abs_path = Path.expand(path)

    with {:ok, %{client: client} = document} <- LspBridge.document_for_path(abs_path),
         encoding = Client.encoding(client),
         {:ok, prepared} <- prepare_rename(document, abs_path, line, col, encoding) do
      fetch = fn -> rename_documents(document, line, col, new_name, encoding, prepared) end
      rename_from_offer(fetch, encoding, context, new_name)
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  @spec rename_from_offer(
          (-> {:ok, [WorkspaceEdit.Document.t()], Client.workspace_baselines()}
              | {:error, String.t()}),
          Minga.LSP.PositionEncoding.encoding(),
          ToolContext.t(),
          String.t()
        ) :: {:ok, String.t()} | {:error, String.t()}
  defp rename_from_offer(fetch, encoding, context, new_name) do
    with {:ok, documents, observed} <- fetch.(),
         {:ok, result} <- apply_rename(documents, observed, encoding, context, fetch) do
      finish_rename(result, new_name)
    end
  end

  @spec prepare_rename(
          LspBridge.document(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          Minga.LSP.PositionEncoding.encoding()
        ) ::
          {:ok, Client.workspace_baselines()} | {:error, String.t()}
  defp prepare_rename(%{uri: uri} = document, abs_path, line, col, encoding) do
    request =
      LspBridge.request_workspace_edit(
        document,
        "textDocument/prepareRename",
        line,
        col,
        encoding,
        fn position -> %{"textDocument" => %{"uri" => uri}, "position" => position} end
      )

    case request do
      {:ok, nil, _observed} ->
        {:error, "Cannot rename at this position (#{Path.basename(abs_path)}:#{line + 1}:#{col})"}

      {:ok, result, observed} when is_map(result) ->
        {:ok, observed}

      {:error, %{"message" => msg}} ->
        {:error, "Cannot rename: #{msg}"}

      {:error, :timeout} ->
        {:error, "Prepare rename request timed out"}

      {:error, error} ->
        {:error, "Prepare rename failed: #{inspect(error)}"}
    end
  end

  @spec do_rename(
          LspBridge.document(),
          non_neg_integer(),
          non_neg_integer(),
          String.t(),
          Minga.LSP.PositionEncoding.encoding()
        ) ::
          {:ok, map(), Client.workspace_baselines()} | {:error, String.t()}
  defp do_rename(%{uri: uri} = document, line, col, new_name, encoding) do
    request =
      LspBridge.request_workspace_edit(
        document,
        "textDocument/rename",
        line,
        col,
        encoding,
        fn position ->
          %{"textDocument" => %{"uri" => uri}, "position" => position, "newName" => new_name}
        end
      )

    case request do
      {:ok, nil, _observed} ->
        {:error, "Rename returned no edits"}

      {:ok, edit, observed} when is_map(edit) ->
        {:ok, edit, observed}

      {:error, %{"message" => msg}} ->
        {:error, "Rename failed: #{msg}"}

      {:error, :timeout} ->
        {:error, "Rename request timed out"}

      {:error, error} ->
        {:error, "Rename failed: #{inspect(error)}"}
    end
  end

  @spec rename_documents(
          LspBridge.document(),
          non_neg_integer(),
          non_neg_integer(),
          String.t(),
          Minga.LSP.PositionEncoding.encoding(),
          Client.workspace_baselines()
        ) ::
          {:ok, [WorkspaceEdit.Document.t()], Client.workspace_baselines()} | {:error, String.t()}
  defp rename_documents(%{uri: uri} = document, line, col, name, encoding, prepared) do
    prepared_primary = Map.fetch!(prepared, uri)

    with {:ok, workspace_edit, observed} <- do_rename(document, line, col, name, encoding),
         ^prepared_primary <- Map.fetch!(observed, uri),
         {:ok, documents} <- WorkspaceEdit.parse(workspace_edit) do
      {:ok, documents, observed}
    else
      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, reason} ->
        {:error, "Rename returned an invalid workspace edit: #{inspect(reason)}"}

      _changed ->
        {:error, "The file changed after prepare rename; no files were changed"}
    end
  end

  @spec apply_rename(
          [WorkspaceEdit.Document.t()],
          Client.workspace_baselines(),
          Minga.LSP.PositionEncoding.encoding(),
          ToolContext.t(),
          (-> {:ok, [WorkspaceEdit.Document.t()], Client.workspace_baselines()}
              | {:error, String.t()})
        ) :: {:ok, WorkspaceEditApplier.result()} | {:error, String.t()}
  defp apply_rename(documents, observed, encoding, context, fetch) do
    case WorkspaceEditApplier.apply(documents, observed, encoding, context) do
      {:recompute, replay} ->
        case fetch.() do
          {:ok, fresh_documents, fresh_observed} ->
            WorkspaceEditApplier.apply_replayed(
              fresh_documents,
              fresh_observed,
              replay,
              encoding,
              context
            )

          {:error, reason} ->
            {:error, "#{reason}. Rerun rename."}
        end

      result ->
        result
    end
  end

  @spec finish_rename(WorkspaceEditApplier.result(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  defp finish_rename(result, new_name) do
    file_count = length(result.written)
    edit_count = result.edits

    case {edit_count, result.errors} do
      {0, []} ->
        {:error, "Rename returned no edits to apply"}

      {_count, []} ->
        {:ok,
         Enum.join(
           [
             "Renamed to `#{new_name}` across #{file_count} file#{if file_count == 1, do: "", else: "s"} (#{edit_count} edits)"
             | result.waits
           ],
           "\n"
         )}

      {_count, _errors} ->
        {:error,
         "Failed to rename to `#{new_name}`: #{edit_count} edits across #{file_count} files\n" <>
           Enum.join(result.waits ++ WorkspaceEditApplier.file_report(result), "\n")}
    end
  end
end
