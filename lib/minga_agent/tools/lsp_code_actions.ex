defmodule MingaAgent.Tools.LspCodeActions do
  @moduledoc """
  Agent tool that discovers and applies LSP code actions.

  Code actions include quickfixes (add missing import, fix typo),
  refactorings (extract function, inline variable), and source actions
  (organize imports, fix all). The agent can list available actions and
  optionally apply one by title or index.

  Listing is not destructive; applying is destructive (requires approval).

  Part of epic #1241. See #1246.
  """

  alias MingaAgent.Tool.Context, as: ToolContext
  alias MingaAgent.Tools.LspBridge
  alias MingaAgent.Tools.WorkspaceEditApplier
  alias Minga.Diagnostics
  alias Minga.LSP.Client
  alias Minga.LSP.WorkspaceEdit

  @doc """
  Lists or applies code actions at the given file position.

  When `apply` is nil, lists available actions. When `apply` is a string
  (action title) or integer (1-indexed position), applies that action
  through `context`. An action whose workspace edit names any file outside
  the context's project root is refused whole.

  Line is 0-indexed.
  """
  @spec execute(ToolContext.t(), String.t(), non_neg_integer(), keyword()) ::
          {:ok, String.t()} | {:error, String.t()}
  def execute(%ToolContext{} = context, path, line, opts \\ [])
      when is_binary(path) and is_integer(line) do
    abs_path = Path.expand(path)
    col = Keyword.get(opts, :col, 0)
    apply_action = Keyword.get(opts, :apply, nil)

    case LspBridge.document_for_path(abs_path) do
      {:ok, document} -> do_code_actions(document, context, path, line, col, apply_action)
      {:error, reason} -> {:error, reason}
    end
  end

  @spec do_code_actions(
          LspBridge.document(),
          ToolContext.t(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          term()
        ) ::
          {:ok, String.t()} | {:error, String.t()}
  defp do_code_actions(%{client: client} = document, context, path, line, col, apply_action) do
    encoding = Client.encoding(client)
    fetch = fn -> fetch_actions(document, line, col, encoding) end

    case fetch.() do
      {:ok, [], _observed} ->
        {:ok, "No code actions available at #{Path.basename(path)}:#{line + 1}"}

      {:ok, actions, observed} ->
        if apply_action do
          apply_selected_action(
            {document, encoding, fetch},
            actions,
            apply_action,
            observed,
            context
          )
        else
          {:ok, format_actions(path, line, actions)}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ── Private: fetch ─────────────────────────────────────────────────────────

  @spec fetch_actions(
          LspBridge.document(),
          non_neg_integer(),
          non_neg_integer(),
          Minga.LSP.PositionEncoding.encoding()
        ) ::
          {:ok, [map()], Client.workspace_baselines()} | {:error, String.t()}
  defp fetch_actions(%{uri: uri} = document, line, col, encoding) do
    diagnostics = diagnostics_at_line(uri, line)

    request =
      LspBridge.request_workspace_edit(
        document,
        "textDocument/codeAction",
        line,
        col,
        encoding,
        fn position ->
          %{
            "textDocument" => %{"uri" => uri},
            "range" => %{"start" => position, "end" => position},
            "context" => %{"diagnostics" => diagnostics}
          }
        end
      )

    case request do
      {:ok, nil, observed} -> {:ok, [], observed}
      {:ok, actions, observed} when is_list(actions) -> {:ok, actions, observed}
      {:error, :timeout} -> {:error, "Code actions request timed out"}
      {:error, error} -> {:error, "Code actions request failed: #{inspect(error)}"}
    end
  end

  @spec diagnostics_at_line(String.t(), non_neg_integer()) :: [map()]
  defp diagnostics_at_line(uri, line) do
    uri
    |> Diagnostics.on_line(line)
    |> Enum.map(fn diag ->
      %{
        "range" => %{
          "start" => %{"line" => diag.range.start_line, "character" => diag.range.start_col},
          "end" => %{"line" => diag.range.end_line, "character" => diag.range.end_col}
        },
        "message" => diag.message,
        "severity" => severity_to_lsp(diag.severity)
      }
    end)
  end

  # ── Private: format ────────────────────────────────────────────────────────

  @spec format_actions(String.t(), non_neg_integer(), [map()]) :: String.t()
  defp format_actions(path, line, actions) do
    header =
      "#{Enum.count(actions)} code action#{if Enum.count(actions) == 1, do: "", else: "s"} at #{Path.basename(path)}:#{line + 1}:"

    details =
      actions
      |> Enum.with_index(1)
      |> Enum.map(fn {action, idx} ->
        title = Map.get(action, "title", "Untitled")
        kind = Map.get(action, "kind", "")
        kind_str = if kind != "", do: " [#{kind}]", else: ""
        preferred = if Map.get(action, "isPreferred", false), do: " ★", else: ""
        "  #{idx}. #{title}#{kind_str}#{preferred}"
      end)

    hint =
      "\nTo apply an action, call code_actions again with apply set to the action number or title."

    Enum.join([header | details], "\n") <> hint
  end

  # ── Private: apply ─────────────────────────────────────────────────────────

  @typep fetch :: (-> {:ok, [map()], Client.workspace_baselines()} | {:error, String.t()})
  @typep request :: {LspBridge.document(), Minga.LSP.PositionEncoding.encoding(), fetch()}

  @spec apply_selected_action(
          request(),
          [map()],
          String.t() | integer(),
          Client.workspace_baselines(),
          ToolContext.t()
        ) ::
          {:ok, String.t()} | {:error, String.t()}
  defp apply_selected_action(
         {%{client: client, uri: uri}, encoding, fetch},
         actions,
         selection,
         observed,
         context
       ) do
    case find_action(actions, selection) do
      nil ->
        {:error, "No matching code action found for #{inspect(selection)}"}

      offer ->
        action = resolve_edit(client, offer)

        primary = {uri, Map.fetch!(observed, uri)}
        command = Map.get(action, "command")
        replay = fn -> replay_selected_action(fetch, primary, offer, actions, client, command) end

        do_apply_action(client, action, observed, encoding, replay, context)
    end
  end

  @spec replay_selected_action(
          fetch(),
          {String.t(), Client.OpenDocument.t()},
          map(),
          [map()],
          pid(),
          term()
        ) :: {:ok, map(), Client.workspace_baselines()} | {:error, String.t()}
  defp replay_selected_action(fetch, {uri, primary}, offer, actions, client, command) do
    with {:ok, new_actions, fresh} <- fetch.(),
         ^primary <- Map.fetch!(fresh, uri),
         {:ok, new_offer} <- same_offer(offer, actions, new_actions),
         %{"edit" => edit} = resolved when is_map(edit) <- resolve_edit(client, new_offer),
         ^command <- Map.get(resolved, "command") do
      {:ok, edit, fresh}
    else
      _changed ->
        {:error,
         "The code action changed or is ambiguous. No edits were made. Rerun code actions."}
    end
  end

  @spec find_action([map()], String.t() | integer()) :: map() | nil
  defp find_action(actions, index) when is_integer(index) and index > 0 do
    Enum.at(actions, index - 1)
  end

  defp find_action(actions, title) when is_binary(title) do
    Enum.find(actions, fn a ->
      String.downcase(Map.get(a, "title", "")) == String.downcase(title)
    end)
  end

  defp find_action(_actions, _), do: nil

  @spec same_offer(map(), [map()], [map()]) :: {:ok, map()} | :ambiguous
  defp same_offer(offer, initial, fresh) do
    # The offer locator is not its mutable list position, resolver data, or edit response.
    identity = Map.drop(offer, ["edit", "data"])
    matches? = &(Map.drop(&1, ["edit", "data"]) == identity)

    with [_offer] <- Enum.filter(initial, matches?),
         [new_offer] <- Enum.filter(fresh, matches?) do
      {:ok, new_offer}
    else
      _ -> :ambiguous
    end
  end

  @spec resolve_edit(pid(), map()) :: map()
  defp resolve_edit(client, action) do
    if Map.get(action, "edit"), do: action, else: resolve_action(client, action)
  end

  @typep replay_action :: (-> {:ok, map(), Client.workspace_baselines()} | {:error, String.t()})

  @spec do_apply_action(
          pid(),
          map(),
          Client.workspace_baselines(),
          Minga.LSP.PositionEncoding.encoding(),
          replay_action(),
          ToolContext.t()
        ) :: {:ok, String.t()} | {:error, String.t()}
  defp do_apply_action(client, action, observed, encoding, replay, context) do
    title = Map.get(action, "title", "code action")

    case Map.get(action, "edit") do
      nil ->
        # Action has a command but no edit; execute the command
        case Map.get(action, "command") do
          nil ->
            {:error, "Code action \"#{title}\" has no edit or command to apply"}

          command ->
            apply_command_action(client, command, title, context)
        end

      workspace_edit ->
        with {:ok, documents} <- parse_edit(workspace_edit),
             {:ok, result} <- apply_workspace_edit(documents, observed, encoding, replay, context) do
          finish_workspace_edit(client, action, title, result, context)
        end
    end
  end

  @spec parse_edit(map()) :: {:ok, [WorkspaceEdit.Document.t()]} | {:error, String.t()}
  defp parse_edit(edit) do
    case WorkspaceEdit.parse(edit) do
      {:ok, documents} ->
        {:ok, documents}

      {:error, reason} ->
        {:error, "Code action returned an invalid workspace edit: #{inspect(reason)}"}
    end
  end

  @spec apply_workspace_edit(
          [WorkspaceEdit.Document.t()],
          Client.workspace_baselines(),
          Minga.LSP.PositionEncoding.encoding(),
          replay_action(),
          ToolContext.t()
        ) ::
          {:ok, WorkspaceEditApplier.result()} | {:error, String.t()}
  defp apply_workspace_edit(documents, observed, encoding, fetch, context) do
    case WorkspaceEditApplier.apply(documents, observed, encoding, context) do
      {:recompute, replay} ->
        with {:ok, edit, fresh_observed} <- fetch.(),
             {:ok, fresh_documents} <- parse_edit(edit) do
          WorkspaceEditApplier.apply_replayed(
            fresh_documents,
            fresh_observed,
            replay,
            encoding,
            context
          )
        end

      result ->
        result
    end
  end

  @spec apply_command_action(pid(), map(), String.t(), ToolContext.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  defp apply_command_action(client, command, title, context) do
    case execute_command(client, command, context) do
      :ok -> {:ok, "Executed command: #{title}"}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec finish_workspace_edit(
          pid(),
          map(),
          String.t(),
          WorkspaceEditApplier.result(),
          ToolContext.t()
        ) ::
          {:ok, String.t()} | {:error, String.t()}
  defp finish_workspace_edit(client, action, title, %{edits: 0, errors: []}, context) do
    finish_workspace_edit_success(
      client,
      action,
      "Code action \"#{title}\": no edits to apply",
      context
    )
  end

  defp finish_workspace_edit(client, action, title, %{errors: []} = result, context) do
    summary = "Applied \"#{title}\": #{result.edits} edits across #{length(result.written)} files"

    finish_workspace_edit_success(
      client,
      action,
      Enum.join([summary | result.waits], "\n"),
      context
    )
  end

  defp finish_workspace_edit(_client, _action, title, result, _context) do
    {:error,
     "Failed to apply \"#{title}\": #{result.edits} edits across #{length(result.written)} files\n" <>
       Enum.join(result.waits ++ WorkspaceEditApplier.file_report(result), "\n")}
  end

  @spec finish_workspace_edit_success(pid(), map(), String.t(), ToolContext.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  defp finish_workspace_edit_success(client, action, success, context) do
    case Map.get(action, "command") do
      nil ->
        {:ok, success}

      command ->
        case execute_command(client, command, context) do
          :ok -> {:ok, success}
          {:error, reason} -> {:error, "#{success}, but #{reason}"}
        end
    end
  end

  @spec resolve_action(pid(), map()) :: map()
  defp resolve_action(client, action) do
    case LspBridge.request_sync(client, "codeAction/resolve", action) do
      {:ok, resolved} when is_map(resolved) -> resolved
      _ -> action
    end
  end

  @spec execute_command(pid(), map(), ToolContext.t()) :: :ok | {:error, String.t()}
  defp execute_command(client, %{"command" => cmd} = command, context) do
    params = %{"command" => cmd, "arguments" => Map.get(command, "arguments", [])}

    result =
      case context.session_invocation do
        {session, invocation} ->
          with {:ok, admission} <-
                 MingaAgent.Session.register_live_effect(
                   session,
                   invocation,
                   client,
                   :lsp_command
                 ) do
            Client.execute_admitted_command(client, params, admission, 10_000)
          end

        nil ->
          LspBridge.request_sync(client, "workspace/executeCommand", params, 10_000)
      end

    case result do
      {:ok, _result} ->
        :ok

      {:error, :timeout} ->
        {:error, "command \"#{cmd}\" timed out"}

      {:error, reason} when reason in [:stopped, :stale_invocation] ->
        {:error, "stopped before dispatching the language-server command"}

      {:error, error} ->
        {:error, "command \"#{cmd}\" failed: #{inspect(error)}"}
    end
  end

  defp execute_command(_client, _command, _context),
    do: {:error, "Code action command is invalid"}

  @spec severity_to_lsp(atom()) :: non_neg_integer()
  defp severity_to_lsp(:error), do: 1
  defp severity_to_lsp(:warning), do: 2
  defp severity_to_lsp(:info), do: 3
  defp severity_to_lsp(:hint), do: 4
end
