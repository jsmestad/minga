defmodule MingaEditor.Handlers.LspEventHandlerTest do
  @moduledoc """
  Handler tests for `MingaEditor.Handlers.LspEventHandler`.
  """

  # async: false because these tests register clients in the singleton LSP SyncServer ETS table
  # and exercise shell switching through the global shell registry.
  use ExUnit.Case, async: false

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Editing.Completion
  alias MingaEditor.CompletionHandling
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.CompletionTrigger
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Handlers.FileEventHandler
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Handlers.LspEventHandler
  alias MingaEditor.HoverPopup
  alias MingaEditor.Input.Hover
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.Renderer.{TextInteractionIndex, TextPresentation}
  alias MingaEditor.RenderModel.Window.{SourceOffsetMap, VisualRow}
  alias Minga.RenderModel.Window.Row
  alias MingaEditor.State.Render
  alias MingaEditor.Shell.Registry, as: ShellRegistry
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.CodeHoverWorkflow
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Workflow, as: ShellWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.State.LSP.FormatOperation
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Feedback
  alias MingaEditor.SignatureHelp
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Mouse
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.ModalOverlay.Completion, as: CompletionPayload
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.VimState
  alias MingaEditor.UI.Picker.CodeActionSource
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.Test.FakeShell
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  setup do
    ShellRegistry.reset_for_test()
    ShellRegistry.seed_builtin()

    :ok =
      ShellRegistry.register({:extension, :lsp_handler_fake_shell}, %{
        id: :fake,
        module: FakeShell,
        display_name: "Fake",
        description: "Fake shell",
        capabilities: [:tui]
      })

    on_exit(fn ->
      ShellRegistry.reset_for_test()
      ShellRegistry.seed_builtin()
    end)

    :ok
  end

  describe "handle/2" do
    test "scheduled code lens and inlay hint refresh uses the active buffer" do
      {state, inactive_path, active_path} = two_file_buffer_state()
      inactive_client = start_fake_lsp_client()
      active_client = start_fake_lsp_client()
      [inactive_buffer, active_buffer] = state.workspace.buffers.list
      register_lsp_client(inactive_buffer, inactive_client)
      register_lsp_client(active_buffer, active_client)

      {new_state, effects} = LspEventHandler.handle(state, :request_code_lens_and_inlay_hints)

      active_uri = Minga.LSP.SyncServer.path_to_uri(active_path)
      inactive_uri = Minga.LSP.SyncServer.path_to_uri(inactive_path)
      assert effects == []

      assert_receive {:lsp_request, "textDocument/codeLens",
                      %{"textDocument" => %{"uri" => ^active_uri}}, code_lens_caller,
                      code_lens_ref}

      assert_receive {:lsp_request, "textDocument/inlayHint",
                      %{
                        "textDocument" => %{"uri" => ^active_uri},
                        "range" => %{
                          "start" => %{"line" => request_top},
                          "end" => %{"line" => request_end}
                        }
                      }, inlay_hint_caller, inlay_hint_ref}

      assert code_lens_caller == self()
      assert inlay_hint_caller == self()
      version = Minga.Buffer.version(active_buffer)
      request_rows = request_end - request_top
      assert {request_top, request_rows} == {7, 9}

      assert LSPState.fetch_pending_request(new_state.lsp, code_lens_ref) ==
               {:ok, {:response, :code_lens, active_client, active_buffer, version, nil, nil}}

      assert LSPState.fetch_pending_request(new_state.lsp, inlay_hint_ref) ==
               {:ok,
                {:inlay_hint, active_client, active_buffer, version, nil, request_top,
                 request_rows}}

      refute_receive {:lsp_request, _, %{"textDocument" => %{"uri" => ^inactive_uri}}, _, _}
    end

    test "L06 and L08 producers capture current origin identity" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)

      cursor_kinds = [
        {&MingaEditor.LspActions.goto_definition/1, "textDocument/definition",
         {:definition, :utf16}},
        {&MingaEditor.LspActions.prepare_rename/1, "textDocument/prepareRename", :prepare_rename},
        {&MingaEditor.LspActions.selection_range/1, "textDocument/selectionRange",
         :selection_range},
        {&MingaEditor.LspActions.document_highlight/1, "textDocument/documentHighlight",
         :document_highlight}
      ]

      state =
        Enum.reduce(cursor_kinds, state, fn {producer, method, kind}, state ->
          state = producer.(state)
          assert_receive {:lsp_request, ^method, _params, _caller, ref}

          assert LSPState.fetch_pending_request(state.lsp, ref) ==
                   {:ok,
                    {:response, kind, client, buffer, Minga.Buffer.version(buffer), nil,
                     Minga.Buffer.cursor(buffer)}}

          state
        end)

      state = MingaEditor.LspActions.code_lens(state)
      assert_receive {:lsp_request, "textDocument/codeLens", _params, _caller, ref}

      assert LSPState.fetch_pending_request(state.lsp, ref) ==
               {:ok,
                {:response, :code_lens, client, buffer, Minga.Buffer.version(buffer), nil, nil}}

      state = MingaEditor.LspActions.inlay_hints(state)
      assert_receive {:lsp_request, "textDocument/inlayHint", params, _caller, ref}
      rows = params["range"]["end"]["line"] - params["range"]["start"]["line"]

      assert LSPState.fetch_pending_request(state.lsp, ref) ==
               {:ok,
                {:inlay_hint, client, buffer, Minga.Buffer.version(buffer), nil,
                 params["range"]["start"]["line"], rows}}
    end

    test "producer tracking ignores a response ref when origin buffer dies before version capture" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      monitor = Process.monitor(buffer)
      Process.exit(buffer, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^buffer, _}

      new_state = MingaEditor.LspActions.workspace_symbols(state, "query")

      assert_receive {:lsp_request, "workspace/symbol", _params, _caller, ref}
      assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
    end

    test "L08 producer sends nothing when origin buffer dies before capture completes" do
      path = tmp_lsp_path("dead-code-lens")
      File.write!(path, "dead\n")
      on_exit(fn -> File.rm(path) end)
      buffer = buffer_that_dies_on_version(path)
      state = %{file_buffer_state("live\n") | workspace: workspace_for(buffer)}
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)

      assert MingaEditor.LspActions.code_lens(state) == state
      refute_receive {:lsp_request, "textDocument/codeLens", _params, _caller, _ref}
    end

    test "L08 stale responses are taken once without touching presentation" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      ref = make_ref()

      lsp =
        state.lsp
        |> LSPState.track_response_request(
          ref,
          :code_lens,
          client,
          buffer,
          Minga.Buffer.version(buffer),
          nil,
          nil
        )
        |> LSPState.set_code_lenses([%{line: 0, title: "old"}])

      other = start_supervised!({BufferProcess, content: "other"}, id: {:buffer, make_ref()})

      stale = %{
        state
        | workspace: %{state.workspace | buffers: %Buffers{active: other, list: [other]}},
          lsp: lsp
      }

      {result, effects} =
        LspEventHandler.handle(stale, {:lsp_response, ref, {:ok, [code_lens_response("new")]}})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(result.lsp, ref) == :error
      assert result.lsp.code_lenses == [%{line: 0, title: "old"}]
    end

    test "inlay stale viewport top or rows is taken once without clearing hints" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)

      for {top, rows} <- [{1, 24}, {0, 25}] do
        ref = make_ref()

        lsp =
          state.lsp
          |> LSPState.track_inlay_hint_request(
            ref,
            client,
            buffer,
            Minga.Buffer.version(buffer),
            nil,
            top,
            rows
          )
          |> LSPState.set_inlay_hints([
            %{line: 0, col: 0, label: "old", padding_left: false, padding_right: false}
          ])

        {result, effects} =
          LspEventHandler.handle(
            %{state | lsp: lsp},
            {:lsp_response, ref, {:ok, [inlay_hint_response("new")]}}
          )

        assert effects == [:render_now]
        assert LSPState.fetch_pending_request(result.lsp, ref) == :error
        assert [%{label: "old"}] = result.lsp.inlay_hints
      end
    end

    test "correlated L08 error nil and invalid shapes apply retained or clearing semantics" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      version = Minga.Buffer.version(buffer)
      code_error_ref = make_ref()
      code_nil_ref = make_ref()
      code_invalid_ref = make_ref()
      inlay_invalid_ref = make_ref()

      viewport =
        MingaEditor.Session.State.current_viewport(
          state.workspace,
          state.frontend.terminal_viewport
        )

      lsp =
        state.lsp
        |> LSPState.set_code_lenses([%{line: 0, title: "old"}])
        |> LSPState.set_inlay_hints([
          %{line: 0, col: 0, label: "old", padding_left: false, padding_right: false}
        ])
        |> LSPState.track_response_request(
          code_error_ref,
          :code_lens,
          client,
          buffer,
          version,
          nil,
          nil
        )
        |> LSPState.track_response_request(
          code_nil_ref,
          :code_lens,
          client,
          buffer,
          version,
          nil,
          nil
        )
        |> LSPState.track_response_request(
          code_invalid_ref,
          :code_lens,
          client,
          buffer,
          version,
          nil,
          nil
        )
        |> LSPState.track_inlay_hint_request(
          inlay_invalid_ref,
          client,
          buffer,
          version,
          nil,
          viewport.top,
          viewport.rows
        )

      {after_error, _effects} =
        LspEventHandler.handle(
          %{state | lsp: lsp},
          {:lsp_response, code_error_ref, {:error, "fail"}}
        )

      assert after_error.lsp.code_lenses == [%{line: 0, title: "old"}]

      {after_invalid_code, _effects} =
        LspEventHandler.handle(
          after_error,
          {:lsp_response, code_invalid_ref, {:ok, %{"bad" => true}}}
        )

      assert after_invalid_code.lsp.code_lenses == [%{line: 0, title: "old"}]

      {after_invalid_inlay, _effects} =
        LspEventHandler.handle(
          after_invalid_code,
          {:lsp_response, inlay_invalid_ref, {:ok, %{"bad" => true}}}
        )

      assert [%{label: "old"}] = after_invalid_inlay.lsp.inlay_hints

      {after_nil, _effects} =
        LspEventHandler.handle(after_invalid_inlay, {:lsp_response, code_nil_ref, {:ok, nil}})

      assert after_nil.lsp.code_lenses == []
    end

    test "unresolved code lens resolve inherits accepted initial origin" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      ref = make_ref()

      state = %{
        state
        | lsp:
            LSPState.track_response_request(
              state.lsp,
              ref,
              :code_lens,
              client,
              buffer,
              Minga.Buffer.version(buffer),
              nil,
              nil
            )
      }

      {result, _effects} =
        LspEventHandler.handle(
          state,
          {:lsp_response, ref, {:ok, [unresolved_code_lens_response()]}}
        )

      assert_receive {:lsp_request, "codeLens/resolve", _params, _caller, resolve_ref}

      assert LSPState.fetch_pending_request(result.lsp, resolve_ref) ==
               {:ok,
                {:response, :code_lens_resolve, client, buffer, Minga.Buffer.version(buffer), nil,
                 nil}}
    end

    test "references uses one structured identity from request through no-result response" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)

      state = MingaEditor.LspActions.find_references(state)

      assert_receive {:lsp_request, "textDocument/references", _params, caller, ref}
      assert caller == self()

      assert {:ok, {:operation, :references, operation_id, nil, :utf16}} =
               LSPState.fetch_pending_request(state.lsp, ref)

      assert OperationFeedback.selected(state.feedback.operation_feedback).id == operation_id
      assert OperationFeedback.selected(state.feedback.operation_feedback).status == :running
      assert NoticeWorkflow.message(state) == nil

      {state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, []}})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(state.lsp, ref) == :error
      assert OperationFeedback.selected(state.feedback.operation_feedback).id == operation_id
      assert OperationFeedback.selected(state.feedback.operation_feedback).status == :success

      assert OperationFeedback.selected(state.feedback.operation_feedback).message ==
               "No references found"
    end

    test "rename preserves newer edits in an open secondary target with an unversioned response" do
      {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
      [target, origin] = state.workspace.buffers.list
      client = start_fake_lsp_client(1, workspace_baselines([target]))
      register_lsp_client(origin, client)
      register_lsp_client(target, client)
      state = MingaEditor.LspActions.rename(state, "renamed")

      assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}
      :ok = Minga.Buffer.insert_text(target, "# pending review\n")
      current = Minga.Buffer.content(target)
      revision = Minga.Buffer.sync_revision(target)

      edit = %{
        "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
      }

      {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})
      status = OperationFeedback.selected(result.feedback.operation_feedback)
      assert status.status == :error
      assert status.message =~ "target document changed"
      assert Minga.Buffer.content(target) == current
      assert current == "# pending review\n  active()\n"
      assert Minga.Buffer.sync_revision(target) == revision
    end

    test "rename does not use a newer local snapshot in place of an older synchronized target" do
      {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
      [target, origin] = state.workspace.buffers.list
      observed = workspace_baselines([target])
      :ok = Minga.Buffer.insert_text(target, "# local change already made\n")
      client = start_fake_lsp_client(1, observed)
      register_lsp_client(origin, client)
      register_lsp_client(target, client)

      state = MingaEditor.LspActions.rename(state, "renamed")
      assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}

      edit = %{
        "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
      }

      {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})

      feedback = OperationFeedback.selected(result.feedback.operation_feedback)
      assert feedback.status == :error
      assert feedback.message =~ "target document changed"
      assert Minga.Buffer.content(target) == "# local change already made\n  active()\n"
    end

    for {version, expected_status} <- [{nil, :success}, {1, :success}, {2, :error}] do
      test "rename honors an unchanged secondary TextDocumentEdit with version #{inspect(version)}" do
        {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
        [target, origin] = state.workspace.buffers.list
        client = start_fake_lsp_client(1, workspace_baselines([target]))
        register_lsp_client(origin, client)
        register_lsp_client(target, client)
        state = MingaEditor.LspActions.rename(state, "renamed")

        assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}
        version = unquote(version)
        expected_status = unquote(expected_status)
        uri = Minga.LSP.SyncServer.path_to_uri(target_path)

        edit = %{
          "documentChanges" => [
            %{
              "textDocument" => %{"uri" => uri, "version" => version},
              "edits" => [rename_target_edit()]
            }
          ]
        }

        {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})

        feedback = OperationFeedback.selected(result.feedback.operation_feedback)
        assert feedback.status == expected_status

        case feedback.status do
          :success ->
            assert Minga.Buffer.content(target) == "  renamed()\n"
            Minga.Buffer.undo(target)
            assert Minga.Buffer.content(target) == "  active()\n"

          :error ->
            assert feedback.message =~ "version_mismatch"
            assert Minga.Buffer.content(target) == "  active()\n"
        end
      end
    end

    test "unversioned rename still applies to an unchanged locally observed secondary target" do
      {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
      [target, origin] = state.workspace.buffers.list
      client = start_fake_lsp_client()
      register_lsp_client(origin, client)
      state = MingaEditor.LspActions.rename(state, "renamed")
      assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}

      edit = %{
        "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
      }

      {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})
      assert OperationFeedback.selected(result.feedback.operation_feedback).status == :success
      assert Minga.Buffer.content(target) == "  renamed()\n"
      Minga.Buffer.undo(target)
      assert Minga.Buffer.content(target) == "  active()\n"
    end

    test "unversioned rename refuses a secondary file opened and edited after dispatch" do
      state = file_buffer_state("active()\n")
      target_path = tmp_lsp_path("opened-after-request")
      File.write!(target_path, "  active()\n")
      on_exit(fn -> File.rm(target_path) end)
      client = start_fake_lsp_client()
      register_lsp_client(state.workspace.buffers.active, client)
      state = MingaEditor.LspActions.rename(state, "renamed")
      assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}

      target =
        start_supervised!({BufferProcess, file_path: target_path, content: "  active()\n"},
          id: {:buffer, make_ref()}
        )

      :ok = Minga.Buffer.insert_text(target, "# pending review\n")
      buffers = Buffers.add_background(state.workspace.buffers, target)
      state = %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}

      edit = %{
        "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
      }

      {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})

      feedback = OperationFeedback.selected(result.feedback.operation_feedback)
      assert feedback.status == :error
      assert feedback.message =~ "target document changed"
      assert Minga.Buffer.content(target) == "# pending review\n  active()\n"
    end

    test "rename keeps ordered partial application when an independent secondary target is stale" do
      {state, target_path, origin_path} = two_file_buffer_state("  active()\n")
      [target, origin] = state.workspace.buffers.list
      client = start_fake_lsp_client()
      register_lsp_client(origin, client)

      # No synchronized record for this target: its local request-time identity must still protect it.
      state = MingaEditor.LspActions.rename(state, "renamed")
      assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}
      :ok = Minga.Buffer.insert_text(target, "# pending review\n")

      source_edit =
        put_in(rename_target_edit(), ["range"], %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 6}
        })

      edit = %{
        "documentChanges" => [
          %{
            "textDocument" => %{
              "uri" => Minga.LSP.SyncServer.path_to_uri(origin_path),
              "version" => nil
            },
            "edits" => [source_edit]
          },
          %{
            "textDocument" => %{
              "uri" => Minga.LSP.SyncServer.path_to_uri(target_path),
              "version" => nil
            },
            "edits" => [rename_target_edit()]
          }
        ]
      }

      {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})
      feedback = OperationFeedback.selected(result.feedback.operation_feedback)
      assert feedback.status == :error
      assert feedback.message =~ "applied 1 edit across 1 of 2 files"
      assert feedback.message =~ "target document changed"
      assert Minga.Buffer.content(origin) == "renamed\n"
      assert Minga.Buffer.content(target) == "# pending review\n  active()\n"
    end

    test "rename rejects a replacement target with identical text and counters" do
      {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
      [target, origin] = state.workspace.buffers.list
      client = start_fake_lsp_client(1, workspace_baselines([target]))
      register_lsp_client(origin, client)
      register_lsp_client(target, client)
      state = MingaEditor.LspActions.rename(state, "renamed")
      assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}
      revision = Minga.Buffer.sync_revision(target)
      assert {:ok, ^target_path} = Minga.Buffer.close_if_clean(target)

      reopened =
        start_supervised!({BufferProcess, file_path: target_path, content: "  active()\n"},
          id: {:buffer, make_ref()}
        )

      assert Minga.Buffer.sync_revision(reopened) == revision
      buffers = Buffers.replace_list(state.workspace.buffers, [reopened, origin], 1)
      state = %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}

      edit = %{
        "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
      }

      {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})

      assert OperationFeedback.selected(result.feedback.operation_feedback).status == :error
      assert Minga.Buffer.content(reopened) == "  active()\n"
    end

    for placement <- [:inactive_tab, :retained] do
      test "rename applies an unchanged unsynchronized secondary in #{placement}" do
        {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
        [target, origin] = state.workspace.buffers.list
        state = place_secondary_outside_active_tab(state, target, unquote(placement))
        client = start_fake_lsp_client()
        register_lsp_client(origin, client)
        state = MingaEditor.LspActions.rename(state, "renamed")
        assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}

        edit = %{
          "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
        }

        {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})

        assert OperationFeedback.selected(result.feedback.operation_feedback).status == :success
        assert Minga.Buffer.content(target) == "  renamed()\n"
        Minga.Buffer.undo(target)
        assert Minga.Buffer.content(target) == "  active()\n"
      end

      test "rename does not reopen a retired unsynchronized secondary in #{placement}" do
        {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
        [target, origin] = state.workspace.buffers.list
        state = place_secondary_outside_active_tab(state, target, unquote(placement))
        client = start_fake_lsp_client()
        register_lsp_client(origin, client)
        state = MingaEditor.LspActions.rename(state, "renamed")
        assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}

        :ok = Minga.Buffer.insert_text(target, "# pending review\n")
        assert :ok = Minga.Buffer.save(target)
        assert {:ok, ^target_path} = Minga.Buffer.close_if_clean(target)
        state = EditorState.remove_buffer(state, target)

        edit = %{
          "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
        }

        {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})

        feedback = OperationFeedback.selected(result.feedback.operation_feedback)
        assert feedback.status == :error
        assert feedback.message =~ "target document changed"
        assert Minga.Buffer.editable_file_owner(target_path) == :not_found
        assert File.read!(target_path) == "# pending review\n  active()\n"
        assert result.workspace.buffers.active == origin
      end
    end

    test "selecting a rename-like code action protects a secondary target edited during the picker" do
      {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
      [target, origin] = state.workspace.buffers.list
      client = start_fake_lsp_client(1, workspace_baselines([target]))
      register_lsp_client(origin, client)
      register_lsp_client(target, client)
      state = MingaEditor.LspActions.code_action(state)
      assert_receive {:lsp_request, "textDocument/codeAction", _params, _caller, ref}

      action = %{
        "title" => "Rename call",
        "edit" => %{
          "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
        },
        "command" => %{"command" => "test.must_not_run"}
      }

      {picker_state, _effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, [action]}})

      assert {:picker, %{picker_ui: %{picker: picker}}} = picker_state.shell_runtime.state.modal
      item = MingaEditor.UI.Picker.selected_item(picker)
      :ok = Minga.Buffer.insert_text(target, "# pending review\n")
      result = CodeActionSource.on_select(item, picker_state)

      assert NoticeWorkflow.message(result) =~ "target document changed"
      refute_receive {:lsp_request, "workspace/executeCommand", _params, _caller, _ref}
      assert Minga.Buffer.content(target) == "# pending review\n  active()\n"
    end

    test "a deferred code action retains its initial secondary target revision through resolve" do
      {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
      [target, origin] = state.workspace.buffers.list
      client = start_fake_lsp_client(1, workspace_baselines([target]))
      register_lsp_client(origin, client)
      register_lsp_client(target, client)

      task_supervisor = start_supervised!({Task.Supervisor, []})

      scheduler =
        start_supervised!(
          {MingaEditor.EffectScheduler, task_supervisor: task_supervisor, observer: self()}
        )

      :ok = MingaEditor.EffectScheduler.attach(scheduler, self())

      state = %{
        state
        | effect_scheduler: scheduler,
          frontend: %{state.frontend | rendering: :disabled}
      }

      state = MingaEditor.LspActions.code_action(state)
      assert_receive {:lsp_request, "textDocument/codeAction", _params, _caller, ref}
      action = %{"title" => "Resolve rename", "data" => %{"id" => 1}}

      {picker_state, _effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, [action]}})

      assert {:picker, %{picker_ui: %{picker: picker}}} = picker_state.shell_runtime.state.modal

      state =
        CodeActionSource.on_select(MingaEditor.UI.Picker.selected_item(picker), picker_state)

      assert_receive {:lsp_request, "codeAction/resolve", ^action, worker, resolve_ref}, 2_000
      :ok = Minga.Buffer.insert_text(target, "# pending review\n")

      resolved =
        Map.merge(action, %{
          "edit" => %{
            "changes" => %{
              Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]
            }
          },
          "command" => %{"command" => "test.must_not_run"}
        })

      send(worker, {:lsp_response, resolve_ref, {:ok, resolved}})
      assert_receive {:effect_result, ^scheduler, %MingaEditor.Effect.Outcome{} = outcome}, 2_000

      assert {:noreply, result} =
               MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

      assert NoticeWorkflow.message(result) =~ "target document changed"
      refute_receive {:lsp_request, "workspace/executeCommand", _params, _caller, _ref}
      assert Minga.Buffer.content(target) == "# pending review\n  active()\n"
    end

    test "rename uses one structured identity from request through no-result response" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)

      state = MingaEditor.LspActions.rename(state, "renamed")

      assert_receive {:lsp_request, "textDocument/rename", _params, caller, ref}
      assert caller == self()

      assert {:ok, {:workspace_operation, :rename, operation_id, nil, context}} =
               LSPState.fetch_pending_request(state.lsp, ref)

      assert context.client == client
      assert context.buffer == buffer

      assert OperationFeedback.selected(state.feedback.operation_feedback).id == operation_id
      assert OperationFeedback.selected(state.feedback.operation_feedback).status == :running
      assert NoticeWorkflow.message(state) == nil

      {state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, nil}})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(state.lsp, ref) == :error
      assert OperationFeedback.selected(state.feedback.operation_feedback).id == operation_id
      assert OperationFeedback.selected(state.feedback.operation_feedback).status == :success

      assert OperationFeedback.selected(state.feedback.operation_feedback).message ==
               "Rename returned no edits"
    end

    test "code action picker rejects selection after the origin buffer changes" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      context = document_context(client, buffer)

      :ok = BufferProcess.insert_text(buffer, "!")

      action = %{
        "title" => "Run stale action",
        "command" => %{"command" => "test.stale"}
      }

      result = CodeActionSource.on_select(%Item{id: {0, action, context}, label: "stale"}, state)

      refute_receive {:lsp_request, "workspace/executeCommand", _params, _caller, _ref}

      assert NoticeWorkflow.message(result) ==
               "Code action rejected because its source document changed"
    end

    test "code action picker suppresses follow-on command when its edit fails" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      context = document_context(client, buffer)

      action = %{
        "title" => "Invalid edit",
        "edit" => %{
          "changes" => %{
            context.uri => [
              %{
                "range" => %{
                  "start" => %{"line" => 99, "character" => 0},
                  "end" => %{"line" => 99, "character" => 1}
                },
                "newText" => "broken"
              }
            ]
          }
        },
        "command" => %{"command" => "test.must_not_run"}
      }

      result =
        CodeActionSource.on_select(%Item{id: {0, action, context}, label: "invalid"}, state)

      refute_receive {:lsp_request, "workspace/executeCommand", _params, _caller, _ref}
      assert Minga.Buffer.content(buffer) == "hello\n"
      assert NoticeWorkflow.message(result) =~ "could not apply edits"
    end

    test "code action picker treats a present non-map edit as failure and suppresses its command" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      version = Minga.Buffer.version(buffer)
      state = MingaEditor.LspActions.code_action(state)

      assert_receive {:lsp_request, "textDocument/codeAction", _params, _caller, ref}

      assert {:ok, {:workspace_response, :code_action, generation, context, nil, {0, 0}}} =
               LSPState.fetch_pending_request(state.lsp, ref)

      action = %{
        "title" => "Malformed edit",
        "edit" => "not-a-workspace-edit",
        "command" => %{"command" => "test.must_not_run"}
      }

      {picker_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, [action]}})

      assert effects == [:render_now]

      result =
        CodeActionSource.on_select(
          %Item{id: {0, action, context, generation}, label: "Malformed edit"},
          picker_state
        )

      refute_receive {:lsp_request, "workspace/executeCommand", _params, _caller, _ref}
      assert Minga.Buffer.version(buffer) == version
      assert Minga.Buffer.content(buffer) == "hello\n"
      assert NoticeWorkflow.message(result) =~ "invalid workspace edit"
    end

    test "versioned empty workspace edit validates the producing client mapping" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client(1)
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      context = document_context(client, buffer)
      version = Minga.Buffer.version(buffer)
      dirty? = Minga.Buffer.dirty?(buffer)
      undo_source = BufferProcess.last_undo_source(buffer)

      edit = %{
        "documentChanges" => [
          %{
            "textDocument" => %{"uri" => context.uri, "version" => 2},
            "edits" => []
          }
        ]
      }

      assert {:error, result, message} =
               MingaEditor.LspActions.apply_workspace_edit_result(
                 state,
                 edit,
                 "Rename",
                 context
               )

      assert message =~ "version_mismatch"
      assert result == state
      assert Minga.Buffer.version(buffer) == version
      assert Minga.Buffer.dirty?(buffer) == dirty?
      assert BufferProcess.last_undo_source(buffer) == undo_source
    end

    test "newer code-action request wins reverse-order responses and invalidates the old picker item" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)

      first_state = MingaEditor.LspActions.code_action(state)
      assert_receive {:lsp_request, "textDocument/codeAction", _params, _caller, first_ref}

      assert {:ok,
              {:workspace_response, :code_action, first_generation, first_context, nil, {0, 0}}} =
               LSPState.fetch_pending_request(first_state.lsp, first_ref)

      second_state = MingaEditor.LspActions.code_action(first_state)
      assert_receive {:lsp_request, "textDocument/codeAction", _params, _caller, second_ref}
      assert LSPState.fetch_pending_request(second_state.lsp, first_ref) == :error

      assert {:ok,
              {:workspace_response, :code_action, second_generation, second_context, nil, {0, 0}}} =
               LSPState.fetch_pending_request(second_state.lsp, second_ref)

      action = %{
        "title" => "Current action",
        "command" => %{"command" => "test.current"}
      }

      {picker_state, _effects} =
        LspEventHandler.handle(second_state, {:lsp_response, second_ref, {:ok, [action]}})

      {unchanged, _effects} =
        LspEventHandler.handle(picker_state, {:lsp_response, first_ref, {:ok, [action]}})

      assert unchanged == picker_state
      assert second_generation > first_generation
      assert second_context.client == first_context.client

      stale_item = %Item{id: {0, action, first_context, first_generation}, label: "stale"}
      result = CodeActionSource.on_select(stale_item, unchanged)

      refute_receive {:lsp_request, "workspace/executeCommand", _params, _caller, _ref}

      assert NoticeWorkflow.message(result) ==
               "Code action rejected because its source document changed"
    end

    test "operation response remains correlated after the active workspace changes" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      state = MingaEditor.LspActions.find_references(state)

      assert_receive {:lsp_request, "textDocument/references", _params, _caller, ref}

      {:ok, {:operation, :references, operation_id, nil, :utf16}} =
        LSPState.fetch_pending_request(state.lsp, ref)

      switched_state = %{state | workspace: base_state().workspace}
      {result, effects} = LspEventHandler.handle(switched_state, {:lsp_response, ref, {:ok, []}})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(result.lsp, ref) == :error
      assert OperationFeedback.selected(result.feedback.operation_feedback).id == operation_id
      assert OperationFeedback.selected(result.feedback.operation_feedback).status == :success

      assert OperationFeedback.selected(result.feedback.operation_feedback).message ==
               "No references found"
    end

    test "operation response for a different active tab terminalizes without domain effects" do
      state = base_state()

      {operation_feedback, operation} =
        OperationFeedback.start(
          state.feedback.operation_feedback,
          :lsp_references,
          "lsp:references:file.ex",
          "Finding references…",
          cancelable?: false
        )

      state = %{
        state
        | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
      }

      ref = make_ref()

      state = %{
        state
        | lsp: LSPState.track_operation_request(state.lsp, ref, :references, operation.id, 999)
      }

      {result, effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, []}})
      selected = OperationFeedback.selected(result.feedback.operation_feedback)

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(result.lsp, ref) == :error
      assert selected.id == operation.id
      assert selected.status == :stale
      assert selected.message == "References response ignored after tab switch"
    end

    test "tracked current-origin response deletes pending ref and returns render_now" do
      state = base_state()
      ref = make_ref()
      buffer = state.workspace.buffers.active
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)

      state =
        track_pending_request(
          state,
          ref,
          {:response, {:definition, :utf16}, client, buffer, Minga.Buffer.version(buffer), nil,
           Minga.Buffer.cursor(buffer)}
        )

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, nil}})

      assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
      assert effects == [:render_now]
    end

    test "definition response for no active buffer is taken and ignored without crashing" do
      state = file_buffer_state("origin\n")
      buffer = state.workspace.buffers.active
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)
      ref = make_ref()

      state =
        track_pending_request(
          state,
          ref,
          {:response, {:definition, :utf16}, client, buffer, Minga.Buffer.version(buffer), nil,
           Minga.Buffer.cursor(buffer)}
        )

      state = %{state | workspace: %{state.workspace | buffers: %Buffers{}}}

      {result, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, lsp_location(buffer, 1, 0)}})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(result.lsp, ref) == :error
      assert result.workspace.buffers.active == nil
      assert result.workspace.buffers.list == []
    end

    test "stale definition origins are taken without moving the current buffer" do
      state = file_buffer_state("origin\nline two\n")
      origin = state.workspace.buffers.active

      other =
        start_supervised!({BufferProcess, content: "other\nline two\n"},
          id: {:buffer, make_ref()}
        )

      client = start_fake_lsp_client()
      other_client = start_fake_lsp_client()
      register_lsp_client(origin, client)

      cases = [
        {:buffer,
         %{
           state
           | workspace: %{
               state.workspace
               | buffers: %Buffers{active: other, list: [origin, other], active_index: 1}
             }
         }, client, Minga.Buffer.version(origin), nil, {0, 0}},
        {:tab, state, client, Minga.Buffer.version(origin), 123, {0, 0}},
        {:client, state, other_client, Minga.Buffer.version(origin), nil, {0, 0}},
        {:version, state, client, Minga.Buffer.version(origin) + 1, nil, {0, 0}},
        {:cursor, state, client, Minga.Buffer.version(origin), nil, {1, 0}}
      ]

      for {stale_by, stale_state, tracked_client, version, tab_id, cursor} <- cases do
        ref = make_ref()

        state =
          track_pending_request(
            stale_state,
            ref,
            {:response, {:definition, :utf16}, tracked_client, origin, version, tab_id, cursor}
          )

        {result, effects} =
          LspEventHandler.handle(state, {:lsp_response, ref, {:ok, lsp_location(origin, 1, 0)}})

        assert effects == [:render_now]
        assert LSPState.fetch_pending_request(result.lsp, ref) == :error

        assert Minga.Buffer.cursor(result.workspace.buffers.active) == {0, 0},
               "stale #{stale_by} moved the active buffer"
      end
    end

    test "dead origin buffer is stale during validation" do
      state = file_buffer_state("origin\nline two\n")
      buffer = state.workspace.buffers.active
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)
      ref = make_ref()

      state =
        track_pending_request(
          state,
          ref,
          {:response, {:definition, :utf16}, client, buffer, Minga.Buffer.version(buffer), nil,
           Minga.Buffer.cursor(buffer)}
        )

      response = {:ok, lsp_location(buffer, 1, 0)}
      monitor = Process.monitor(buffer)
      Process.exit(buffer, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^buffer, _}

      {result, effects} = LspEventHandler.handle(state, {:lsp_response, ref, response})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(result.lsp, ref) == :error
    end

    test "accepted current-origin definition and document symbol responses still dispatch" do
      state = file_buffer_state("origin\nline two\n")
      buffer = state.workspace.buffers.active
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)
      ref = make_ref()

      state =
        track_pending_request(
          state,
          ref,
          {:response, {:definition, :utf16}, client, buffer, Minga.Buffer.version(buffer), nil,
           Minga.Buffer.cursor(buffer)}
        )

      {state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, lsp_location(buffer, 1, 0)}})

      assert effects == [:render_now]
      assert Minga.Buffer.cursor(buffer) == {1, 0}
      assert LSPState.fetch_pending_request(state.lsp, ref) == :error

      ref = make_ref()

      state =
        track_pending_request(
          state,
          ref,
          {:response, :document_symbol, client, buffer, Minga.Buffer.version(buffer), nil, nil}
        )

      {state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, []}})

      assert effects == [:render_now]
      assert NoticeWorkflow.message(state) == "No symbols found"
      assert LSPState.fetch_pending_request(state.lsp, ref) == :error
    end

    test "accepted document highlights install only for current origin" do
      state = file_buffer_state("origin\n")
      buffer = state.workspace.buffers.active
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)
      ref = make_ref()

      state =
        track_pending_request(
          state,
          ref,
          {:response, :document_highlight, client, buffer, Minga.Buffer.version(buffer), nil,
           Minga.Buffer.cursor(buffer)}
        )

      highlight = %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 6}
        },
        "kind" => 1
      }

      {result, effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, [highlight]}})

      assert effects == [:render_now]
      assert [_] = result.workspace.document_highlights
      assert LSPState.fetch_pending_request(result.lsp, ref) == :error
    end

    test "second K focuses while the same request is still pending" do
      state = file_buffer_state("hello\n")
      buffer = state.workspace.buffers.active
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)
      cursor = Minga.Buffer.cursor(buffer)

      assert {:handled, focused} =
               state |> CodeHoverWorkflow.open_cursor() |> Hover.handle_key(?K, 0)

      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}
      refute_receive {:lsp_request, "textDocument/hover", _, _, _}

      response = {:ok, %{"contents" => %{"kind" => "markdown", "value" => "**Current docs**"}}}
      {updated, [:render_now]} = LspEventHandler.handle(focused, {:lsp_response, ref, response})

      assert %HoverPopup{focused: true} = popup = Runtime.state(updated.shell_runtime).hover_popup
      assert HoverPopup.copy_text(popup) == "Current docs"
      assert Minga.Buffer.cursor(buffer) == cursor
    end

    test "a diagnostic stays above the signature and first paragraph; focus adds the full docs" do
      state = file_buffer_state("hello\n")
      buffer = state.workspace.buffers.active
      uri = Minga.LSP.SyncServer.path_to_uri(Minga.Buffer.file_path(buffer))

      Minga.Diagnostics.publish(:hover_test, uri, [
        %Minga.Diagnostics.Diagnostic{
          message: "Unknown call",
          severity: :warning,
          range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 5}
        }
      ])

      on_exit(fn -> Minga.Diagnostics.clear(:hover_test, uri) end)
      :sys.get_state(Minga.Diagnostics)

      local_only = CodeHoverWorkflow.open_cursor(state)

      assert HoverPopup.copy_text(Runtime.state(local_only.shell_runtime).hover_popup) ==
               "Unknown call"

      register_lsp_client(buffer, start_fake_lsp_client())
      state = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

      markdown = "```elixir\nhello(name)\n```\n\nFirst paragraph.\n\nThe rest of the docs."
      message = {:lsp_response, ref, {:ok, %{"contents" => markdown}}}
      {state, [:render_now]} = LspEventHandler.handle(state, message)

      lines = fn state ->
        state.shell_runtime
        |> Runtime.state()
        |> Map.fetch!(:hover_popup)
        |> HoverPopup.display_lines()
        |> Enum.map(fn {segments, _type} -> Enum.map_join(segments, "", &elem(&1, 0)) end)
      end

      preview = lines.(state)
      assert hd(preview) == "Unknown call"
      assert signature = Enum.find_index(preview, &(&1 == "hello(name)"))
      assert paragraph = Enum.find_index(preview, &(&1 == "First paragraph."))
      assert signature < paragraph
      refute "The rest of the docs." in preview

      assert {:handled, focused} = Hover.handle_key(state, ?K, 0)
      assert "The rest of the docs." in lines.(focused)

      %{offer_id: first_offer} = Runtime.state(state.shell_runtime).hover_popup
      replacement = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}
      markdown = "Another first paragraph.\n\nOnly the replacement's full document."

      {replacement, [:render_now]} =
        LspEventHandler.handle(
          replacement,
          {:lsp_response, ref, {:ok, %{"contents" => markdown}}}
        )

      %{offer_id: replacement_offer} = Runtime.state(replacement.shell_runtime).hover_popup
      assert lines.(replacement) == ["Unknown call", "", "Another first paragraph."]

      stale_click = focus_hover_offer(replacement, first_offer)
      assert lines.(stale_click) == lines.(replacement)

      current_click = focus_hover_offer(stale_click, replacement_offer)
      assert "Only the replacement's full document." in lines.(current_click)
      assert Minga.Buffer.cursor(buffer) == {0, 0}
    end

    test "a disconnected or replaced provider cannot discard focused local diagnostics or add stale docs" do
      for {client_change, response} <- [
            {:removed, {:error, :connection_closed}},
            {:replaced, {:ok, %{"contents" => "Stale docs"}}}
          ] do
        state = file_buffer_state("hello\n")
        buffer = state.workspace.buffers.active
        uri = Minga.LSP.SyncServer.path_to_uri(Minga.Buffer.file_path(buffer))
        client = start_fake_lsp_client()
        register_lsp_client(buffer, client)

        Minga.Diagnostics.publish(:hover_test, uri, [
          %Minga.Diagnostics.Diagnostic{
            message: "Still here",
            severity: :warning,
            range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 5}
          }
        ])

        on_exit(fn -> Minga.Diagnostics.clear(:hover_test, uri) end)
        :sys.get_state(Minga.Diagnostics)

        assert {:handled, focused} =
                 state |> CodeHoverWorkflow.open_cursor() |> Hover.handle_key(?K, 0)

        assert_receive {:lsp_request, "textDocument/hover", _, _, ref}
        clients = if client_change == :removed, do: [], else: [start_fake_lsp_client(), client]
        Minga.LSP.SyncServer.put_clients(buffer, clients)

        {updated, [:render_now]} = LspEventHandler.handle(focused, {:lsp_response, ref, response})

        assert %HoverPopup{focused: true, pending_code: nil, code_range: {{0, 0}, {0, 1}}} =
                 popup = Runtime.state(updated.shell_runtime).hover_popup

        assert HoverPopup.copy_text(popup) == "Still here"
        assert Minga.Buffer.cursor(buffer) == {0, 0}
      end
    end

    test "attribution uses the editing task and remains last when LSP documentation arrives" do
      state = file_buffer_state("old\n")
      buffer = state.workspace.buffers.active
      source = Minga.Buffer.EditSource.minga("writer", "tool-42")
      version = Minga.Buffer.version(buffer)

      assert {:ok, _} =
               Minga.Buffer.replace_byte_range_if_version(
                 buffer,
                 version,
                 {0, 0},
                 3,
                 "NEW",
                 source
               )

      assert :ok = Minga.Buffer.move_to(buffer, {0, 0})

      state = CodeHoverWorkflow.open_cursor(state)
      popup = Runtime.state(state.shell_runtime).hover_popup
      assert {:open_session, "writer", "tool-42"} = popup.open_action
      assert HoverPopup.copy_text(popup) =~ "Minga · Task writer\nUnreviewed · "
      assert focus_hover_offer(state, popup.offer_id) == state

      register_lsp_client(buffer, start_fake_lsp_client())
      state = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

      {state, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, %{"contents" => "Docs first."}}})

      popup = Runtime.state(state.shell_runtime).hover_popup
      assert {:open_session, "writer", "tool-42"} = popup.open_action
      assert HoverPopup.copy_text(popup) =~ "Docs first.\n\nMinga · Task writer\nUnreviewed · "
      assert focus_hover_offer(state, popup.offer_id) == state
      assert Minga.Buffer.cursor(buffer) == {0, 0}
    end

    defp focus_hover_offer(state, offer) do
      {:ok, action} =
        ProtocolGUI.decode_gui_action(
          Minga.Protocol.Opcodes.gui_action_hover_focus(),
          <<offer::64>>
        )

      GuiActionHandler.dispatch(state, action)
    end

    test "a later edit closes the displayed hover; a delayed event for its own revision does not" do
      state = file_buffer_state("hello\n")
      buffer = state.workspace.buffers.active
      revision = Minga.Buffer.version(buffer)
      register_lsp_client(buffer, start_fake_lsp_client())

      state = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

      {state, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, %{"contents" => "Hello docs"}}})

      event = %Minga.Events.BufferChangedEvent{
        buffer: buffer,
        source: :user,
        sequence: 1,
        version: revision
      }

      assert {state, []} = FileEventHandler.handle(state, {:minga_event, :buffer_changed, event})
      assert HoverPopup.copy_text(Runtime.state(state.shell_runtime).hover_popup) == "Hello docs"

      assert {:ok, _} =
               Minga.Buffer.replace_byte_range_if_version(
                 buffer,
                 revision,
                 {0, 0},
                 5,
                 "bye",
                 :user
               )

      event = %{event | version: Minga.Buffer.version(buffer), sequence: 2}

      assert {state, [{:render, 16}]} =
               FileEventHandler.handle(state, {:minga_event, :buffer_changed, event})

      assert Runtime.state(state.shell_runtime).hover_popup == nil
    end

    test "scrolling its source pane invalidates a code hover and refuses pending documentation" do
      state = file_buffer_state("one\ntwo\nthree\n")
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, start_fake_lsp_client())

      state = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

      assert [{[{"Loading hover…", :plain}], :text}] =
               HoverPopup.display_lines(Runtime.state(state.shell_runtime).hover_popup)

      window = SessionState.active_window_struct(state.workspace)
      viewport = MingaEditor.Viewport.put_top(window.viewport, 1)

      windows =
        Windows.replace_window(
          state.workspace.windows,
          window.id,
          Window.set_viewport(window, viewport)
        )

      workspace = SessionState.set_windows(state.workspace, windows)
      scrolled = %{state | workspace: workspace}

      assert Runtime.state(CodeHoverWorkflow.reconcile_source(state).shell_runtime).hover_popup
      cleared = CodeHoverWorkflow.reconcile_source(scrolled)
      assert Runtime.state(cleared.shell_runtime).hover_popup == nil
      assert Minga.Buffer.cursor(buffer) == {0, 0}

      {next, [:render_now]} =
        LspEventHandler.handle(scrolled, {:lsp_response, ref, {:ok, %{"contents" => "Stale"}}})

      assert Runtime.state(next.shell_runtime).hover_popup == nil
    end

    test "older replies cannot replace a newer hover for the same source position" do
      state = file_buffer_state("hello\n")
      register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())
      state = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, older}

      state = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, newer}

      {state, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, newer, {:ok, %{"contents" => "New"}}})

      {state, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, older, {:ok, %{"contents" => "Old"}}})

      assert HoverPopup.copy_text(Runtime.state(state.shell_runtime).hover_popup) == "New"
    end

    test "hover uses only exact LSP ranges on the captured source revision" do
      state = file_buffer_state("🙂token rest\n")
      buffer = state.workspace.buffers.active
      assert :ok = Minga.Buffer.move_to(buffer, {0, 4})
      register_lsp_client(buffer, start_fake_lsp_client())

      for {start, expected} <- [{2, {{0, 4}, {0, 9}}}, {1, {{0, 4}, {0, 5}}}] do
        state = CodeHoverWorkflow.open_cursor(state)
        assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

        response = %{
          "contents" => "Documentation",
          "range" => %{
            "start" => %{"line" => 0, "character" => start},
            "end" => %{"line" => 0, "character" => 7}
          }
        }

        {state, [:render_now]} =
          LspEventHandler.handle(state, {:lsp_response, ref, {:ok, response}})

        assert %{code_range: ^expected} = Runtime.state(state.shell_runtime).hover_popup
      end
    end

    test "pointer movement before a reply discards the pending popup" do
      state = file_buffer_state("one\ntwo\nthree\nfour\n")
      register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())

      workspace =
        SessionState.set_mouse(state.workspace, Mouse.set_hover(state.workspace.mouse, 2, 20))

      state = CodeHoverWorkflow.open_pointer(%{state | workspace: workspace})
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

      state = move_hover_pointer(state, {3, 20})
      assert Runtime.state(state.shell_runtime).hover_popup == nil

      message = {:lsp_response, ref, {:ok, %{"contents" => "Late docs"}}}
      {state, [:render_now]} = LspEventHandler.handle(state, message)
      assert Runtime.state(state.shell_runtime).hover_popup == nil
    end

    test "visible pointer hover survives the approach cell but dismisses on travel away" do
      state = file_buffer_state("one\ntwo\nthree\nfour\n")
      register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())

      workspace =
        SessionState.set_mouse(state.workspace, Mouse.set_hover(state.workspace.mouse, 2, 20))

      state = CodeHoverWorkflow.open_pointer(%{state | workspace: workspace})
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

      {state, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, %{"contents" => "Near"}}})

      assert %{anchor_row: row, anchor_col: col} = Runtime.state(state.shell_runtime).hover_popup

      near = move_hover_pointer(state, {row + 1, col + 1})
      assert HoverPopup.copy_text(Runtime.state(near.shell_runtime).hover_popup) == "Near"

      away = move_hover_pointer(near, {row + 1, col + 2})
      assert Runtime.state(away.shell_runtime).hover_popup == nil
    end

    test "a dwell resolves its displayed lease only while the captured pane has not scrolled" do
      state = file_buffer_state("one\ntarget\nthree\n")
      buffer = state.workspace.buffers.active
      window_id = state.workspace.windows.active
      register_lsp_client(buffer, start_fake_lsp_client())

      row = %Row{
        row_id: 7,
        row_type: :normal,
        buf_line: 1,
        text: "target",
        spans: [],
        content_hash: Row.compute_hash("target", [])
      }

      offset_map = SourceOffsetMap.new("target", "target", Minga.Core.Decorations.new(), 1)
      visual = VisualRow.new(row, offset_map, 0, 6, 0)

      presentation =
        TextPresentation.new(
          window_id,
          buffer,
          Minga.Buffer.version(buffer),
          :displayed,
          {:windowed, {visual}},
          91
        )

      index = TextInteractionIndex.new() |> TextInteractionIndex.publish(presentation)
      assert :ok = TextInteractionIndex.activate(index, window_id, 91)
      render = Render.connect_renderer(state.render, self(), TextInteractionIndex.reader(index))

      event =
        TextEvent.new(%{
          window_id: window_id,
          presentation_id: 91,
          row_index: 0,
          row_id: 7,
          utf16_offset: 2,
          button: :none,
          event_type: :motion,
          mods: 0,
          click_count: 1,
          scroll_x: 0,
          scroll_y: 0,
          anchor: {0, 0}
        })

      target =
        MingaEditor.Mouse.Target.Text.new(%{
          window_id: window_id,
          buffer: buffer,
          source_version: presentation.source_version,
          line: 1,
          byte: 2
        })

      state = MingaEditor.Mouse.handle_text_event(%{state | render: render}, event, target)
      captured = CodeHoverWorkflow.dwell_view(state, 0, 0, event)
      assert {_, ^window_id, ^buffer, _} = captured
      timer = make_ref()
      armed = Mouse.accept_hover_timer(state.workspace.mouse, timer)
      window = SessionState.active_window_struct(state.workspace)
      viewport = MingaEditor.Viewport.put_top(window.viewport, 1)

      windows =
        Windows.replace_window(
          state.workspace.windows,
          window_id,
          Window.set_viewport(window, viewport)
        )

      scrolled =
        state.workspace |> SessionState.set_mouse(armed) |> SessionState.set_windows(windows)

      assert {:noreply, cleared} =
               MingaEditor.handle_info(
                 {:timeout, timer, {:mouse_hover_timeout, captured}},
                 %{state | workspace: scrolled}
               )

      assert Runtime.state(cleared.shell_runtime).hover_popup == nil

      state = CodeHoverWorkflow.open_pointer(state)

      assert_receive {:lsp_request, "textDocument/hover",
                      %{"position" => %{"line" => 1, "character" => 2}}, _, ref}

      assert Runtime.state(state.shell_runtime).hover_popup == nil
      assert %{anchor_row: 0, anchor_col: 0} = Runtime.state(state.shell_runtime).pending_hover

      TextInteractionIndex.discard(index, presentation)

      {state, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, %{"contents" => "Late hover"}}})

      assert Runtime.state(state.shell_runtime).hover_popup == nil
      assert CodeHoverWorkflow.open_pointer(state) == state
    end

    test "empty or failed hover clears the loading view and distinguishes the keyboard notices" do
      for {response, notice} <- [
            {{:ok, nil}, "No hover information"},
            {{:ok, %{"contents" => "  "}}, "No hover information"},
            {{:ok, %{"range" => %{}}}, "No hover information"},
            {{:error, "unavailable"}, "Hover request failed"}
          ] do
        state = file_buffer_state("hello\n")
        register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())
        state = CodeHoverWorkflow.open_cursor(state)
        assert_receive {:lsp_request, "textDocument/hover", _, _, ref}
        {state, [:render_now]} = LspEventHandler.handle(state, {:lsp_response, ref, response})

        assert Runtime.state(state.shell_runtime).hover_popup == nil
        assert NoticeWorkflow.message(state) == notice
      end
    end

    test "an empty pointer hover never shows and leaves the notice alone" do
      state = file_buffer_state("one\ntwo\nthree\nfour\n")
      state = NoticeWorkflow.publish(state, "Existing notice")
      register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())

      workspace =
        SessionState.set_mouse(state.workspace, Mouse.set_hover(state.workspace.mouse, 2, 20))

      state = CodeHoverWorkflow.open_pointer(%{state | workspace: workspace})
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}
      assert Runtime.state(state.shell_runtime).hover_popup == nil

      {state, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, %{"contents" => "  "}}})

      assert Runtime.state(state.shell_runtime).hover_popup == nil
      assert Runtime.state(state.shell_runtime).pending_hover == nil
      assert NoticeWorkflow.message(state) == "Existing notice"
    end

    test "pointer hover shows documentation only once it arrives; K still shows loading" do
      state = file_buffer_state("hello world\n")
      register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())

      pointed = state |> point_at(0, 1) |> CodeHoverWorkflow.open_pointer()
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}
      assert Runtime.state(pointed.shell_runtime).hover_popup == nil

      {pointed, [:render_now]} =
        LspEventHandler.handle(pointed, {:lsp_response, ref, {:ok, %{"contents" => "Docs"}}})

      assert HoverPopup.copy_text(Runtime.state(pointed.shell_runtime).hover_popup) == "Docs"

      asked = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, _ref}

      assert [{[{"Loading hover…", :plain}], :text}] =
               HoverPopup.display_lines(Runtime.state(asked.shell_runtime).hover_popup)
    end

    test "pointer over whitespace or past the end of the line requests no hover" do
      state = file_buffer_state("  hello world\n")
      register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())

      for offset <- [0, 1, 7, 13, 40] do
        idle = state |> point_at(0, offset) |> CodeHoverWorkflow.open_pointer()
        assert Runtime.state(idle.shell_runtime).hover_popup == nil
        assert Runtime.state(idle.shell_runtime).pending_hover == nil
      end

      state |> point_at(0, 8) |> CodeHoverWorkflow.open_pointer()

      assert_receive {:lsp_request, "textDocument/hover",
                      %{"position" => %{"line" => 0, "character" => 8}}, _, _ref}

      # The same client reports the valid request after any earlier requests.
      refute_received {:lsp_request, "textDocument/hover", _, _, _}
    end

    test "pointer shows a diagnostic only inside its range; K shows the line's diagnostic" do
      state = file_buffer_state("hello world\n")

      uri =
        Minga.LSP.SyncServer.path_to_uri(Minga.Buffer.file_path(state.workspace.buffers.active))

      Minga.Diagnostics.publish(:hover_test, uri, [
        %Minga.Diagnostics.Diagnostic{
          message: "Bad world",
          severity: :warning,
          range: %{start_line: 0, start_col: 6, end_line: 0, end_col: 11}
        }
      ])

      on_exit(fn -> Minga.Diagnostics.clear(:hover_test, uri) end)
      :sys.get_state(Minga.Diagnostics)

      outside = state |> point_at(0, 1) |> CodeHoverWorkflow.open_pointer()
      assert Runtime.state(outside.shell_runtime).hover_popup == nil

      inside = state |> point_at(0, 7) |> CodeHoverWorkflow.open_pointer()
      assert HoverPopup.copy_text(Runtime.state(inside.shell_runtime).hover_popup) == "Bad world"

      asked = CodeHoverWorkflow.open_cursor(state)
      assert HoverPopup.copy_text(Runtime.state(asked.shell_runtime).hover_popup) == "Bad world"
    end

    test "inlay debounce clears the timer ref" do
      state = base_state()
      timer = make_ref()

      state =
        %{state | lsp: (&LSPState.set_inlay_hint_timer(&1, timer, 9)).(state.lsp)}

      {new_state, effects} = LspEventHandler.handle(state, :inlay_hint_scroll_debounce)

      assert new_state.lsp.inlay_hint_debounce_timer == nil
      assert effects == []
    end

    test "document highlight debounce clears the timer ref" do
      state = base_state()
      timer = make_ref()

      state =
        %{state | lsp: (&LSPState.set_highlight_timer(&1, timer)).(state.lsp)}

      {new_state, effects} = LspEventHandler.handle(state, :document_highlight_debounce)

      assert new_state.lsp.highlight_debounce_timer == nil
      assert effects == []
    end

    test "completion debounce writes the flushed completion trigger back and sends a request" do
      state = file_buffer_state("foo_bar\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      version = Minga.Buffer.version(buffer)
      timer = Process.send_after(self(), :unused, 10_000)

      trigger = %CompletionTrigger{
        phase: {:debounced, timer, [client], buffer, version, {0, 0}},
        gen: 1
      }

      payload = CompletionPayload.new(1, trigger: trigger)
      state = ModalWorkflow.transition(state, {:completion, payload})

      {new_state, effects} = LspEventHandler.handle(state, {:completion_debounce, 1})

      assert effects == []
      assert_receive {:lsp_request, "textDocument/completion", _params, caller, ref}
      assert caller == self()

      new_trigger = ModalWorkflow.completion_trigger(new_state)
      assert %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1} = new_trigger

      assert {:ok,
              {:completion_result,
               {^ref, :primary, {:lsp_client, ^client}, ^client, ^buffer, ^version, session_id, 1,
                {0, 0}}}} = LSPState.fetch_pending_request(new_state.lsp, ref)

      assert is_reference(session_id)
    end

    test "completion resolve routes the request and records the pending ref" do
      state = buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)

      item = %{
        "label" => "resolve-me",
        "kind" => 3,
        "documentation" => "",
        "sortText" => "resolve-me"
      }

      completion = Completion.new(Completion.parse_response(%{"items" => [item]}), {0, 0})
      trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 2}
      payload = CompletionPayload.new(1, completion: completion, trigger: trigger)
      state = ModalWorkflow.transition(state, {:completion, payload})
      version = Minga.Buffer.version(buffer)

      {new_state, effects} = LspEventHandler.handle(state, {:completion_resolve, 2, item})

      assert effects == []

      assert_receive {:lsp_request, "completionItem/resolve", %{"label" => "resolve-me"}, caller,
                      ref}

      assert caller == self()

      assert LSPState.fetch_pending_request(new_state.lsp, ref) ==
               {:ok, {:completion_resolve, client, buffer, version, 2, item}}
    end

    test "completion resolve sends and tracks nothing when the origin buffer is stale" do
      state = buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      item = %{"label" => "resolve-me", "sortText" => "resolve-me"}
      completion = Completion.new(Completion.parse_response(%{"items" => [item]}), {0, 0})
      trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 2}
      payload = CompletionPayload.new(1, completion: completion, trigger: trigger)
      state = ModalWorkflow.transition(state, {:completion, payload})

      monitor = Process.monitor(buffer)
      Process.exit(buffer, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^buffer, _}

      {new_state, effects} = LspEventHandler.handle(state, {:completion_resolve, 2, item})

      assert effects == []
      assert new_state == state
      refute_receive {:lsp_request, "completionItem/resolve", _, _, _}, 50
    end

    test "signature help sends and tracks nothing when version capture is stale" do
      state = file_buffer_state("call(")
      client = start_fake_lsp_client()
      buffer = buffer_that_dies_on_version(tmp_lsp_path("signature-stale"))
      register_lsp_client(buffer, client)

      buffers = Buffers.set_active_override(state.workspace.buffers, buffer)

      workspace =
        state.workspace
        |> SessionState.set_buffers(buffers)
        |> SessionState.transition_mode(:insert)

      state = %{state | workspace: workspace}

      new_state = CompletionHandling.maybe_handle(state, true, ?(, 0)

      assert new_state == state
      refute_receive {:lsp_request, "textDocument/signatureHelp", _, _, _}, 50
    end

    test "completion result that dies during cursor-context capture is taken without processing" do
      state = buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = buffer_that_dies_on_cursor_context()
      register_lsp_client(buffer, client)
      ref = make_ref()
      trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1}
      payload = CompletionPayload.new(1, trigger: trigger)
      buffers = Buffers.set_active_override(state.workspace.buffers, buffer)
      state = %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}

      state =
        state
        |> ModalWorkflow.transition({:completion, payload})
        |> track_pending_request(
          ref,
          {:completion_result, :primary, client, buffer, 7, 1, {0, 0}}
        )

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, %{"items" => []}}})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
      assert_receive {:buffer_cursor_context_requested, ^buffer}
      refute_receive {:completion_processed, _, _, _, _, _, _}, 50
    end

    test "tracked signature help response updates state and returns render_now" do
      state = base_state()
      ref = make_ref()
      buffer = state.workspace.buffers.active
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)

      state =
        track_pending_request(
          state,
          ref,
          {:signature_help, client, buffer, Minga.Buffer.version(buffer),
           Minga.Buffer.cursor(buffer)}
        )

      response = %{
        "signatures" => [
          %{"label" => "foo(arg)", "parameters" => [%{"label" => "arg"}]}
        ],
        "activeSignature" => 0,
        "activeParameter" => 0
      }

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, response}})

      assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
      assert effects == [:render_now]

      assert %SignatureHelp{signatures: [%{label: "foo(arg)"}]} =
               Runtime.state(new_state.shell_runtime).signature_help
    end

    test "delayed hover response clears pending without touching or replaying a foreign shell" do
      state = file_buffer_state("hello\n")
      register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())
      state = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}
      state = switch_to_fake_shell(state)

      foreign_shell_state = Runtime.state(state.shell_runtime)
      message_store = state.render.message_store
      response = {:ok, %{"contents" => %{"kind" => "markdown", "value" => "**hover**"}}}

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, response})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
      assert Runtime.state(new_state.shell_runtime) == foreign_shell_state
      assert new_state.render.message_store == message_store

      restored = ShellWorkflow.switch(new_state, :traditional)
      assert Runtime.state(restored.shell_runtime).hover_popup == nil
      assert Runtime.state(restored.shell_runtime).notice.message == nil
    end

    test "delayed signature help clears pending without touching or replaying a foreign shell" do
      ref = make_ref()

      state = base_state()
      buffer = state.workspace.buffers.active

      state =
        state
        |> track_pending_request(
          ref,
          {:signature_help, self(), buffer, Minga.Buffer.version(buffer),
           Minga.Buffer.cursor(buffer)}
        )
        |> switch_to_fake_shell()

      foreign_shell_state = Runtime.state(state.shell_runtime)
      message_store = state.render.message_store

      response =
        {:ok,
         %{
           "signatures" => [
             %{"label" => "foo(arg)", "parameters" => [%{"label" => "arg"}]}
           ],
           "activeSignature" => 0,
           "activeParameter" => 0
         }}

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, response})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
      assert Runtime.state(new_state.shell_runtime) == foreign_shell_state
      assert new_state.render.message_store == message_store

      restored = ShellWorkflow.switch(new_state, :traditional)
      assert Runtime.state(restored.shell_runtime).signature_help == nil
    end

    test "delayed completion response does not spawn processing or replay after a shell switch" do
      ref = make_ref()
      state = base_state()
      buffer = state.workspace.buffers.active
      trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1}
      payload = CompletionPayload.new(1, trigger: trigger)

      state =
        state
        |> ModalWorkflow.transition({:completion, payload})
        |> track_pending_request(
          ref,
          {:completion_result, :primary, self(), buffer, Minga.Buffer.version(buffer), 1, {0, 0}}
        )
        |> switch_to_fake_shell()

      foreign_shell_state = Runtime.state(state.shell_runtime)

      response =
        {:ok,
         %{
           "items" => [
             %{"label" => "hello", "kind" => 3, "sortText" => "hello"}
           ]
         }}

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, response})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
      assert Runtime.state(new_state.shell_runtime) == foreign_shell_state
      refute_receive {:completion_processed, _, _, _, _, _, _}, 50

      restored = ShellWorkflow.switch(new_state, :traditional)
      assert Runtime.state(restored.shell_runtime).modal == :none
    end

    test "delayed completion resolve clears pending without touching or replaying a foreign shell" do
      ref = make_ref()
      item = %{"label" => "resolved", "documentation" => "old", "sortText" => "resolved"}
      completion = Completion.new(Completion.parse_response(%{"items" => [item]}), {0, 0})
      state = base_state()
      buffer = state.workspace.buffers.active

      payload =
        CompletionPayload.new(1,
          completion: completion,
          trigger: %CompletionTrigger{gen: 1, phase: {:pending, {0, 0}}}
        )

      state =
        state
        |> ModalWorkflow.transition({:completion, payload})
        |> track_pending_request(
          ref,
          {:completion_resolve, self(), buffer, Minga.Buffer.version(buffer), 1, item}
        )
        |> switch_to_fake_shell()

      foreign_shell_state = Runtime.state(state.shell_runtime)
      response = {:ok, %{"label" => "resolved", "documentation" => "new"}}

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, response})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
      assert Runtime.state(new_state.shell_runtime) == foreign_shell_state

      restored = ShellWorkflow.switch(new_state, :traditional)
      assert Runtime.state(restored.shell_runtime).modal == :none
    end

    test "delayed processed completion does not touch or replay a foreign shell" do
      trigger = %CompletionTrigger{gen: 7}
      payload = CompletionPayload.new(1, trigger: trigger)

      state =
        base_state()
        |> ModalWorkflow.transition({:completion, payload})
        |> switch_to_fake_shell()

      processed =
        Completion.new(
          Completion.parse_response(%{
            "items" => [%{"label" => "hello", "kind" => 3, "sortText" => "hello"}]
          }),
          {0, 0}
        )

      new_state =
        CompletionHandling.apply_processed(
          state,
          7,
          :primary,
          processed,
          {0, 0},
          state.workspace.buffers.active,
          Minga.Buffer.version(state.workspace.buffers.active)
        )

      assert new_state == state
      restored = ShellWorkflow.switch(new_state, :traditional)
      assert Runtime.state(restored.shell_runtime).modal == :none
    end

    test "untracked completion response is ignored without trigger-local fallback" do
      state = buffer_state("hello\n")
      ref = make_ref()
      trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1}
      payload = CompletionPayload.new(1, trigger: trigger)
      state = ModalWorkflow.transition(state, {:completion, payload})

      completion_result = %{
        "items" => [
          %{
            "label" => "hello_world",
            "kind" => 3,
            "documentation" => "docs",
            "sortText" => "hello_world"
          }
        ]
      }

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, completion_result}})

      assert effects == [:render_now]
      assert new_state == state
      refute_receive {:completion_processed, _, _, _, _, _, _}, 50
    end
  end

  describe "smart selection source" do
    test "SPC c v asks the language server when one serves the buffer, not the syntax tree" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)

      state = MingaEditor.LspActions.selection_expand(state)

      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}

      assert {:ok, {:response, :selection_range, ^client, ^buffer, _, _, _}} =
               LSPState.fetch_pending_request(state.lsp, ref)

      assert Minga.Editing.mode(state) == :normal
    end

    test "a server without selectionRange support leaves smart selection to the syntax tree" do
      state = file_buffer_state("hello\n")
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, start_capabilities_only_client(%{"hoverProvider" => true}))

      state = MingaEditor.LspActions.selection_expand(state)

      refute_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, _ref}
      # No parser serves this test buffer, so the syntax tree has nothing to offer either.
      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
               "No larger syntax node to select"
    end
  end

  # A language server that only reports its capabilities, such as a linter.
  defp start_capabilities_only_client(capabilities) do
    start_supervised!(
      {Task, fn -> capabilities_only_loop(capabilities) end},
      id: {:capabilities_only_client, make_ref()}
    )
  end

  defp capabilities_only_loop(capabilities) do
    receive do
      {:"$gen_call", from, :capabilities} ->
        GenServer.reply(from, capabilities)
        capabilities_only_loop(capabilities)

      _other ->
        capabilities_only_loop(capabilities)
    end
  end

  describe "formatting response" do
    for {encoding, start_col, end_col} <- [utf8: {5, 6}, utf16: {3, 4}, utf32: {2, 3}] do
      test "applies emoji-adjacent edits using negotiated #{encoding}" do
        encoding = unquote(encoding)
        start_col = unquote(start_col)
        end_col = unquote(end_col)
        state = buffer_state("a😀b\n")
        buf = state.workspace.buffers.active
        version = Minga.Buffer.version(buf)
        ref = make_ref()
        state = track_format(state, ref, buf, version, encoding: encoding)

        edits = [
          %{
            "range" => %{
              "start" => %{"line" => 0, "character" => start_col},
              "end" => %{"line" => 0, "character" => end_col}
            },
            "newText" => "B"
          }
        ]

        {new_state, effects} =
          LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edits}})

        assert effects == [:render_now]
        assert Minga.Buffer.content(buf) == "a😀B\n"
        refute LSPState.format_active?(new_state.lsp, ref)
      end
    end

    test "skips edits when buffer version changed (staleness guard)" do
      state = base_state()
      buf = state.workspace.buffers.active
      old_version = Minga.Buffer.version(buf)
      ref = make_ref()
      state = track_format(state, ref, buf, old_version)

      Minga.Buffer.replace_content(buf, "modified content\n")

      edits = [
        %{
          "range" => %{
            "start" => %{"line" => 0, "character" => 0},
            "end" => %{"line" => 0, "character" => 8}
          },
          "newText" => "STALE"
        }
      ]

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edits}})

      assert effects == [:render_now]
      assert Minga.Buffer.content(buf) == "modified content\n"
      assert NoticeWorkflow.message(new_state) =~ "Buffer changed"
    end

    test "a mutation queued after the LSP content read makes the commit stale" do
      state = base_state()
      buf = state.workspace.buffers.active
      version = Minga.Buffer.version(buf)
      ref = make_ref()
      state = track_format(state, ref, buf, version)

      edits = [
        %{
          "range" => %{
            "start" => %{"line" => 0, "character" => 0},
            "end" => %{"line" => 0, "character" => 8}
          },
          "newText" => "STALE"
        }
      ]

      :ok = :sys.suspend(buf)

      task =
        Task.async(fn ->
          receive do
            :apply_result ->
              LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edits}})
          end
        end)

      task_pid = task.pid
      1 = :erlang.trace(task_pid, true, [:send])
      send(task_pid, :apply_result)

      assert_receive {:trace, ^task_pid, :send, {:"$gen_call", {_from, _tag}, :text_snapshot},
                      ^buf}

      insert_tag = make_ref()

      send(
        buf,
        {:"$gen_call", {self(), insert_tag}, {:insert_text, "!", Minga.Buffer.EditSource.user()}}
      )

      :ok = :sys.resume(buf)
      assert_receive {^insert_tag, :ok}
      {new_state, effects} = Task.await(task)

      assert effects == [:render_now]
      assert Minga.Buffer.content(buf) == "!line one\nline two\nline three"
      assert NoticeWorkflow.message(new_state) =~ "Buffer changed"
    end

    test "does not apply edits to a read-only buffer" do
      state = base_state()
      buf = state.workspace.buffers.active
      version = Minga.Buffer.version(buf)
      :ok = Minga.Buffer.set_read_only(buf, true)
      ref = make_ref()
      state = track_format(state, ref, buf, version)

      edits = [
        %{
          "range" => %{
            "start" => %{"line" => 0, "character" => 0},
            "end" => %{"line" => 0, "character" => 8}
          },
          "newText" => "READ ONLY"
        }
      ]

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edits}})

      assert effects == [:render_now]
      assert Minga.Buffer.content(buf) =~ "line one"
      assert NoticeWorkflow.message(new_state) =~ "read-only"
    end

    test "drops edits when the target buffer exited" do
      state = base_state()
      buf = state.workspace.buffers.active
      version = Minga.Buffer.version(buf)
      ref = make_ref()
      state = track_format(state, ref, buf, version)
      monitor = Process.monitor(buf)
      Process.exit(buf, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^buf, :killed}

      edits = [
        %{
          "range" => %{
            "start" => %{"line" => 0, "character" => 0},
            "end" => %{"line" => 0, "character" => 8}
          },
          "newText" => "CLOSED"
        }
      ]

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edits}})

      assert effects == [:render_now]
      assert NoticeWorkflow.message(new_state) =~ "closed"
    end

    test "handles nil response (no formatting changes)" do
      state = base_state()
      buf = state.workspace.buffers.active
      ref = make_ref()
      state = track_format(state, ref, buf, Minga.Buffer.version(buf))

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, nil}})

      assert effects == [:render_now]
      assert NoticeWorkflow.message(new_state) =~ "No formatting changes"
    end

    test "empty edits release ownership without changing buffer state" do
      state = base_state()
      buf = state.workspace.buffers.active
      ref = make_ref()
      content = Minga.Buffer.content(buf)
      version = Minga.Buffer.version(buf)
      dirty? = Minga.Buffer.dirty?(buf)
      cursor = Minga.Buffer.cursor(buf)
      undo_source = BufferProcess.last_undo_source(buf)
      state = track_format(state, ref, buf, version)

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, []}})

      assert effects == [:render_now]
      assert Minga.Buffer.content(buf) == content
      assert Minga.Buffer.version(buf) == version
      assert Minga.Buffer.dirty?(buf) == dirty?
      assert Minga.Buffer.cursor(buf) == cursor
      assert BufferProcess.last_undo_source(buf) == undo_source
      refute LSPState.format_active?(new_state.lsp, ref)
      assert NoticeWorkflow.message(new_state) == "No formatting changes"
    end

    test "malformed successful response is skipped without crashing the handler" do
      state = base_state()
      buf = state.workspace.buffers.active
      ref = make_ref()
      state = track_format(state, ref, buf, Minga.Buffer.version(buf))

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, %{"edits" => :invalid}}})

      assert effects == [:render_now]
      assert Minga.Buffer.content(buf) == "line one\nline two\nline three"
      refute LSPState.format_active?(new_state.lsp, ref)
      assert NoticeWorkflow.message(new_state) == "Invalid LSP formatting response skipped"
    end

    test "handles error response" do
      state = base_state()
      buf = state.workspace.buffers.active
      ref = make_ref()
      state = track_format(state, ref, buf, Minga.Buffer.version(buf))

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:error, :timeout}})

      assert effects == [:render_now]
      assert NoticeWorkflow.message(new_state) =~ "Format error"
    end

    test "rejects invalid or overlapping server edits without changing content" do
      state = base_state()
      buf = state.workspace.buffers.active
      ref = make_ref()
      state = track_format(state, ref, buf, Minga.Buffer.version(buf))

      edits = [
        %{
          "range" => %{
            "start" => %{"line" => 0, "character" => 0},
            "end" => %{"line" => 0, "character" => 8}
          },
          "newText" => "first"
        },
        %{
          "range" => %{
            "start" => %{"line" => 0, "character" => 4},
            "end" => %{"line" => 0, "character" => 9}
          },
          "newText" => "second"
        }
      ]

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edits}})

      assert effects == [:render_now]
      assert Minga.Buffer.content(buf) == "line one\nline two\nline three"
      assert NoticeWorkflow.message(new_state) =~ "Invalid LSP"
    end
  end

  describe "format timer events" do
    test "spinner shows status when format is still pending" do
      state = base_state()
      ref = make_ref()
      buf = state.workspace.buffers.active
      state = track_format(state, ref, buf, 0)

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_format_spinner, ref})

      assert effects == [:render_now]
      assert NoticeWorkflow.message(new_state) =~ "Formatting"
    end

    test "spinner is no-op when format already completed" do
      state = base_state()
      ref = make_ref()

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_format_spinner, ref})

      assert effects == []
      assert new_state == state
    end

    test "cancellable shows Esc hint when format is still pending" do
      state = base_state()
      ref = make_ref()
      buf = state.workspace.buffers.active
      state = track_format(state, ref, buf, 0)

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_format_cancellable, ref})

      assert effects == [:render_now]
      assert NoticeWorkflow.message(new_state) =~ "Esc to cancel"
    end

    test "timeout drops pending and sets timeout status" do
      state = base_state()
      ref = make_ref()
      buf = state.workspace.buffers.active
      state = track_format(state, ref, buf, 0)

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_format_timeout, ref})

      assert effects == [:render_now]
      refute LSPState.format_active?(new_state.lsp, ref)
      assert NoticeWorkflow.message(new_state) =~ "timed out"
      assert_receive {:lsp_cancel, ^ref}
    end

    test "late response after timeout is ignored" do
      state = base_state()
      ref = make_ref()
      buf = state.workspace.buffers.active
      state = track_format(state, ref, buf, Minga.Buffer.version(buf))

      {timed_out, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_format_timeout, ref})

      assert_receive {:lsp_cancel, ^ref}

      edits = [
        %{
          "range" => %{
            "start" => %{"line" => 0, "character" => 0},
            "end" => %{"line" => 0, "character" => 8}
          },
          "newText" => "LATE"
        }
      ]

      {after_late, effects} =
        LspEventHandler.handle(timed_out, {:lsp_response, ref, {:ok, edits}})

      assert effects == [:render_now]
      assert Minga.Buffer.content(buf) == "line one\nline two\nline three"
      assert NoticeWorkflow.message(after_late) =~ "timed out"
    end

    test "timeout is no-op when format already completed" do
      state = base_state()
      ref = make_ref()

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_format_timeout, ref})

      assert effects == []
      assert new_state == state
    end
  end

  defp track_pending_request(
         state,
         ref,
         {:response, kind, client, buffer, version, tab_id, cursor}
       ) do
    %{
      state
      | lsp:
          LSPState.track_response_request(
            state.lsp,
            ref,
            kind,
            client,
            buffer,
            version,
            tab_id,
            cursor
          )
    }
  end

  defp track_pending_request(
         state,
         ref,
         {:completion_result, role, client, buffer, version, gen, trigger_pos}
       ) do
    %{
      state
      | lsp:
          LSPState.track_completion_result_request(
            state.lsp,
            ref,
            role,
            client,
            buffer,
            version,
            gen,
            trigger_pos
          )
    }
  end

  defp track_pending_request(
         state,
         ref,
         {:completion_resolve, client, buffer, version, gen, raw_item}
       ) do
    %{
      state
      | lsp:
          LSPState.track_completion_resolve_request(
            state.lsp,
            ref,
            client,
            buffer,
            version,
            gen,
            raw_item
          )
    }
  end

  defp track_pending_request(state, ref, {:signature_help, client, buffer, version, cursor}) do
    %{
      state
      | lsp:
          LSPState.track_signature_help_request(state.lsp, ref, client, buffer, version, cursor)
    }
  end

  defp track_format(state, ref, buffer, version, opts \\ []) do
    {path, _current_version, sequence} = Minga.Buffer.file_sync_revision(buffer)

    operation =
      FormatOperation.new(
        client: Keyword.get(opts, :client, start_fake_lsp_client()),
        ref: ref,
        buffer: buffer,
        identity: {path, version, sequence},
        encoding: Keyword.get(opts, :encoding, :utf8),
        spinner_timer: make_ref(),
        cancellable_timer: make_ref(),
        timeout_timer: make_ref()
      )

    %{state | lsp: (&LSPState.track_format(&1, operation)).(state.lsp)}
  end

  defp code_lens_response(title) do
    %{
      "range" => %{"start" => %{"line" => 0, "character" => 0}},
      "command" => %{"title" => title}
    }
  end

  defp unresolved_code_lens_response do
    %{"range" => %{"start" => %{"line" => 0, "character" => 0}}, "data" => %{"id" => 1}}
  end

  defp inlay_hint_response(label) do
    %{"position" => %{"line" => 0, "character" => 0}, "label" => label}
  end

  defp lsp_location(buffer, line, col) do
    %{
      "uri" => Minga.LSP.SyncServer.path_to_uri(Minga.Buffer.file_path(buffer)),
      "range" => %{"start" => %{"line" => line, "character" => col}}
    }
  end

  defp switch_to_fake_shell(state) do
    table = Module.concat(__MODULE__, "Sidebar#{System.unique_integer([:positive])}")
    start_supervised!({Sidebar, name: table, notify: false})
    extension_surfaces = ExtensionSurfaces.new(sidebar_registry: table)
    ShellWorkflow.switch(%{state | extension_surfaces: extension_surfaces}, :fake)
  end

  defp base_state do
    buffer_state("line one\nline two\nline three")
  end

  defp buffer_state(content) do
    buffer = start_supervised!({BufferProcess, content: content}, id: {:buffer, make_ref()})
    workspace = workspace_for(buffer)

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      workspace: workspace
    }
  end

  defp register_lsp_client(buffer, client) do
    Minga.LSP.SyncServer.put_clients(buffer, [client])

    on_exit(fn ->
      try do
        Minga.LSP.SyncServer.remove_buffer(buffer)
      rescue
        ArgumentError -> :ok
      end
    end)
  end

  defp document_context(client, buffer) do
    snapshot = Minga.Buffer.text_snapshot(buffer)
    uri = Minga.LSP.SyncServer.path_to_uri(Minga.Buffer.file_path(buffer))

    %Minga.LSP.DocumentContext{
      client: client,
      buffer: buffer,
      uri: uri,
      buffer_revision: snapshot.version,
      buffer_sequence: snapshot.sequence,
      lsp_version: 1,
      workspace_baselines: workspace_baselines([buffer]),
      encoding: :utf16
    }
  end

  defp workspace_baselines(buffers) do
    Map.new(buffers, fn buffer ->
      uri = buffer |> Minga.Buffer.file_path() |> Minga.LSP.SyncServer.path_to_uri()
      {uri, Minga.LSP.Client.OpenDocument.open(uri, buffer, Minga.Buffer.text_snapshot(buffer))}
    end)
  end

  defp rename_target_edit do
    %{
      "range" => %{
        "start" => %{"line" => 0, "character" => 2},
        "end" => %{"line" => 0, "character" => 8}
      },
      "newText" => "renamed"
    }
  end

  # Publishes one displayed row for `line` and rests the pointer on `utf16_offset` within it.
  defp point_at(state, line, utf16_offset) do
    buffer = state.workspace.buffers.active
    window_id = state.workspace.windows.active
    [text] = Minga.Buffer.lines(buffer, line, 1)

    row = %Row{
      row_id: 7,
      row_type: :normal,
      buf_line: line,
      text: text,
      spans: [],
      content_hash: Row.compute_hash(text, [])
    }

    offset_map = SourceOffsetMap.new(text, text, Minga.Core.Decorations.new(), line)
    visual = VisualRow.new(row, offset_map, 0, String.length(text), 0)
    version = Minga.Buffer.version(buffer)
    presentation_id = System.unique_integer([:positive])

    presentation =
      TextPresentation.new(
        window_id,
        buffer,
        version,
        :displayed,
        {:windowed, {visual}},
        presentation_id
      )

    index = TextInteractionIndex.new() |> TextInteractionIndex.publish(presentation)
    :ok = TextInteractionIndex.activate(index, window_id, presentation_id)
    render = Render.connect_renderer(state.render, self(), TextInteractionIndex.reader(index))

    event =
      TextEvent.new(%{
        window_id: window_id,
        presentation_id: presentation_id,
        row_index: 0,
        row_id: 7,
        utf16_offset: utf16_offset,
        button: :none,
        event_type: :motion,
        mods: 0,
        click_count: 1,
        scroll_x: 0,
        scroll_y: 0,
        anchor: {0, utf16_offset}
      })

    {mouse, _timer, _schedule?} =
      Mouse.prepare_hover(state.workspace.mouse, 0, utf16_offset, text_event: event)

    %{state | render: render, workspace: SessionState.set_mouse(state.workspace, mouse)}
  end

  defp move_hover_pointer(state, anchor) do
    window = state.workspace.windows.active
    buffer = state.workspace.buffers.active

    target =
      MingaEditor.Mouse.Target.Text.new(%{
        window_id: window,
        buffer: buffer,
        source_version: Minga.Buffer.version(buffer),
        line: 2,
        byte: 1
      })

    event =
      TextEvent.new(%{
        window_id: window,
        presentation_id: 1,
        row_index: 2,
        row_id: 1,
        utf16_offset: 1,
        button: :none,
        event_type: :motion,
        mods: 0,
        click_count: 1,
        scroll_x: 0,
        scroll_y: 0,
        anchor: anchor
      })

    MingaEditor.Mouse.handle_text_event(state, event, target)
  end

  defp place_secondary_outside_active_tab(state, buffer, placement) do
    buffers = Buffers.replace_list(state.workspace.buffers, [state.workspace.buffers.active], 0)
    state = %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}

    case placement do
      :inactive_tab ->
        tabs = TabBar.new(Tab.new_file(1, "active.ex"))
        {tabs, secondary} = TabBar.insert(tabs, :file, "secondary.ex")

        tabs =
          TabBar.update_context(tabs, secondary.id, TabContext.snapshot(workspace_for(buffer)))

        tabs = TabBar.update_context(tabs, 1, TabContext.snapshot(state.workspace))

        shell =
          MingaEditor.Shell.Traditional.State.install_tab_bar(
            Runtime.state(state.shell_runtime),
            tabs
          )

        %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell)}

      :retained ->
        BufferRegistry.retain_unplaced_file(state, buffer)
    end
  end

  defp file_buffer_state(content) do
    path =
      Path.join(
        System.tmp_dir!(),
        "lsp-event-handler-#{System.unique_integer([:positive])}.ex"
      )

    File.write!(path, content)
    on_exit(fn -> File.rm(path) end)

    buffer =
      start_supervised!(
        {BufferProcess, file_path: path, content: content},
        id: {:buffer, make_ref()}
      )

    workspace = workspace_for(buffer)

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      workspace: workspace
    }
  end

  defp two_file_buffer_state(target_content \\ "inactive\n") do
    inactive_path = tmp_lsp_path("inactive")
    active_path = tmp_lsp_path("active")
    File.write!(inactive_path, target_content)
    File.write!(active_path, "active\n")
    on_exit(fn -> File.rm(inactive_path) end)
    on_exit(fn -> File.rm(active_path) end)

    inactive_buffer =
      start_supervised!(
        {BufferProcess, file_path: inactive_path, content: target_content},
        id: {:buffer, make_ref()}
      )

    active_buffer =
      start_supervised!(
        {BufferProcess, file_path: active_path, content: "active\n"},
        id: {:buffer, make_ref()}
      )

    active_viewport = %{MingaEditor.Viewport.new(9, 80, 0) | top: 7}
    terminal_viewport = %{MingaEditor.Viewport.new(3, 80) | top: 2}
    workspace = workspace_for(active_buffer)
    active_window = Window.set_viewport(workspace.windows.map[1], active_viewport)

    workspace = %{
      workspace
      | buffers: %Buffers{
          active: active_buffer,
          list: [inactive_buffer, active_buffer],
          active_index: 1
        },
        windows: %{workspace.windows | map: %{1 => active_window}}
    }

    {%EditorState{
       frontend: %MingaEditor.State.Frontend{
         port_manager: self(),
         terminal_viewport: terminal_viewport
       },
       workspace: workspace
     }, inactive_path, active_path}
  end

  defp buffer_that_dies_on_version(path) do
    test = self()

    spawn(fn ->
      receive do
        {:"$gen_call", from, :file_path} ->
          GenServer.reply(from, path)
          stale_version_buffer_loop(path)

        other ->
          send(test, {:unexpected_stale_buffer_message, other})
      end
    end)
  end

  defp stale_version_buffer_loop(path) do
    receive do
      {:"$gen_call", from, :file_path} ->
        GenServer.reply(from, path)
        stale_version_buffer_loop(path)

      {:"$gen_call", from, :cursor} ->
        GenServer.reply(from, {0, 1})
        stale_version_buffer_loop(path)

      {:"$gen_call", _from, :version} ->
        exit(:version_probe)
    end
  end

  defp buffer_that_dies_on_cursor_context do
    test = self()

    spawn(fn ->
      receive do
        {:"$gen_call", _from, :cursor_context} ->
          send(test, {:buffer_cursor_context_requested, self()})
          exit(:context_probe)

        other ->
          send(test, {:unexpected_context_death_buffer_message, other})
      end
    end)
  end

  defp tmp_lsp_path(name) do
    Path.join(
      System.tmp_dir!(),
      "lsp-event-handler-#{name}-#{System.unique_integer([:positive])}.ex"
    )
  end

  defp workspace_for(buffer) do
    %MingaEditor.Session.State{
      editing: VimState.new(),
      buffers: %Buffers{active: buffer, list: [buffer], active_index: 0},
      windows: %Windows{
        tree: WindowTree.new(1),
        map: %{1 => Window.new(1, buffer, 24, 80)},
        active: 1,
        next_id: 2
      }
    }
  end

  defp start_fake_lsp_client(valid_wire_version \\ 1, workspace_baselines \\ %{}) do
    parent = self()

    start_supervised!(
      {Task, fn -> fake_lsp_client_loop(parent, valid_wire_version, workspace_baselines) end},
      id: {:fake_lsp_client, make_ref()}
    )
  end

  defp fake_lsp_client_loop(parent, valid_wire_version, workspace_baselines) do
    receive do
      {:"$gen_call", from, :capabilities} ->
        GenServer.reply(from, %{
          "codeLensProvider" => true,
          "inlayHintProvider" => true,
          "documentHighlightProvider" => true,
          "selectionRangeProvider" => true
        })

        fake_lsp_client_loop(parent, valid_wire_version, workspace_baselines)

      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)
        fake_lsp_client_loop(parent, valid_wire_version, workspace_baselines)

      {:"$gen_call", from, :ready_encoding} ->
        GenServer.reply(from, {:ok, :utf16})
        fake_lsp_client_loop(parent, valid_wire_version, workspace_baselines)

      {:"$gen_call", from,
       {:request_document, uri, buffer, snapshot, method, params, caller, ref}} ->
        workspace_baselines =
          Map.put(
            workspace_baselines,
            uri,
            Minga.LSP.Client.OpenDocument.open(uri, buffer, snapshot)
          )

        context = %Minga.LSP.DocumentContext{
          client: self(),
          buffer: buffer,
          uri: uri,
          buffer_revision: snapshot.version,
          buffer_sequence: snapshot.sequence,
          lsp_version: 1,
          encoding: :utf16,
          workspace_baselines: workspace_baselines
        }

        send(parent, {:lsp_request, method, params, caller, ref})
        GenServer.reply(from, {:ok, ref, context})
        fake_lsp_client_loop(parent, valid_wire_version, workspace_baselines)

      {:"$gen_call", from,
       {:validate_document_version, _uri, wire_version, _buffer, _revision, _sequence}} ->
        result = if wire_version == valid_wire_version, do: :ok, else: {:error, :version_mismatch}
        GenServer.reply(from, result)
        fake_lsp_client_loop(parent, valid_wire_version, workspace_baselines)

      {:"$gen_cast", {:cancel_request, ref}} ->
        send(parent, {:lsp_cancel, ref})
        fake_lsp_client_loop(parent, valid_wire_version, workspace_baselines)

      {:"$gen_cast", {:async_request, method, params, caller, ref}} ->
        send(parent, {:lsp_request, method, params, caller, ref})
        fake_lsp_client_loop(parent, valid_wire_version, workspace_baselines)

      _other ->
        fake_lsp_client_loop(parent, valid_wire_version, workspace_baselines)
    end
  end
end
