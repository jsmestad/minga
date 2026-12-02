# credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
# credo:disable-for-this-file Credo.Check.Refactor.Nesting

defmodule MingaEditor.Commands.BufferManagement do
  @moduledoc """
  Buffer management commands: save/reload/quit, buffer list/navigation/kill,
  ex-command dispatch, and line number style cycling.
  """

  use MingaEditor.Commands.Provider

  alias MingaAgent.Session
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaAgent.ProjectView
  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Project.FileRef, as: ProjectFileRef
  alias Minga.Config

  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.EditPublication
  alias MingaEditor.BottomPanel
  alias MingaEditor.Commands
  alias MingaEditor.Commands.Helpers
  alias MingaEditor.ConfigReloadEffect
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Commands.Movement
  alias MingaEditor.Commands.Search, as: SearchCommands
  alias MingaEditor.FileTree.Mutation, as: FileTreeMutation
  alias MingaEditor.Frontend.Capabilities, as: FrontendCapabilities
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.HighlightSync
  alias MingaEditor.PickerUI
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Frontend, as: FrontendState
  alias MingaEditor.State.QuitPrompt
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Agent
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.Workspace.Agent, as: WorkspaceAgent
  alias MingaEditor.State.TabBar
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.Shell.Workflow
  alias MingaEditor.State.Workspace, as: WorkspaceModel
  alias MingaEditor.State.WorkspaceReview
  alias MingaEditor.VimState
  alias Minga.Frontend.WaitRequests
  alias MingaEditor.Window
  alias Minga.Mode
  alias MingaEditor.UI.Popup.Lifecycle, as: PopupLifecycle
  alias MingaEditor.WorkspaceWorkflow

  @type state :: EditorState.t()
  @typep save_result :: {:ok, state()} | {:error, state()}
  @type save_action ::
          :save
          | {:save_quit, Tab.id() | nil}
          | {:save_as, Buffer.save_intent()}
          | {:quit_save, QuitPrompt.origin(), [{pid(), String.t()}], String.t()}
  @type save_continuation :: {:save_after_format, pid(), non_neg_integer(), save_action()}
  @type format_terminal ::
          {:committed, non_neg_integer()} | :unchanged | {:failed, term()} | :stale | :canceled
  @typep kill_intent :: :ordinary | :force

  @application_quit_retry_ms 10

  # `:gated` exits only when no agent edits are staged; `:discard` is a force or
  # abort exit that discards them explicitly.
  @typep exit_intent :: :gated | :discard

  @spec execute(state(), Mode.command()) :: state()

  # ── Save / quit ───────────────────────────────────────────────────────────

  @doc "Begins a native application-quit handshake without consulting confirm_quit."
  @spec handle_application_quit_request(state(), non_neg_integer()) :: state()
  def handle_application_quit_request(%EditorState{} = state, request_id)
      when request_id in 0..0xFFFFFFFF do
    case MingaEditor.State.Session.begin_application_quit(state.session, request_id) do
      {:started, session} ->
        state = EditorState.accept_application_quit_transition(state, session)

        with {:ok, state} <- FileTreeMutation.require_idle(state),
             {:ok, state} <- DraftWorkflow.before_close(state, :all),
             {:ok, state} <- EditPublication.before_quit(state) do
          begin_application_quit_resolution(state, request_id)
        else
          {_refused, state} ->
            prepare_application_quit_response(
              state,
              request_id,
              :inventory,
              :cancelled,
              0,
              "",
              ""
            )
        end

      # A repeated request keeps waiting for the answer already being given.
      {:duplicate, _session} ->
        state

      {:stale, _session} ->
        state
    end
  end

  @doc "Applies a correlated decision to the active native application-quit handshake."
  @spec handle_application_quit_decision(
          state(),
          non_neg_integer(),
          MingaEditor.Frontend.Protocol.application_quit_decision()
        ) :: state()
  def handle_application_quit_decision(%EditorState{} = state, request_id, decision) do
    state
    |> clear_application_quit_prompt(request_id)
    |> decide_application_quit(request_id, decision)
  end

  @spec clear_application_quit_prompt(state(), non_neg_integer()) :: state()
  defp clear_application_quit_prompt(
         %EditorState{session: %{pending_quit: %QuitPrompt{origin: {:application, request_id}}}} =
           state,
         request_id
       ),
       do: %{state | session: MingaEditor.State.Session.clear_quit_request(state.session)}

  defp clear_application_quit_prompt(state, _request_id), do: state

  @spec decide_application_quit(
          state(),
          non_neg_integer(),
          MingaEditor.Frontend.Protocol.application_quit_decision()
        ) :: state()
  defp decide_application_quit(
         %EditorState{session: %{application_quit: {:awaiting_decision, request_id}}} = state,
         request_id,
         :cancel
       ) do
    prepare_application_quit_response(state, request_id, :cancel, :cancelled, 0, "", "")
  end

  defp decide_application_quit(
         %EditorState{session: %{application_quit: {:awaiting_decision, request_id}}} = state,
         request_id,
         :discard
       ) do
    prepare_application_quit_response(
      state,
      request_id,
      :discard,
      :proceeding,
      0,
      "",
      ""
    )
  end

  defp decide_application_quit(%EditorState{} = state, request_id, :save) do
    case MingaEditor.State.Session.start_application_quit_save(state.session, request_id) do
      {:ok, session} ->
        state = EditorState.accept_application_quit_transition(state, session)
        save_quit_buffers(state, {:application, request_id}, dirty_quit_buffers(state))

      :stale ->
        state
    end
  end

  defp decide_application_quit(%EditorState{} = state, _request_id, _decision), do: state

  @doc "Retries one correlated lifecycle response after temporary transport pressure."
  @spec retry_application_quit_response(
          state(),
          non_neg_integer(),
          MingaEditor.Frontend.Protocol.application_quit_outcome(),
          non_neg_integer(),
          String.t(),
          String.t()
        ) :: state()
  def retry_application_quit_response(
        %EditorState{} = state,
        request_id,
        :proceeding,
        dirty_count,
        buffer_name,
        detail
      ) do
    case MingaEditor.State.Session.reconcile_application_quit_proceeding(
           state.session,
           request_id
         ) do
      {:inventory, session} ->
        state = EditorState.accept_application_quit_transition(state, session)
        begin_application_quit_resolution(state, request_id)

      {:save, session} ->
        state = EditorState.accept_application_quit_transition(state, session)
        save_quit_buffers(state, {:application, request_id}, dirty_quit_buffers(state))

      {:discard, _session} ->
        deliver_application_quit_response(
          state,
          request_id,
          :proceeding,
          dirty_count,
          buffer_name,
          detail
        )

      :stale ->
        state
    end
  end

  # A retried Needs decision shows the quit prompt once it is delivered, with what is at stake by then.
  def retry_application_quit_response(
        %EditorState{
          session: %{application_quit: {:responding, request_id, :inventory, :needs_decision}}
        } = state,
        request_id,
        :needs_decision,
        dirty_count,
        buffer_name,
        detail
      ) do
    state =
      deliver_application_quit_response(
        state,
        request_id,
        :needs_decision,
        dirty_count,
        buffer_name,
        detail
      )

    case quit_prompt(state, {:application, request_id}, true) do
      %QuitPrompt{} = prompt -> show_application_quit_prompt(state, request_id, prompt)
      nil -> decide_application_quit(state, request_id, :discard)
    end
  end

  def retry_application_quit_response(
        %EditorState{session: %{application_quit: {:responding, request_id, _intent, outcome}}} =
          state,
        request_id,
        outcome,
        dirty_count,
        buffer_name,
        detail
      ) do
    deliver_application_quit_response(
      state,
      request_id,
      outcome,
      dirty_count,
      buffer_name,
      detail
    )
  end

  def retry_application_quit_response(
        %EditorState{} = state,
        _request_id,
        _outcome,
        _dirty_count,
        _buffer_name,
        _detail
      ),
      do: state

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :save) do
    case MingaEditor.Agent.QueuedInputEdit.save_if_active(state) do
      {:handled, state} ->
        state

      :not_editing_queued_input ->
        case Buffer.file_path(buf) do
          nil -> save_unnamed_buffer(state, buf)
          _path -> save_named_buffer(state)
        end
    end
  end

  def execute(state, :open_file_dialog), do: request_file_dialog(state, :open)

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :save_as_dialog)
      when is_pid(buf),
      do: request_file_dialog(state, {:save_as, buf})

  def execute(state, :save_as_dialog), do: NoticeWorkflow.publish(state, "No active buffer")

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :force_save) do
    case Buffer.force_save(buf) do
      :ok ->
        name = Helpers.buffer_display_name(buf)
        NoticeWorkflow.publish(state, "Wrote #{name} (force)")

      {:error, :no_file_path} ->
        NoticeWorkflow.publish(
          state,
          "No file name — use :w <filename>"
        )

      {:error, reason} ->
        NoticeWorkflow.publish(
          state,
          "Force save failed: #{inspect(reason)}"
        )
    end
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :reload) do
    case Buffer.reload(buf) do
      :ok ->
        name = Helpers.buffer_display_name(buf)
        NoticeWorkflow.publish(state, "Reloaded #{name}")

      {:error, :no_file_path} ->
        NoticeWorkflow.publish(state, "No file to reload")

      {:error, reason} ->
        NoticeWorkflow.publish(
          state,
          "Reload failed: #{inspect(reason)}"
        )
    end
  end

  def execute(state, :quit) do
    maybe_confirm_quit(state, :quit)
  end

  def execute(state, :quit_prompt_save), do: answer_quit_prompt(state, :save)
  def execute(state, :quit_prompt_discard), do: answer_quit_prompt(state, :discard)
  def execute(state, :quit_prompt_cancel), do: answer_quit_prompt(state, :cancel)

  def execute(state, :force_quit) do
    state
    |> cancel_active_wait_request("discarded without saving")
    |> close_tab_or_quit(:discard)
  end

  # From the project home (no tab active), closing a tab behind it keeps the home.
  # Closing a background tab from another tab keeps that tab the same way.
  def execute(
        %{shell_runtime: %{state: %{tab_bar: %TabBar{active_id: nil}}}} = state,
        {:close_tab, id}
      )
      when is_integer(id) do
    state = close_targeted_tab(state, id)

    case MingaEditor.Shell.Runtime.active_tab(state.shell_runtime) do
      nil -> state
      _restored -> MingaEditor.TabWorkflow.leave_to_home(state)
    end
  end

  def execute(state, {:close_tab, id}) when is_integer(id) do
    close_targeted_tab(state, id)
  end

  def execute(state, :close_other_tabs), do: close_other_tabs(state)
  def execute(state, :kill_other_buffers), do: close_other_tabs(state)
  def execute(state, :close_tabs_to_right), do: close_tabs_to_right(state)
  def execute(state, :kill_all_buffers), do: close_all_file_tabs(state)
  def execute(state, :quit_all), do: maybe_confirm_quit(state, :quit_all)

  def execute(state, :force_quit_all) do
    if any_buffer_dirty?(state), do: WaitRequests.cancel_all("discarded without saving")

    shutdown_editor(state, :discard)
  end

  def execute(state, :abort_quit), do: abort_quit_editor(state)

  # ── Buffer navigation ─────────────────────────────────────────────────────

  def execute(state, :buffer_list) do
    MingaEditor.FindFileWorkflow.open_switcher(state)
  end

  def execute(state, :buffer_list_all) do
    PickerUI.open(state, MingaEditor.UI.Picker.BufferAllSource)
  end

  def execute(state, :buffer_next), do: next_buffer(state)
  def execute(state, :buffer_prev), do: prev_buffer(state)
  def execute(state, :tab_next), do: next_tab(state)
  def execute(state, :tab_prev), do: prev_tab(state)
  def execute(state, :pin_tab), do: toggle_tab_pin(state)
  def execute(state, :unpin_tab), do: unpin_active_tab(state)
  def execute(state, :move_tab_left), do: move_active_tab(state, :left)
  def execute(state, :move_tab_right), do: move_active_tab(state, :right)

  def execute(state, :kill_buffer), do: kill_active_tab(state, :ordinary)

  def execute(state, :force_kill_buffer), do: kill_active_tab(state, :force)

  def execute(state, :new_buffer) do
    n = next_new_buffer_number(state.workspace.buffers.list)
    name = "Untitled-#{n}"

    case DynamicSupervisor.start_child(
           Minga.Buffer.Supervisor,
           {Minga.Buffer,
            content: "", buffer_name: name, options_server: state.interaction.options_server}
         ) do
      {:ok, pid} ->
        Commands.add_buffer(state, pid)

      {:error, reason} ->
        Minga.Log.error(:editor, "Failed to create buffer: #{inspect(reason)}")
        state
    end
  end

  def execute(state, :view_messages), do: view_messages(state)
  def execute(state, :view_warnings), do: view_warnings(state)

  def execute(state, {:open_special_buffer, buffer_name, buffer_pid})
      when is_binary(buffer_name) and is_pid(buffer_pid) do
    open_special_buffer(state, buffer_name, buffer_pid)
  end

  # ── Line number style ─────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :cycle_line_numbers)
      when is_pid(buf) do
    current = Buffer.get_option(buf, :line_numbers)

    next =
      case current do
        :hybrid -> :absolute
        :absolute -> :relative
        :relative -> :none
        :none -> :hybrid
      end

    Buffer.set_option(buf, :line_numbers, next)
    state
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :toggle_wrap) when is_pid(buf) do
    current = Buffer.get_option(buf, :wrap)
    Buffer.set_option(buf, :wrap, !current)
    label = if current, do: "nowrap", else: "wrap"
    NoticeWorkflow.publish(state, "wrap #{label}")
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :toggle_invisible)
      when is_pid(buf) do
    current = Buffer.get_option(buf, :show_invisible)
    Buffer.set_option(buf, :show_invisible, !current)
    label = if current, do: "off", else: "on"
    NoticeWorkflow.publish(state, "invisible #{label}")
  end

  # ── Ex commands ───────────────────────────────────────────────────────────

  def execute(state, {:execute_ex_command, {:save, []}}) do
    execute(state, :save)
  end

  def execute(state, {:execute_ex_command, {:force_save, []}}) do
    execute(state, :force_save)
  end

  def execute(state, {:execute_ex_command, {:force_edit, []}}) do
    execute(state, :reload)
  end

  def execute(state, {:execute_ex_command, {:checktime, []}}) do
    Minga.FileWatcher.check_all()
    state
  end

  def execute(state, {:execute_ex_command, {:quit, []}}) do
    execute(state, :quit)
  end

  def execute(state, {:execute_ex_command, {:force_quit, []}}),
    do: execute(state, :force_quit)

  def execute(state, {:execute_ex_command, {:quit_all, []}}),
    do: execute(state, :quit_all)

  def execute(state, {:execute_ex_command, {:force_quit_all, []}}),
    do: execute(state, :force_quit_all)

  def execute(state, {:execute_ex_command, {:abort_quit, []}}),
    do: execute(state, :abort_quit)

  def execute(state, {:execute_ex_command, {:save_as, [path]}}) do
    save_buffer_as(state, path, overwrite: false)
  end

  def execute(state, {:execute_ex_command, {:force_save_as, [path]}}) do
    save_buffer_as(state, path, overwrite: true)
  end

  def execute(state, {:execute_ex_command, {:save_quit, []}}) do
    case save_active_buffer(state, :save_quit) do
      {:ok, state} -> state
      {:pending, state} -> state
      {:error, state} -> state
    end
  end

  def execute(state, {:execute_ex_command, {:save_quit_all, []}}) do
    case save_all_buffers(state) do
      {:ok, state} -> with_durable_drafts(state, :all, &shutdown_editor/1)
      {:error, state} -> state
    end
  end

  def execute(state, {:execute_ex_command, {:edit, file_path}}) do
    state
    |> Workflow.ensure_available()
    |> open_file_in_active_workspace(file_path)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:goto_line, line_num}}
      ) do
    target_line = max(0, line_num - 1)
    Buffer.move_to(buf, {target_line, 0})
    state
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:set, :number}}
      )
      when is_pid(buf) do
    Buffer.set_option(buf, :line_numbers, :absolute)
    state
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:set, :nonumber}}
      )
      when is_pid(buf) do
    Buffer.set_option(buf, :line_numbers, :none)
    state
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:set, :relativenumber}}
      )
      when is_pid(buf) do
    current = Buffer.get_option(buf, :line_numbers)

    next =
      case current do
        :absolute -> :hybrid
        _ -> :relative
      end

    Buffer.set_option(buf, :line_numbers, next)
    state
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:set, :norelativenumber}}
      )
      when is_pid(buf) do
    current = Buffer.get_option(buf, :line_numbers)

    next =
      case current do
        :hybrid -> :absolute
        _ -> :none
      end

    Buffer.set_option(buf, :line_numbers, next)
    state
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:set, :wrap}}
      )
      when is_pid(buf) do
    Buffer.set_option(buf, :wrap, true)
    state
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:set, :nowrap}}
      )
      when is_pid(buf) do
    Buffer.set_option(buf, :wrap, false)
    state
  end

  # ── :setglobal — writes to the global Options agent ───────────────────────

  def execute(state, {:execute_ex_command, {:setglobal, :number}}) do
    Config.set_option(:line_numbers, :absolute)
    state
  end

  def execute(state, {:execute_ex_command, {:setglobal, :nonumber}}) do
    Config.set_option(:line_numbers, :none)
    state
  end

  def execute(state, {:execute_ex_command, {:setglobal, :relativenumber}}) do
    current = Config.get(:line_numbers)

    next =
      case current do
        :absolute -> :hybrid
        _ -> :relative
      end

    Config.set_option(:line_numbers, next)
    state
  end

  def execute(state, {:execute_ex_command, {:setglobal, :norelativenumber}}) do
    current = Config.get(:line_numbers)

    next =
      case current do
        :hybrid -> :absolute
        _ -> :none
      end

    Config.set_option(:line_numbers, next)
    state
  end

  def execute(state, {:execute_ex_command, {:setglobal, :wrap}}) do
    Config.set_option(:wrap, true)
    state
  end

  def execute(state, {:execute_ex_command, {:setglobal, :nowrap}}) do
    Config.set_option(:wrap, false)
    state
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:substitute, pattern, replacement, flags}}
      ) do
    global? = :global in flags
    confirm? = :confirm in flags

    if confirm? do
      SearchCommands.start_substitute_confirm(state, buf, pattern, replacement, global?)
    else
      SearchCommands.execute_substitute(state, buf, pattern, replacement, global?)
    end
  end

  def execute(state, {:execute_ex_command, {:new_buffer, []}}) do
    execute(state, :new_buffer)
  end

  def execute(state, {:execute_ex_command, {:view_warnings, []}}) do
    execute(state, :view_warnings)
  end

  def execute(state, {:execute_ex_command, {:reload_highlights, []}}) do
    HighlightSync.setup_for_buffer(state)
  end

  def execute(state, {:execute_ex_command, {:split_vertical, []}}) do
    Movement.execute(state, :split_vertical)
  end

  def execute(state, {:execute_ex_command, {:split_horizontal, []}}) do
    Movement.execute(state, :split_horizontal)
  end

  def execute(state, {:execute_ex_command, {:window_close, []}}) do
    Movement.execute(state, :window_close)
  end

  def execute(state, {:execute_ex_command, {:set_filetype, [name]}}) do
    case resolve_filetype(name) do
      {:ok, filetype} -> apply_filetype_change(state, filetype)
      {:error, message} -> NoticeWorkflow.publish(state, message)
    end
  end

  def execute(state, {:execute_ex_command, {:buffers, []}}) do
    execute(state, :buffer_list_all)
  end

  def execute(state, {:execute_ex_command, {:buffer_next, []}}) do
    execute(state, :buffer_next)
  end

  def execute(state, {:execute_ex_command, {:buffer_prev, []}}) do
    execute(state, :buffer_prev)
  end

  def execute(state, {:execute_ex_command, {:pin_tab, []}}) do
    execute(state, :pin_tab)
  end

  def execute(state, {:execute_ex_command, {:unpin_tab, []}}) do
    execute(state, :unpin_tab)
  end

  def execute(state, {:execute_ex_command, {:move_tab_left, []}}) do
    execute(state, :move_tab_left)
  end

  def execute(state, {:execute_ex_command, {:move_tab_right, []}}) do
    execute(state, :move_tab_right)
  end

  def execute(
        %{workspace: %{buffers: %{active: buffer}, editing: %{mode_state: mode}}} = state,
        {:execute_ex_command, {command, :visual, argument}}
      )
      when is_pid(buffer) and command in [:sort, :normal] do
    case mode do
      %Minga.Mode.CommandState{visual_lines: {^buffer, version, first, last}} ->
        if Buffer.version(buffer) == version do
          execute(
            state,
            {:execute_ex_command, {command, {:absolute, first + 1, last + 1}, argument}}
          )
        else
          stale_ex_selection(state)
        end

      _ ->
        stale_ex_selection(state)
    end
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:sort, range, flags}}
      )
      when is_pid(buf) do
    execute_sort(state, buf, range, flags)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:minga_review, range, decision}}
      )
      when is_pid(buf) do
    execute_minga_review(state, buf, range, decision)
  end

  def execute(state, {:execute_ex_command, {:task_review, []}}) do
    MingaEditor.Shell.Traditional.TaskReviewWorkflow.open_quickfix(state)
  end

  def execute(state, {:execute_ex_command, {:quickfix_do, command}}) do
    MingaEditor.QuickfixWorkflow.each(state, command)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:read, filename}}
      )
      when is_pid(buf) and is_binary(filename) do
    execute_read(state, buf, filename)
  end

  def execute(
        state,
        {:execute_ex_command, {:shell_command, command}}
      )
      when is_binary(command) do
    execute_shell_command(state, command)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:global, pattern, command}}
      )
      when is_pid(buf) and is_binary(pattern) and is_binary(command) do
    execute_global(state, buf, pattern, command)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:execute_ex_command, {:normal, range, keys}}
      )
      when is_pid(buf) and is_binary(keys) do
    execute_normal(state, buf, range, keys)
  end

  def execute(state, {:execute_ex_command, {:terminal, []}}) do
    execute_terminal(state)
  end

  def execute(state, {:execute_ex_command, {:unknown, raw}}) do
    Minga.Log.debug(:editor, "Unknown ex command: #{raw}")
    state
  end

  # ── Open config file ─────────────────────────────────────────────────────

  def execute(
        %{feedback: %{config_problem: {%Minga.Config.LoadFailure{path: path, line: line}, id}}} =
          state,
        :open_config
      ) do
    result =
      BufferRegistry.open_or_activate_path(state, path,
        existing_target: :tab,
        start_opts: [allow_missing: true]
      )

    case result do
      {:ok, opened, buffer, _disposition} ->
        if line, do: Buffer.move_to(buffer, {line - 1, 0})
        %{opened | feedback: MingaEditor.State.Feedback.dismiss_notification(opened.feedback, id)}

      {:error, reason} ->
        NoticeWorkflow.publish(state, "Could not open #{path}: #{inspect(reason)}")
    end
  end

  def execute(state, :open_config) do
    config_path =
      try do
        Config.config_path()
      catch
        :exit, _ -> Path.join(Minga.UserPaths.config_dir!(), "config.exs")
      end

    config_dir = Path.dirname(config_path)
    File.mkdir_p(config_dir)

    unless File.exists?(config_path) do
      File.write!(config_path, """
      use Minga.Config

      # Options
      # set :tab_width, 2
      # set :line_numbers, :hybrid
      # set :autopair, true
      # set :scroll_margin, 5

      # Font (GUI backend only; no effect in TUI mode)
      # set :font_family, "JetBrains Mono"
      # set :font_size, 14
      # set :font_weight, :regular
      # set :font_ligatures, true

      # Per-filetype overrides
      # for_filetype :go, tab_width: 8
      # for_filetype :python, tab_width: 4

      # Keybindings
      # bind :normal, "SPC g s", :git_status, "Git status"

      # Custom commands
      # command :git_status, "Show git status" do
      #   {output, _} = System.cmd("git", ["status", "--short"])
      #   Minga.API.message(output)
      # end

      # Hooks
      # on :after_save, fn _buf, path ->
      #   System.cmd("mix", ["format", path])
      # end
      """)
    end

    case Commands.start_buffer(config_path, state.interaction.options_server) do
      {:ok, pid} ->
        MingaEditor.Handlers.BufferRegistry.add_buffer(state, pid)

      {:error, reason} ->
        Minga.Log.warning(:editor, "Failed to open config: #{inspect(reason)}")
        state
    end
  end

  @doc "Applies a correlated native file-dialog result to its BEAM-owned origin."
  @spec handle_file_dialog_result(
          state(),
          non_neg_integer(),
          :cancel | {:open, [String.t()]} | {:save_as, String.t()}
        ) :: state()
  def handle_file_dialog_result(%EditorState{} = state, request_id, result)
      when request_id in 0..0xFFFFFFFF do
    case FrontendState.take_file_dialog(state.frontend, request_id) do
      {:ok, request, frontend} ->
        state
        |> EditorState.accept_file_dialog_transition(frontend)
        |> apply_file_dialog_result(request, result)

      :stale ->
        Minga.Log.warning(:editor, "Ignored stale native file-dialog result #{request_id}")
        state
    end
  end

  @spec save_unnamed_buffer(state(), pid()) :: state()
  defp save_unnamed_buffer(state, buf) do
    if FrontendCapabilities.gui?(state.frontend.capabilities) do
      request_file_dialog(state, {:save_as, buf})
    else
      NoticeWorkflow.publish(state, "No file name — use :w <filename>")
    end
  end

  @spec save_named_buffer(state()) :: state()
  defp save_named_buffer(state) do
    {_status, state} = save_active_buffer(state)
    state
  end

  @spec request_file_dialog(state(), :open | {:save_as, pid()}) :: state()
  defp request_file_dialog(%EditorState{} = state, request) do
    if FrontendCapabilities.gui?(state.frontend.capabilities) do
      begin_file_dialog_request(state, request)
    else
      NoticeWorkflow.publish(state, "Native file dialogs require the macOS GUI")
    end
  end

  @spec begin_file_dialog_request(state(), :open | {:save_as, pid()}) :: state()
  defp begin_file_dialog_request(state, request) do
    case FrontendState.begin_file_dialog(state.frontend, request) do
      {:ok, request_id, frontend} ->
        state = EditorState.accept_file_dialog_transition(state, frontend)
        emit_file_dialog_request(state, request_id, request)

      {:error, :busy} ->
        NoticeWorkflow.publish(state, "A file dialog is already open")
    end
  end

  @spec emit_file_dialog_request(state(), non_neg_integer(), :open | {:save_as, pid()}) :: state()
  defp emit_file_dialog_request(state, request_id, request) do
    {request_type, suggested_path} = file_dialog_request_payload(request)
    command = Protocol.encode_gui_request(request_id, request_type, suggested_path)

    case MingaEditor.Frontend.send_lifecycle_command(state.frontend.port_manager, command) do
      :accepted -> state
      admission -> reject_file_dialog_request(state, request_id, admission)
    end
  catch
    :exit, reason -> reject_file_dialog_request(state, request_id, reason)
  end

  @spec file_dialog_request_payload(:open | {:save_as, pid()}) ::
          {Protocol.file_dialog_request_type(), String.t()}
  defp file_dialog_request_payload(:open), do: {:open, ""}

  defp file_dialog_request_payload({:save_as, buffer}) do
    suggested_path = Buffer.file_path(buffer) || Helpers.buffer_display_name(buffer)
    {:save_as, suggested_path}
  end

  @spec reject_file_dialog_request(state(), non_neg_integer(), term()) :: state()
  defp reject_file_dialog_request(state, request_id, reason) do
    frontend = FrontendState.cancel_file_dialog(state.frontend, request_id)
    Minga.Log.warning(:editor, "Native file dialog was not admitted: #{inspect(reason)}")

    state
    |> EditorState.accept_file_dialog_transition(frontend)
    |> NoticeWorkflow.publish("Could not open native file dialog")
  end

  @spec apply_file_dialog_result(
          state(),
          FrontendState.file_dialog_request(),
          :cancel | {:open, [String.t()]} | {:save_as, String.t()}
        ) :: state()
  defp apply_file_dialog_result(state, _request, :cancel), do: state

  defp apply_file_dialog_result(state, {:open, _request_id}, {:open, paths}),
    do: Enum.reduce(paths, state, &open_dialog_path/2)

  defp apply_file_dialog_result(
         state,
         {:save_as, _request_id, buffer},
         {:save_as, path}
       ) do
    if BufferRegistry.buffer_tracked?(state, buffer) do
      save_buffer_as(state, buffer, path, overwrite: true)
    else
      NoticeWorkflow.publish(state, "Save As failed: original buffer is no longer open")
    end
  end

  defp apply_file_dialog_result(state, request, result) do
    Minga.Log.warning(
      :editor,
      "Ignored mismatched native file-dialog result: request=#{inspect(request)} result=#{inspect(result)}"
    )

    state
  end

  @spec open_dialog_path(String.t(), state()) :: state()
  defp open_dialog_path(path, state) do
    case BufferRegistry.open_file_by_path_result(state, path) do
      {:ok, next_state} ->
        next_state

      {:error, reason} ->
        NoticeWorkflow.publish(state, "Could not open #{path}: #{inspect(reason)}")
    end
  end

  # ── Filetype change ──────────────────────────────────────────────────────

  @doc """
  Changes the active buffer's filetype and triggers a highlight reparse.

  Used by the language picker (`LanguageSource.on_select`) and the `:set ft=`
  ex command. Centralizes the side effects so both paths stay in sync.
  """
  @spec apply_filetype_change(state(), atom()) :: state()
  def apply_filetype_change(state, filetype) when is_atom(filetype) do
    buf = state.workspace.buffers.active

    if is_pid(buf) do
      try do
        Buffer.set_filetype(buf, filetype)
        state = setup_highlight_or_defer(state)
        NoticeWorkflow.publish(state, "Language: #{filetype}")
      catch
        :exit, _ ->
          NoticeWorkflow.publish(state, "No active buffer")
      end
    else
      NoticeWorkflow.publish(state, "No active buffer")
    end
  end

  # ── Reload config ──────────────────────────────────────────────────────────

  # The reload reads project-local configuration from the project this editor has open.
  # The root travels as data with the request: the reload runs off the Editor and reads no directory of its own.
  @spec reload_config(state()) :: state()
  def reload_config(state),
    do: reload_config(state, Minga.Config, [state.workspace.file_tree.project_root])

  @doc "Schedules config reload through an explicit reload implementation."
  @spec reload_config(state(), module()) :: state()
  def reload_config(state, reload_module) when is_atom(reload_module),
    do: reload_config(state, reload_module, [])

  @spec reload_config(state(), (state() -> {:ok | {:error, String.t()}, state()})) :: state()
  def reload_config(state, reload_fun) when is_function(reload_fun, 1) do
    state = cleanup_reload_state(state)
    {result, state} = reload_fun.(state)
    ConfigReloadEffect.finish(state, result)
  end

  @doc "Schedules config reload with explicit data arguments for the reload implementation."
  @spec reload_config(state(), module(), [term()]) :: state()
  def reload_config(state, reload_module, reload_args)
      when is_atom(reload_module) and is_list(reload_args) do
    request = ConfigReloadEffect.request(reload_module, reload_args)

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _request_id, _disposition} ->
        state
        |> cleanup_reload_state()
        |> NoticeWorkflow.publish("Reloading config…")

      {:error, :queue_full} ->
        NoticeWorkflow.publish(state, "Config reload already in progress")

      {:error, reason} ->
        config_reload_admission_failure(state, reason)
    end
  catch
    :exit, reason -> config_reload_admission_failure(state, reason)
  end

  @spec config_reload_admission_failure(state(), term()) :: state()
  defp config_reload_admission_failure(state, reason) do
    message = "could not schedule config reload: #{inspect(reason)}"
    Minga.Log.warning(:config, message)
    NoticeWorkflow.publish(state, "Config reload error: #{message}")
  end

  @spec cleanup_reload_state(state()) :: state()
  defp cleanup_reload_state(state) do
    state
    |> MingaEditor.FeatureStateWorkflow.drop_source(:config)
    |> MingaEditor.FeatureStateWorkflow.drop_extension_sources()
  end

  # ── Alternate file ───────────────────────────────────────────────────────

  @spec alternate_file(state()) :: state()
  def alternate_file(%{workspace: %{buffers: %{active: buf}}} = state) when is_pid(buf) do
    file_path = Buffer.file_path(buf)
    filetype = Buffer.filetype(buf)
    open_alternate(state, file_path, filetype)
  end

  def alternate_file(state),
    do: NoticeWorkflow.publish(state, "No active buffer")

  @spec open_alternate(state(), String.t() | nil, atom()) :: state()
  defp open_alternate(state, nil, _filetype),
    do: NoticeWorkflow.publish(state, "Buffer has no file path")

  defp open_alternate(state, file_path, filetype) do
    project_root = Minga.Project.root() || Path.dirname(file_path)
    candidates = Minga.Project.alternate_candidates(file_path, filetype, project_root)

    case Enum.find(candidates, &File.exists?/1) do
      nil ->
        NoticeWorkflow.publish(
          state,
          "No alternate file found for #{Path.basename(file_path)}"
        )

      alt_path ->
        execute(state, {:execute_ex_command, {:edit, alt_path}})
    end
  end

  # ── Pinned files ──────────────────────────────────────────────────────────

  @doc "Opens the file pinned at the slot the command names (`pinned_goto_1` to `pinned_goto_4`)."
  @spec pinned_goto(state(), atom()) :: state()
  def pinned_goto(state, cmd) do
    case Atom.to_string(cmd) do
      "pinned_goto_" <> <<slot>> when slot in ?1..?4 ->
        MingaEditor.PinWorkflow.goto(state, slot - ?0)

      _other ->
        state
    end
  end

  # ── Tab goto ──────────────────────────────────────────────────────────────

  @spec tab_goto(state(), atom()) :: state()
  def tab_goto(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state, cmd) do
    case parse_tab_goto(cmd) do
      {:ok, n} -> switch_tab_by_visible_index(state, tb, n)
      :error -> state
    end
  end

  def tab_goto(state, _cmd), do: state

  @spec parse_tab_goto(atom()) :: {:ok, pos_integer()} | :error
  defp parse_tab_goto(cmd) do
    case Atom.to_string(cmd) do
      "tab_goto_" <> index_str ->
        case Integer.parse(index_str) do
          {n, ""} when n > 0 -> {:ok, n}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  @spec switch_tab_by_visible_index(EditorState.t(), TabBar.t(), pos_integer()) :: EditorState.t()
  defp switch_tab_by_visible_index(state, tb, n) do
    case Enum.at(TabBar.visible_file_tabs(tb), n - 1) do
      %Tab{id: id} -> MingaEditor.TabWorkflow.switch(state, id)
      nil -> state
    end
  end

  # ── Private buffer helpers ────────────────────────────────────────────────

  @spec execute_terminal(state()) :: state()
  defp execute_terminal(state) do
    NoticeWorkflow.publish(state, "Terminal not yet available")
  end

  @spec open_file_in_active_workspace(state(), String.t()) :: state()
  defp open_file_in_active_workspace(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state,
         file_path
       ) do
    file_ref = ProjectFileRef.from_file_path(file_path)
    workspace_id = TabBar.active_workspace_id(tb)

    case existing_file_tab_in_workspace(state, tb, workspace_id, file_ref) do
      %Tab{id: id} -> MingaEditor.TabWorkflow.switch(state, id)
      nil -> start_file_buffer(state, file_path)
    end
  end

  defp open_file_in_active_workspace(state, file_path) do
    start_file_buffer(state, file_path)
  end

  @spec existing_file_tab_in_workspace(state(), TabBar.t(), non_neg_integer(), ProjectFileRef.t()) ::
          Tab.t() | nil
  defp existing_file_tab_in_workspace(state, tb, workspace_id, file_ref) do
    if active_buffer_matches_file_ref?(state, file_ref) do
      MingaEditor.Shell.Runtime.active_tab(state.shell_runtime)
    else
      TabBar.find_file_tab_in_workspace(tb, workspace_id, file_ref)
    end
  end

  @spec active_buffer_matches_file_ref?(state(), ProjectFileRef.t()) :: boolean()
  defp active_buffer_matches_file_ref?(
         %{workspace: %{buffers: %{active: active}}},
         %ProjectFileRef{} = file_ref
       )
       when is_pid(active) do
    case buffer_file_ref(active) do
      %ProjectFileRef{} = active_ref -> ProjectFileRef.equal?(active_ref, file_ref)
      nil -> false
    end
  end

  defp active_buffer_matches_file_ref?(_state, _file_ref), do: false

  @spec start_file_buffer(state(), String.t()) :: state()
  defp start_file_buffer(state, file_path) do
    case Commands.start_buffer(file_path, state.interaction.options_server,
           allow_missing: true,
           events_registry: state.extension_surfaces.events_registry
         ) do
      {:ok, pid} ->
        Commands.add_buffer(state, pid)

      {:error, reason} ->
        Minga.Log.error(:editor, "Failed to open file: #{inspect(reason)}")
        NoticeWorkflow.publish(state, "Could not open #{file_path}: #{inspect(reason)}")
    end
  end

  @spec switch_to_buffer(state(), non_neg_integer()) :: state()
  defp switch_to_buffer(
         %{
           shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}},
           workspace: %{buffers: %{list: buffers}}
         } = state,
         idx
       ) do
    target_buf = Enum.at(buffers, idx)

    case find_tab_for_buffer(tb, target_buf) do
      nil -> MingaEditor.BufferActivation.activate(state, idx)
      tab_id when tab_id == tb.active_id -> MingaEditor.BufferActivation.activate(state, idx)
      tab_id -> MingaEditor.TabWorkflow.switch(state, tab_id)
    end
  end

  defp switch_to_buffer(state, idx), do: MingaEditor.BufferActivation.activate(state, idx)

  @spec next_buffer(state()) :: state()
  defp next_buffer(%{workspace: %{buffers: %{active: active, list: buffers}}} = state) do
    buffers
    |> buffer_cycle_order(state)
    |> cycle_buffer_from_active(state, active, 1)
  end

  defp next_buffer(state), do: state

  @spec prev_buffer(state()) :: state()
  defp prev_buffer(%{workspace: %{buffers: %{active: active, list: buffers}}} = state) do
    buffers
    |> buffer_cycle_order(state)
    |> cycle_buffer_from_active(state, active, -1)
  end

  defp prev_buffer(state), do: state

  # Cycles through the current tab's buffer list plus active buffers from dedicated file tabs.
  # Dedicated targets switch tab focus; inline targets switch in-place inside the current tab.
  @spec cycle_buffer_from_active([pid()], state(), pid() | nil, 1 | -1) :: state()
  defp cycle_buffer_from_active([_, _ | _] = buffers, state, active, step) do
    active_index = Enum.find_index(buffers, &(&1 == active)) || 0
    target_index = rem(active_index + step + length(buffers), length(buffers))
    cycle_buffer_in_tab(state, Enum.at(buffers, target_index))
  end

  defp cycle_buffer_from_active(_buffers, state, _active, _step), do: state

  @spec buffer_cycle_order([pid()], state()) :: [pid()]
  defp buffer_cycle_order(buffers, %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}}) do
    tab_buffers = visible_file_tab_buffers(tb)
    buffers ++ Enum.reject(tab_buffers, &(&1 in buffers))
  end

  defp buffer_cycle_order(buffers, _state), do: buffers

  @spec visible_file_tab_buffers(TabBar.t()) :: [pid()]
  defp visible_file_tab_buffers(%TabBar{} = tb) do
    Enum.flat_map(TabBar.visible_file_tabs(tb), fn tab ->
      case tab_context_active_buffer(tab) do
        pid when is_pid(pid) -> [pid]
        _ -> []
      end
    end)
  end

  @spec cycle_buffer_in_tab(state(), pid() | nil) :: state()
  defp cycle_buffer_in_tab(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state,
         target_buf
       ) do
    case find_tab_for_buffer(tb, target_buf) do
      nil -> switch_to_buffer_pid(state, target_buf)
      tab_id when tab_id == tb.active_id -> switch_to_buffer_pid(state, target_buf)
      tab_id -> MingaEditor.TabWorkflow.switch(state, tab_id)
    end
  end

  defp cycle_buffer_in_tab(state, target_buf), do: switch_to_buffer_pid(state, target_buf)

  @spec switch_to_buffer_pid(state(), pid() | nil) :: state()
  defp switch_to_buffer_pid(state, nil), do: state

  defp switch_to_buffer_pid(%{workspace: %{buffers: %{list: buffers}}} = state, target_buf) do
    case Enum.find_index(buffers, &(&1 == target_buf)) do
      nil -> state
      idx -> MingaEditor.BufferActivation.activate(state, idx)
    end
  end

  # Finds the file tab whose snapshotted context has `target_buf` as the
  # active buffer. Returns `nil` when no tab matches (the buffer was
  # opened inline in the current tab via `:b<n>` or similar).
  @spec find_tab_for_buffer(TabBar.t(), pid() | nil) :: Tab.id() | nil
  defp find_tab_for_buffer(_tb, nil), do: nil

  defp find_tab_for_buffer(%TabBar{} = tb, target_buf) do
    Enum.find_value(TabBar.visible_file_tabs(tb), fn %{id: id} = tab ->
      case tab_context_active_buffer(tab) do
        ^target_buf -> id
        _ -> nil
      end
    end)
  end

  @spec tab_context_active_buffer(Tab.t() | term()) :: pid() | nil
  defp tab_context_active_buffer(%{context: context}) when is_map(context) do
    case TabContext.to_workspace_map(context) do
      %{buffers: %Buffers{active: pid}} when is_pid(pid) -> pid
      _ -> nil
    end
  end

  defp tab_context_active_buffer(_tab), do: nil

  @spec buffer_file_ref(pid()) :: ProjectFileRef.t() | nil
  defp buffer_file_ref(pid) when is_pid(pid) do
    case Buffer.file_path(pid) do
      path when is_binary(path) -> ProjectFileRef.from_file_path(path)
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  @spec next_tab(state()) :: state()
  defp next_tab(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    next_tb = TabBar.next(tb)

    if next_tb.active_id != tb.active_id do
      MingaEditor.TabWorkflow.switch(state, next_tb.active_id)
    else
      state
    end
  end

  defp next_tab(state), do: state

  @spec prev_tab(state()) :: state()
  defp prev_tab(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    prev_tb = TabBar.prev(tb)

    if prev_tb.active_id != tb.active_id do
      MingaEditor.TabWorkflow.switch(state, prev_tb.active_id)
    else
      state
    end
  end

  defp prev_tab(state), do: state

  @spec toggle_tab_pin(state()) :: state()
  defp toggle_tab_pin(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    shell_state =
      MingaEditor.Shell.Traditional.State.install_tab_bar(
        MingaEditor.Shell.Runtime.state(state.shell_runtime),
        MingaEditor.State.TabBar.toggle_active_pin(tb)
      )

    %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }
    |> NoticeWorkflow.publish(tab_pin_status(tb))
  end

  defp toggle_tab_pin(state), do: state

  @spec unpin_active_tab(state()) :: state()
  defp unpin_active_tab(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{active_id: active_id} = tb}}} = state
       )
       when is_integer(active_id) do
    shell_state =
      MingaEditor.Shell.Traditional.State.install_tab_bar(
        MingaEditor.Shell.Runtime.state(state.shell_runtime),
        MingaEditor.State.TabBar.unpin_tab(tb, active_id)
      )

    %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }
    |> NoticeWorkflow.publish("Tab unpinned")
  end

  defp unpin_active_tab(state), do: state

  @spec move_active_tab(state(), :left | :right) :: state()
  defp move_active_tab(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state, direction) do
    shell_state =
      MingaEditor.Shell.Traditional.State.install_tab_bar(
        MingaEditor.Shell.Runtime.state(state.shell_runtime),
        move_tab_bar(tb, direction)
      )

    %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }
  end

  defp move_active_tab(state, _direction), do: state

  @spec move_tab_bar(TabBar.t(), :left | :right) :: TabBar.t()
  defp move_tab_bar(%TabBar{} = tb, :left), do: TabBar.move_active_tab_left(tb)
  defp move_tab_bar(%TabBar{} = tb, :right), do: TabBar.move_active_tab_right(tb)

  @spec tab_pin_status(TabBar.t()) :: String.t()
  defp tab_pin_status(%TabBar{} = tb) do
    case TabBar.active(tb) do
      %Tab{pinned?: true} -> "Tab unpinned"
      %Tab{} -> "Tab pinned"
      nil -> "No active tab"
    end
  end

  @spec kill_active_tab(state(), kill_intent()) :: state()
  defp kill_active_tab(state, intent) do
    cond do
      MingaEditor.Shell.Traditional.TaskReviewWorkflow.focused(state) ->
        MingaEditor.Shell.Traditional.TaskReviewWorkflow.close(state)

      focused_help_popup?(state) ->
        PopupLifecycle.close_active_popup(state)

      true ->
        kill_active_listed_tab(state, intent)
    end
  end

  @spec focused_help_popup?(state()) :: boolean()
  defp focused_help_popup?(%{workspace: %{buffers: %{help: pid, active: pid}}} = state)
       when is_pid(pid),
       do: PopupLifecycle.active_is_popup?(state)

  defp focused_help_popup?(_state), do: false

  @spec kill_active_listed_tab(state(), kill_intent()) :: state()
  defp kill_active_listed_tab(state, intent) do
    {state, kind} = Workflow.resolve_active_tab_kind(state)

    case {kind, intent} do
      {:agent, :ordinary} -> with_durable_drafts(state, :active, &close_agent_tab/1)
      {:agent, :force} -> close_agent_tab(state)
      _file -> remove_current_buffer(state, intent)
    end
  end

  @spec close_targeted_tab(state(), Tab.id()) :: state()
  defp close_targeted_tab(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tab_bar}}} = state,
         id
       ) do
    case TabBar.get(tab_bar, id) do
      %Tab{kind: :file} = tab -> close_targeted_file_tab(state, tab_bar, tab)
      %Tab{kind: :agent} = tab -> close_targeted_agent_tab(state, tab_bar, tab)
      nil -> state
    end
  end

  defp close_targeted_tab(state, _id), do: state

  @spec close_targeted_file_tab(state(), TabBar.t(), Tab.file()) :: state()
  defp close_targeted_file_tab(state, tab_bar, %Tab{id: id, group_id: workspace_id} = tab) do
    buffer = TabContext.active_buffer_pid(tab.context)

    case MingaEditor.Agent.QueuedInputEdit.close_refusal(state, buffer) do
      nil -> close_allowed_file_tab(state, tab_bar, tab, id, workspace_id)
      message -> NoticeWorkflow.publish(state, message)
    end
  end

  @spec close_allowed_file_tab(state(), TabBar.t(), Tab.file(), Tab.id(), non_neg_integer()) ::
          state()
  defp close_allowed_file_tab(state, tab_bar, tab, id, workspace_id) do
    replacement_id = inactive_replacement_id(tab_bar, id)

    if last_visible_file_tab?(tab_bar, workspace_id) do
      close_targeted_last_file_tab(state, tab, replacement_id)
    else
      state
      |> EditorState.stage_tab_close(tab)
      |> close_file_tab(replacement_id)
    end
  end

  @spec close_targeted_last_file_tab(state(), Tab.file(), Tab.id() | nil) :: state()
  defp close_targeted_last_file_tab(state, %Tab{} = tab, replacement_id) do
    case tab_kill_decision(tab) do
      :refuse ->
        NoticeWorkflow.publish(state, "Buffer has unsaved changes. Use SPC b X to force kill.")

      _allowed ->
        state
        |> EditorState.stage_tab_close(tab)
        |> remove_current_buffer(:ordinary, replacement_id)
    end
  end

  @spec close_targeted_agent_tab(state(), TabBar.t(), Tab.agent()) :: state()
  defp close_targeted_agent_tab(state, tab_bar, %Tab{id: id, group_id: owner} = tab) do
    with_durable_drafts(state, owner, fn state ->
      replacement_id = inactive_replacement_id(tab_bar, id)

      state
      |> EditorState.stage_tab_close(tab)
      |> close_agent_tab(replacement_id)
    end)
  end

  @spec inactive_replacement_id(TabBar.t(), Tab.id()) :: Tab.id() | nil
  defp inactive_replacement_id(%TabBar{active_id: id}, id), do: nil
  defp inactive_replacement_id(%TabBar{active_id: active_id}, _id), do: active_id

  @spec last_visible_file_tab?(TabBar.t(), non_neg_integer()) :: boolean()
  defp last_visible_file_tab?(%TabBar{} = tab_bar, workspace_id) do
    match?([_single], TabBar.visible_file_tabs(tab_bar, workspace_id))
  end

  @spec tab_kill_decision(Tab.file()) :: :persistent | :refuse | :destroy
  defp tab_kill_decision(%Tab{context: context}) do
    case TabContext.active_buffer_pid(context) do
      buffer when is_pid(buffer) -> kill_decision(buffer, :ordinary)
      nil -> :destroy
    end
  end

  defp remove_current_buffer(state, intent), do: remove_current_buffer(state, intent, nil)

  @spec remove_current_buffer(state(), kill_intent(), Tab.id() | nil) :: state()
  defp remove_current_buffer(
         %{workspace: %{buffers: %{list: [_ | _] = buffers, active_index: idx} = bs}} = state,
         intent,
         replacement_id
       ) do
    buf = Enum.at(buffers, idx)

    case kill_decision(buf, intent) do
      :persistent ->
        clear_persistent_buffer(state, buffers, idx, bs, buf, replacement_id)

      :refuse ->
        NoticeWorkflow.publish(state, "Buffer has unsaved changes. Use SPC b X to force kill.")

      :destroy ->
        destroy_current_buffer(state, buffers, idx, bs, buf, replacement_id)
    end
  end

  defp remove_current_buffer(state, _intent, _replacement_id), do: state

  defp kill_decision(buf, intent) when is_pid(buf) do
    try do
      case {Buffer.persistent?(buf), intent} do
        {true, _} ->
          :persistent

        {false, :force} ->
          :destroy

        {false, :ordinary} ->
          if Buffer.dirty?(buf), do: :refuse, else: :destroy
      end
    catch
      :exit, _ -> :destroy
    end
  end

  defp kill_decision(_buf, _intent), do: :destroy

  defp clear_persistent_buffer(state, buffers, idx, bs, buf, replacement_id) do
    try do
      :ok = Buffer.replace_generated_content(buf, "")
      NoticeWorkflow.publish(state, "Buffer is persistent — content cleared")
    catch
      :exit, _ -> destroy_current_buffer(state, buffers, idx, bs, buf, replacement_id)
    end
  end

  @spec destroy_current_buffer(
          state(),
          [pid()],
          non_neg_integer(),
          Buffers.t(),
          pid(),
          Tab.id() | nil
        ) :: state()
  defp destroy_current_buffer(state, _buffers, _idx, _bs, buf, replacement_id) do
    case Buffer.prepare_close(buf) do
      :ok ->
        destroy_released_buffer(state, buf, replacement_id)

      {:error, reason} ->
        NoticeWorkflow.publish(state, "Could not discard the buffer's swap: #{inspect(reason)}")
    end
  end

  @spec destroy_released_buffer(state(), pid(), Tab.id() | nil) :: state()
  defp destroy_released_buffer(state, buf, replacement_id) do
    buf_name =
      try do
        Helpers.buffer_display_name(buf)
      catch
        :exit, _ -> "[unknown]"
      end

    :ok = complete_active_wait_on_close(state)

    try do
      Minga.Events.broadcast(
        :buffer_closed,
        %Minga.Events.BufferClosedEvent{buffer: buf, path: Buffer.file_path(buf) || :scratch},
        state.extension_surfaces.events_registry
      )

      GenServer.stop(buf, :normal)
    catch
      :exit, _ -> :ok
    end

    state = HighlightSync.close_buffer(state, buf)

    Minga.Log.info(:editor, "Closed: #{buf_name}")

    state = EditorState.remove_buffer(state, buf)

    case state.workspace.buffers.list do
      [] when is_integer(replacement_id) ->
        state |> remove_current_tab(replacement_id) |> restore_after_tab_close(replacement_id)

      [] ->
        restore_after_last_buffer(state)

      _retained when is_integer(replacement_id) ->
        restore_after_tab_close(state, replacement_id)

      _retained ->
        MingaEditor.BufferActivation.activate(state, state.workspace.buffers,
          notify_shell?: false
        )
    end
  end

  @spec restore_after_tab_close(state(), Tab.id() | nil) :: state()
  defp restore_after_tab_close(state, replacement_id) do
    state
    |> restore_closed_tab_replacement(replacement_id)
    |> EditorState.prune_buffer_identities()
  end

  @spec restore_closed_tab_replacement(state(), Tab.id() | nil) :: state()
  defp restore_closed_tab_replacement(state, nil), do: restore_active_tab_context(state)

  defp restore_closed_tab_replacement(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tab_bar}}} = state,
         replacement_id
       ) do
    case TabBar.get(tab_bar, replacement_id) do
      %Tab{} = replacement -> MingaEditor.TabWorkflow.restore_after_close(state, replacement)
      nil -> restore_active_tab_context(state)
    end
  end

  defp restore_closed_tab_replacement(state, _replacement_id),
    do: restore_active_tab_context(state)

  defp cleanup_agent_session(%{shell_runtime: %{state: %{tab_bar: %TabBar{}}}} = state) do
    session = Runtime.active_session(state.shell_runtime)

    if session do
      try do
        Session.unsubscribe(session)
      catch
        :exit, _ -> :ok
      end

      try do
        GenServer.stop(session, :normal)
      catch
        :exit, _ -> :ok
      end
    end

    state
  end

  @doc """
  Cleans up editor state after an agent session dies (`:DOWN` handler).

  The session is already dead, so no stop/unsubscribe is needed. This
  clears the spinner, agent state, tab session/status, and workspace.
  """
  @spec handle_agent_session_down(state(), pid(), term()) :: state()
  def handle_agent_session_down(state, session_pid, :noconnection) do
    state
    |> Workflow.ensure_available()
    |> handle_remote_session_disconnected(session_pid)
  end

  def handle_agent_session_down(state, session_pid, {:nodedown, _node}) do
    state
    |> Workflow.ensure_available()
    |> handle_remote_session_disconnected(session_pid)
  end

  def handle_agent_session_down(state, session_pid, {:noconnection, _node}) do
    state
    |> Workflow.ensure_available()
    |> handle_remote_session_disconnected(session_pid)
  end

  def handle_agent_session_down(state, session_pid, reason) do
    lifecycle = session_end_lifecycle(session_pid, reason)

    state =
      state
      |> Workflow.ensure_available()
      |> MingaEditor.Agent.SessionEventWorkflow.session_unreachable(session_pid, lifecycle)

    {state, owned?} = update_active_shell_session_down(state, session_pid, reason)

    if owned? do
      finish_owned_session_down(state, reason)
    else
      handle_unowned_session_down(state, session_pid, reason)
    end
  end

  @spec session_end_lifecycle(pid(), term()) ::
          :unavailable | {:failed, MingaEditor.Agent.StartFailure.t()}
  defp session_end_lifecycle(_session, reason) when reason in [:normal, :shutdown],
    do: :unavailable

  defp session_end_lifecycle(_session, {:shutdown, _reason}), do: :unavailable

  defp session_end_lifecycle(session, _reason),
    do: {:failed, MingaEditor.Agent.StartFailure.session_crashed(session)}

  @type session_restart_ownership :: {:owned, state()} | {:stale, state()}

  @doc "Normalizes shell identity and returns whether the old session is still owned."
  @spec prepare_agent_session_restart(state(), pid()) :: session_restart_ownership()
  def prepare_agent_session_restart(state, old_pid) when is_pid(old_pid) do
    state = Workflow.ensure_available(state)

    owned? =
      Runtime.owns_agent_session?(state.shell_runtime, Workflow.resolved_entries(), old_pid)

    session_restart_ownership(state, owned?)
  end

  @spec session_restart_ownership(state(), boolean()) :: session_restart_ownership()
  defp session_restart_ownership(state, true), do: {:owned, state}
  defp session_restart_ownership(state, false), do: {:stale, state}

  @doc "Refreshes editor state after SessionManager restarts a managed session."
  @spec handle_agent_session_restarted(state(), String.t(), pid(), pid(), term()) :: state()
  def handle_agent_session_restarted(state, session_id, old_pid, new_pid, reason) do
    state = Workflow.ensure_available(state)

    {runtime, _handled?, persistence_changes} =
      Runtime.route_session_restarted(
        state.shell_runtime,
        Workflow.resolved_entries(),
        old_pid,
        new_pid,
        reason
      )

    runtime = persist_shell_changes(runtime, persistence_changes)

    state = %{state | shell_runtime: runtime}

    # The cache stays bound to its conversation, in front or not: with a file in front it names
    # the conversation shown last, which the modeline and Stop read.
    state
    |> TraditionalWorkflow.install_agent_session_replaced(old_pid, new_pid)
    |> maybe_rebuild_active_agent_after_restart(old_pid, new_pid)
    |> MingaEditor.Agent.DraftWorkflow.reconcile_restarted_queue(session_id, old_pid, new_pid)
  end

  @spec update_active_shell_session_down(state(), pid(), term()) :: {state(), boolean()}
  defp update_active_shell_session_down(state, session_pid, reason) do
    {runtime, owned?, persistence_change} =
      Runtime.route_session_down(state.shell_runtime, session_pid, reason)

    runtime = persist_shell_changes(runtime, List.wrap(persistence_change))
    {%{state | shell_runtime: runtime}, owned?}
  end

  @spec maybe_rebuild_active_agent_after_restart(state(), pid(), pid()) :: state()
  defp maybe_rebuild_active_agent_after_restart(state, old_pid, new_pid) do
    {state, active_tab} = Workflow.resolve_active_tab(state)

    case active_tab do
      %Tab{kind: :agent, payload: %Agent{session: ^new_pid}} ->
        MingaEditor.AgentLifecycle.rebuild_restarted_agent(state, old_pid, new_pid)

      _ ->
        state
    end
  end

  @spec handle_unowned_session_down(state(), pid(), term()) :: state()
  defp handle_unowned_session_down(state, session_pid, reason) do
    {state, owned?} = update_stashed_shell_session_down(state, session_pid, reason)

    if owned? do
      finish_owned_session_down(state, reason)
    else
      handle_agent_session_down_for_tabs(state, session_pid, reason)
    end
  end

  @spec finish_owned_session_down(state(), term()) :: state()
  defp finish_owned_session_down(state, reason) do
    msg =
      if reason in [:normal, :shutdown], do: "Agent session ended", else: "Agent session crashed"

    state
    |> TraditionalWorkflow.install_agent_spinner_stop()
    |> TraditionalWorkflow.install_agent_cache_reset()
    |> NoticeWorkflow.publish(msg)
  end

  @spec update_stashed_shell_session_down(state(), pid(), term()) :: {state(), boolean()}
  defp update_stashed_shell_session_down(state, session_pid, reason) do
    {runtime, handled?, persistence_changes} =
      Runtime.route_stashed_session_down(
        state.shell_runtime,
        Workflow.resolved_entries(),
        session_pid,
        reason
      )

    runtime = persist_shell_changes(runtime, persistence_changes)

    if handled? do
      Minga.Log.info(:agent, "Agent session update applied to a stashed shell")
    end

    {%{state | shell_runtime: runtime}, handled?}
  end

  @spec handle_agent_session_down_for_tabs(state(), pid(), term()) :: state()
  defp handle_agent_session_down_for_tabs(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state,
         session_pid,
         reason
       ) do
    case TabBar.find_workspace_by_session(tb, session_pid) do
      %WorkspaceModel{payload: %WorkspaceAgent{project_view: %ProjectView{} = view}} = workspace ->
        handle_project_view_workspace_session_down(
          state,
          tb,
          workspace,
          view,
          session_pid,
          reason
        )

      workspace ->
        if workspace || TabBar.find_by_session(tb, session_pid) do
          finish_standard_session_down(state, session_pid, reason)
        else
          ignore_unowned_session_down(state, session_pid)
        end
    end
  end

  defp handle_agent_session_down_for_tabs(state, session_pid, _reason),
    do: ignore_unowned_session_down(state, session_pid)

  @spec ignore_unowned_session_down(state(), pid()) :: state()
  defp ignore_unowned_session_down(state, session_pid) do
    Minga.Log.debug(
      :agent,
      "ignoring session-down for non-owned pid #{inspect(session_pid)}"
    )

    state
  end

  @spec finish_standard_session_down(state(), pid(), term()) :: state()
  defp finish_standard_session_down(state, session_pid, reason) do
    {status, message} =
      if reason in [:normal, :shutdown],
        do: {:idle, "Agent session ended"},
        else: {:error, "Agent session crashed (SPC a S n to restart)"}

    state
    |> TraditionalWorkflow.install_agent_spinner_stop()
    |> TraditionalWorkflow.install_agent_cache_reset()
    |> install_ended_session(session_pid, status)
    |> NoticeWorkflow.publish(message)
  end

  @spec handle_project_view_workspace_session_down(
          state(),
          TabBar.t(),
          WorkspaceModel.t(),
          ProjectView.t(),
          pid(),
          term()
        ) :: state()
  defp handle_project_view_workspace_session_down(
         state,
         tb,
         workspace,
         _view,
         session_pid,
         reason
       ) do
    case project_view_changed_files(workspace) do
      {:ok, []} when reason not in [:normal, :shutdown] ->
        finish_standard_session_down(state, session_pid, reason)

      {:ok, []} ->
        case MingaEditor.WorkspaceWorkflow.close_project_view(workspace) do
          :ok ->
            remove_clean_project_view_workspace_after_session_down(
              state,
              workspace,
              session_pid,
              reason
            )

          {:error, error} ->
            keep_workspace_after_session_down(
              state,
              tb,
              workspace,
              session_pid,
              workspace.review.changed_files,
              error,
              reason
            )
        end

      {:ok, files} ->
        keep_workspace_after_session_down(state, tb, workspace, session_pid, files, nil, reason)

      {:error, error} ->
        keep_workspace_after_session_down(
          state,
          tb,
          workspace,
          session_pid,
          workspace.review.changed_files,
          error,
          reason
        )
    end
  end

  @spec remove_clean_project_view_workspace_after_session_down(
          state(),
          WorkspaceModel.t(),
          pid(),
          term()
        ) :: state()
  defp remove_clean_project_view_workspace_after_session_down(
         state,
         workspace,
         session_pid,
         reason
       ) do
    tab_status = if reason in [:normal, :shutdown], do: :idle, else: :error

    state =
      state
      |> TraditionalWorkflow.install_agent_spinner_stop()
      |> TraditionalWorkflow.install_agent_cache_reset()
      |> install_ended_session(session_pid, tab_status)

    state =
      state
      |> WorkspaceWorkflow.install_tab_bar(
        MingaEditor.State.TabBar.remove_workspace(
          state.shell_runtime.state.tab_bar,
          workspace.id
        )
      )
      |> MingaEditor.TabWorkflow.sync_active_workspace_agent_ui()
      |> EditorState.prune_buffer_identities()

    msg =
      if reason in [:normal, :shutdown],
        do: "Agent session ended",
        else: "Agent session crashed (SPC a S n to restart)"

    NoticeWorkflow.publish(state, msg)
  end

  @spec keep_workspace_after_session_down(
          state(),
          TabBar.t(),
          WorkspaceModel.t(),
          pid() | nil,
          [ProjectFileRef.t()],
          term() | nil,
          term()
        ) :: state()
  defp keep_workspace_after_session_down(state, _tb, workspace, session_pid, files, error, reason) do
    state = TraditionalWorkflow.install_agent_spinner_stop(state)
    state = TraditionalWorkflow.install_agent_cache_reset(state)

    state =
      if is_pid(session_pid) do
        install_ended_session(state, session_pid, :error)
      else
        state
      end

    review =
      case error do
        nil -> WorkspaceReview.mark_needs_review(workspace.review, files)
        _ -> WorkspaceReview.mark_needs_review(workspace.review, files, error)
      end

    updated_workspace =
      workspace
      |> WorkspaceModel.session_ended(:error)
      |> WorkspaceModel.set_review(review)

    tb =
      TabBar.accept_workspace(
        state.shell_runtime.state.tab_bar,
        updated_workspace
      )

    state = WorkspaceWorkflow.install_tab_bar(state, tb)

    msg =
      case {reason in [:normal, :shutdown], error} do
        {true, nil} -> "Agent session ended, workspace drafts need review"
        {true, _} -> "Agent session ended, workspace review needs attention"
        {false, nil} -> "Agent session crashed, workspace drafts need review"
        {false, _} -> "Agent session crashed, workspace review needs attention"
      end

    NoticeWorkflow.publish(state, msg)
  end

  @spec project_view_changed_files(WorkspaceModel.t()) ::
          {:ok, [ProjectFileRef.t()]} | {:error, term()}
  defp project_view_changed_files(%WorkspaceModel{
         payload: %WorkspaceAgent{project_view: %ProjectView{} = view}
       }) do
    with {:ok, entries} <- safe_project_view_diff(view) do
      {:ok, diff_entries_to_file_refs(view.project_root, entries)}
    end
  end

  @spec diff_entries_to_file_refs(String.t(), [map()]) :: [ProjectFileRef.t()]
  defp diff_entries_to_file_refs(project_root, entries) do
    entries
    |> Enum.flat_map(fn entry -> file_ref_from_diff_entry(project_root, entry) end)
    |> Enum.uniq_by(&{&1.project_root, &1.relative_path})
  end

  @spec file_ref_from_diff_entry(String.t(), map()) :: [ProjectFileRef.t()]
  defp file_ref_from_diff_entry(project_root, %{path: path}) when is_binary(path) do
    case ProjectFileRef.from_path(project_root, path) do
      {:ok, file_ref} -> [file_ref]
      {:error, _reason} -> []
    end
  end

  defp file_ref_from_diff_entry(_project_root, _entry), do: []

  @spec safe_project_view_diff(ProjectView.t()) :: {:ok, [map()]} | {:error, term()}
  defp safe_project_view_diff(%ProjectView{} = view) do
    safe_project_view_call(fn -> ProjectView.diff(view) end)
  end

  @spec safe_project_view_call((-> term())) :: term()
  defp safe_project_view_call(fun) do
    try do
      fun.()
    catch
      :exit, reason -> {:error, {:project_view_unavailable, reason}}
    end
  end

  @spec handle_remote_session_disconnected(state(), pid()) :: state()
  defp handle_remote_session_disconnected(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{}}}} = state,
         session_pid
       ) do
    state =
      MingaEditor.Agent.SessionEventWorkflow.session_unreachable(state, session_pid, :unavailable)

    tb = state.shell_runtime.state.tab_bar

    case TabBar.find_workspace_by_session(tb, session_pid) do
      %WorkspaceModel{
        id: workspace_id,
        payload: %WorkspaceModel.Agent{
          remote_session: %WorkspaceModel.RemoteSession{server_name: server_name}
        }
      } ->
        tb = TabBar.set_workspace_remote_connection_status(tb, workspace_id, :disconnected)

        shell_state =
          MingaEditor.Shell.Traditional.State.install_tab_bar(
            MingaEditor.Shell.Runtime.state(state.shell_runtime),
            tb
          )

        %{
          state
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(
                state.shell_runtime,
                shell_state
              )
        }
        |> TraditionalWorkflow.install_agent_spinner_stop()
        |> TraditionalWorkflow.install_agent_error("Disconnected from #{server_name}")
        |> NoticeWorkflow.publish("[#{server_name}] disconnected, reconnecting...")

      %WorkspaceModel{payload: %WorkspaceModel.Agent{remote_session: nil}} ->
        handle_orphaned_remote_tab_disconnected(state, tb, session_pid)

      nil ->
        handle_orphaned_remote_tab_disconnected(state, tb, session_pid)
    end
  end

  defp handle_remote_session_disconnected(state, session_pid) do
    {state, handled?} = update_active_shell_remote_disconnected(state, session_pid)

    if handled? do
      finish_remote_session_disconnected(state)
    else
      handle_stashed_remote_session_disconnected(state, session_pid)
    end
  end

  @spec handle_orphaned_remote_tab_disconnected(state(), TabBar.t(), pid()) :: state()
  defp handle_orphaned_remote_tab_disconnected(state, tb, session_pid) do
    case TabBar.find_by_session(tb, session_pid) do
      %Tab{payload: %Agent{server_name: server_name, remote_session_id: session_id}} = tab
      when is_binary(server_name) and is_binary(session_id) ->
        tb = TabBar.accept_tab(tb, Tab.mark_orphan_remote_disconnected(tab))

        shell_state =
          MingaEditor.Shell.Traditional.State.install_tab_bar(
            MingaEditor.Shell.Runtime.state(state.shell_runtime),
            tb
          )

        %{
          state
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(
                state.shell_runtime,
                shell_state
              )
        }
        |> TraditionalWorkflow.install_agent_spinner_stop()
        |> TraditionalWorkflow.install_agent_error("Disconnected from #{server_name}")
        |> NoticeWorkflow.publish("[#{server_name}] disconnected, reconnecting...")

      _ ->
        handle_stashed_remote_session_disconnected(state, session_pid)
    end
  end

  @spec update_active_shell_remote_disconnected(state(), pid()) :: {state(), boolean()}
  defp update_active_shell_remote_disconnected(state, session_pid) do
    {runtime, handled?, persistence_change} =
      Runtime.route_remote_session_disconnected(state.shell_runtime, session_pid)

    runtime = persist_shell_changes(runtime, List.wrap(persistence_change))
    {%{state | shell_runtime: runtime}, handled?}
  end

  @spec handle_stashed_remote_session_disconnected(state(), pid()) :: state()
  defp handle_stashed_remote_session_disconnected(state, session_pid) do
    {runtime, handled?, persistence_changes} =
      Runtime.route_stashed_remote_session_disconnected(
        state.shell_runtime,
        Workflow.resolved_entries(),
        session_pid
      )

    runtime = persist_shell_changes(runtime, persistence_changes)
    state = %{state | shell_runtime: runtime}

    if handled? do
      Minga.Log.info(:agent, "Remote disconnect applied to a stashed shell")
      finish_remote_session_disconnected(state)
    else
      state
    end
  end

  @spec finish_remote_session_disconnected(state()) :: state()
  defp finish_remote_session_disconnected(state) do
    state
    |> TraditionalWorkflow.install_agent_spinner_stop()
    |> NoticeWorkflow.publish("Remote agent disconnected, reconnecting...")
  end

  @spec persist_shell_changes(Runtime.t(), [Runtime.persistence_change()]) :: Runtime.t()
  defp persist_shell_changes(runtime, changes) do
    Enum.reduce(changes, runtime, fn {entry, _old_state, new_state}, runtime_acc ->
      persisted_state = persist_shell_state(entry.module, new_state)
      Runtime.accept_persisted_state(runtime_acc, entry, persisted_state)
    end)
  end

  @spec persist_shell_state(module(), MingaEditor.Shell.shell_state()) ::
          MingaEditor.Shell.shell_state()
  defp persist_shell_state(module, shell_state) do
    if function_exported?(module, :persist_shell_state, 1),
      do: module.persist_shell_state(shell_state),
      else: shell_state
  end

  @spec install_ended_session(state(), pid(), :idle | :error) :: state()
  defp install_ended_session(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state,
         session_pid,
         status
       ) do
    updated_tb = TabBar.session_ended(tb, session_pid, status)

    shell_state =
      MingaEditor.Shell.Traditional.State.install_tab_bar(
        MingaEditor.Shell.Runtime.state(state.shell_runtime),
        updated_tb
      )

    %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }
  end

  # Closes the active agent tab. ProjectView-backed workspaces get a
  # cleanup/preservation pass first, and only cleanly closed workspaces have
  # their tab removed.
  @spec close_agent_tab(state()) :: state()
  defp close_agent_tab(state), do: close_agent_tab(state, nil)

  @spec close_agent_tab(state(), Tab.id() | nil) :: state()
  defp close_agent_tab(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state,
         replacement_id
       ) do
    workspace = TabBar.active_workspace(tb)

    session_pid =
      case workspace do
        %WorkspaceModel{payload: %WorkspaceAgent{session: workspace_session}} -> workspace_session
        _ -> Runtime.active_session(state.shell_runtime)
      end

    case {session_pid, workspace} do
      {nil,
       %WorkspaceModel{payload: %WorkspaceAgent{project_view: %ProjectView{} = workspace_view}} =
           workspace} ->
        close_agent_tab_without_session(state, tb, workspace, workspace_view, replacement_id)

      {nil, _workspace} ->
        state
        |> remove_current_tab(replacement_id)
        |> restore_after_tab_close(replacement_id)

      {_session_pid, nil} ->
        state
        |> cleanup_agent_session()
        |> remove_current_tab(replacement_id)
        |> restore_after_tab_close(replacement_id)

      {session_pid,
       %WorkspaceModel{payload: %WorkspaceAgent{project_view: %ProjectView{} = workspace_view}} =
           workspace} ->
        state
        |> cleanup_agent_session()
        |> handle_project_view_workspace_session_down(
          tb,
          workspace,
          workspace_view,
          session_pid,
          :normal
        )
        |> finish_agent_tab_close(workspace.id, replacement_id)

      {_session_pid, %WorkspaceModel{}} ->
        state
        |> remove_current_tab(replacement_id)
        |> restore_after_tab_close(replacement_id)
    end
  end

  defp close_agent_tab(state, _replacement_id), do: state

  @spec close_agent_tab_without_session(
          state(),
          TabBar.t(),
          WorkspaceModel.t(),
          ProjectView.t(),
          Tab.id() | nil
        ) ::
          state()
  defp close_agent_tab_without_session(
         state,
         tb,
         workspace,
         _workspace_view,
         replacement_id
       ) do
    case project_view_changed_files(workspace) do
      {:ok, []} ->
        case MingaEditor.WorkspaceWorkflow.close_project_view(workspace) do
          :ok ->
            state =
              WorkspaceWorkflow.install_tab_bar(
                state,
                MingaEditor.State.TabBar.remove_workspace(tb, workspace.id)
              )

            workspace =
              MingaEditor.Session.State.set_keymap_scope(state.workspace, :editor)

            state = %{state | workspace: workspace}
            state |> remove_current_tab(replacement_id) |> restore_after_tab_close(replacement_id)

          {:error, reason} ->
            keep_workspace_after_session_down(
              state,
              tb,
              workspace,
              nil,
              workspace.review.changed_files,
              reason,
              :normal
            )
        end

      {:ok, files} ->
        keep_workspace_after_session_down(state, tb, workspace, nil, files, nil, :normal)

      {:error, reason} ->
        keep_workspace_after_session_down(
          state,
          tb,
          workspace,
          nil,
          workspace.review.changed_files,
          reason,
          :normal
        )
    end
  end

  @spec finish_agent_tab_close(state(), non_neg_integer(), Tab.id() | nil) :: state()
  defp finish_agent_tab_close(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state,
         workspace_id,
         replacement_id
       ) do
    if TabBar.get_workspace(tb, workspace_id) == nil do
      Minga.Log.info(:editor, "Closed agent tab")

      workspace = MingaEditor.Session.State.set_keymap_scope(state.workspace, :editor)
      state = %{state | workspace: workspace}
      state |> remove_current_tab(replacement_id) |> restore_after_tab_close(replacement_id)
    else
      state
    end
  end

  # `:q` closes the smallest container first, like Neovim: another tab closes without asking, because its
  # buffer stays open with any unsaved edits. A `:q` that would exit the editor, `:qa` and `SPC q q` pass the
  # staged agent edit gate first, so the prompt never asks about a quit the gate would refuse, and then
  # ask only when something is at stake (`MingaEditor.State.QuitPrompt`).
  @spec maybe_confirm_quit(state(), :quit | :quit_all) :: state()
  defp maybe_confirm_quit(%MingaEditor.State{} = state, :quit) do
    state = Workflow.ensure_available(state)

    if quit_would_exit_editor?(state) do
      with_published_agent_edits(state, fn state ->
        ask_or_quit(
          state,
          &with_durable_drafts(&1, :all, fn state -> close_tab_or_quit(state) end)
        )
      end)
    else
      with_durable_drafts(state, :active, &close_tab_or_quit/1)
    end
  end

  defp maybe_confirm_quit(%MingaEditor.State{} = state, :quit_all) do
    with_published_agent_edits(state, fn state ->
      ask_or_quit(state, &with_durable_drafts(&1, :all, fn state -> shutdown_editor(state) end))
    end)
  end

  @spec ask_or_quit(state(), (state() -> state())) :: state()
  defp ask_or_quit(state, quit) do
    case quit_prompt(state, :editor, confirm_quit_enabled?(state)) do
      nil -> quit.(state)
      %QuitPrompt{} = prompt -> show_quit_prompt(state, prompt)
    end
  end

  # What a quit puts at stake: your unsaved files (unless `confirm_quit` is off for editor quits) and the
  # tasks Minga is working on.
  @spec quit_prompt(state(), QuitPrompt.origin(), boolean()) :: QuitPrompt.t() | nil
  defp quit_prompt(state, origin, count_unsaved?) do
    unsaved = if count_unsaved?, do: length(dirty_quit_buffers(state)), else: 0

    working =
      MingaEditor.Agent.WorkspaceStatus.working(
        state.shell_runtime.state,
        state.workspace.agent_ui
      )

    QuitPrompt.at_stake(origin, unsaved, working)
  end

  @spec show_quit_prompt(state(), QuitPrompt.t()) :: state()
  defp show_quit_prompt(state, %QuitPrompt{} = prompt) do
    %{state | session: MingaEditor.State.Session.request_quit(state.session, prompt)}
  end

  @spec answer_quit_prompt(state(), QuitPrompt.choice()) :: state()
  defp answer_quit_prompt(
         %MingaEditor.State{session: %{pending_quit: %QuitPrompt{origin: origin}}} = state,
         choice
       ) do
    state = %{state | session: MingaEditor.State.Session.clear_quit_request(state.session)}
    answer_quit(state, origin, choice)
  end

  defp answer_quit_prompt(state, _choice), do: state

  @spec answer_quit(state(), QuitPrompt.origin(), QuitPrompt.choice()) :: state()
  defp answer_quit(state, {:application, request_id}, choice),
    do: decide_application_quit(state, request_id, choice)

  defp answer_quit(state, :editor, :cancel), do: state

  defp answer_quit(state, :editor, :save),
    do: save_quit_buffers(state, :editor, dirty_quit_buffers(state))

  defp answer_quit(state, :editor, :discard) do
    if any_buffer_dirty?(state), do: WaitRequests.cancel_all("discarded after quit confirmation")
    with_durable_drafts(state, :all, &shutdown_editor/1)
  end

  # The exit gate stays authoritative in `shutdown_editor/2`; checking it first keeps the prompt from
  # asking about a quit the gate would refuse.
  @spec with_published_agent_edits(state(), (state() -> state())) :: state()
  defp with_published_agent_edits(state, continue) do
    case pass_exit_gate(state, :gated) do
      {:ok, state} -> continue.(state)
      {:blocked, state} -> state
    end
  end

  @spec with_durable_drafts(state(), :active | :all | non_neg_integer(), (state() -> state())) ::
          state()
  defp with_durable_drafts(state, scope, close) do
    case DraftWorkflow.before_close(state, scope) do
      {:ok, state} -> close.(state)
      {:error, state} -> state
    end
  end

  @spec any_buffer_dirty?(state()) :: boolean()
  defp any_buffer_dirty?(state) do
    Enum.any?(BufferRegistry.buffer_inventory(state), fn pid ->
      try do
        Buffer.dirty?(pid)
      catch
        :exit, _ -> false
      end
    end)
  end

  @spec confirm_quit_enabled?(state()) :: boolean()
  defp confirm_quit_enabled?(state) do
    Minga.Config.Options.get(state.interaction.options_server, :confirm_quit)
  end

  # Validates a filetype name string against the Language registry.
  # Uses String.to_existing_atom to avoid atom table pollution from typos.
  @spec resolve_filetype(String.t()) :: {:ok, atom()} | {:error, String.t()}
  defp resolve_filetype(name) do
    atom = String.to_existing_atom(name)

    case Minga.Language.Registry.get(atom) do
      %Minga.Language{} -> {:ok, atom}
      nil -> {:error, "Unknown language: #{name}"}
    end
  rescue
    ArgumentError -> {:error, "Unknown language: #{name}"}
  end

  # Closes the current tab if multiple tabs are open, or exits the editor
  # if this is the last tab. Mirrors Neovim's `:q` hierarchy: close the
  # smallest container first, only exit when nothing is left to close.
  #
  # For file tabs, this closes the tab without killing the buffer (matching
  # Neovim where `:q` closes the window but the buffer stays in memory).
  # For agent tabs, session cleanup is needed so we delegate to close_agent_tab.
  @spec close_tab_or_quit(state(), exit_intent()) :: state()
  defp close_tab_or_quit(state, exit \\ :gated) do
    {state, active_tab} = Workflow.resolve_active_tab(state)

    case active_tab do
      %Tab{kind: :agent} -> close_agent_tab_or_quit(state, exit)
      %Tab{kind: :file, id: active_id} -> close_file_tab_or_quit(state, active_id, exit)
      _ -> shutdown_editor(state, exit)
    end
  end

  # The last agent tab passes the exit gate before its session is stopped, so a
  # refused quit leaves the session running.
  @spec close_agent_tab_or_quit(state(), exit_intent()) :: state()
  defp close_agent_tab_or_quit(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{tabs: [_single]}}}} = state,
         exit
       ) do
    case pass_exit_gate(state, exit) do
      {:ok, state} -> state |> cleanup_agent_session() |> exit_editor(0)
      {:blocked, state} -> state
    end
  end

  defp close_agent_tab_or_quit(state, _exit), do: close_agent_tab(state)

  defp close_file_tab_or_quit(state, active_id, exit \\ :gated) do
    tb = state.shell_runtime.state.tab_bar
    preferred_replacement_id = if tb.active_id == active_id, do: nil, else: tb.active_id

    if match?(%Tab{kind: :file}, TabBar.get(tb, active_id)) do
      state = MingaEditor.TabWorkflow.switch(state, active_id)

      if TabBar.count(tb) > 1,
        do: close_file_tab(state, preferred_replacement_id),
        else: quit_last_file_tab(state, exit)
    else
      state
    end
  end

  defp quit_last_file_tab(state, exit) do
    case quit_last_tab_option(state) do
      :empty_state -> remove_current_buffer(state, :force)
      _ -> shutdown_editor(state, exit)
    end
  end

  @spec quit_last_tab_option(state()) :: :quit | :empty_state
  defp quit_last_tab_option(state) do
    Minga.Config.Options.get(state.interaction.options_server, :quit_last_tab)
  catch
    :exit, _ -> :quit
  end

  @spec quit_would_exit_editor?(state()) :: boolean()
  defp quit_would_exit_editor?(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    case MingaEditor.Shell.Runtime.active_tab(state.shell_runtime) do
      %Tab{kind: :file} -> TabBar.count(tb) == 1 and quit_last_tab_option(state) == :quit
      %Tab{kind: :agent} -> TabBar.count(tb) == 1
      _ -> true
    end
  end

  defp quit_would_exit_editor?(_state), do: true

  @spec close_other_tabs(state()) :: state()
  defp close_other_tabs(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    active_id = tb.active_id
    closed_tabs = Enum.reject(TabBar.visible_file_tabs(tb), &(&1.id == active_id))
    :ok = complete_wait_requests_for_tabs(closed_tabs)
    tb = remove_tabs(tb, closed_tabs)

    Minga.Log.info(:editor, "Closed other tabs")

    shell_state =
      MingaEditor.Shell.Traditional.State.install_tab_bar(
        MingaEditor.Shell.Runtime.state(state.shell_runtime),
        tb
      )

    %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }
    |> EditorState.prune_buffer_identities()
  end

  defp close_other_tabs(state), do: state

  @spec close_tabs_to_right(state()) :: state()
  defp close_tabs_to_right(%{shell_runtime: %{state: %{tab_bar: %TabBar{} = tb}}} = state) do
    visible = TabBar.visible_file_tabs(tb)

    case Enum.find_index(visible, &(&1.id == tb.active_id)) do
      nil ->
        NoticeWorkflow.publish(
          state,
          "Active tab not found in visible tabs"
        )

      idx ->
        right_tabs = Enum.drop(visible, idx + 1)

        if right_tabs == [] do
          NoticeWorkflow.publish(state, "No tabs to the right")
        else
          :ok = complete_wait_requests_for_tabs(right_tabs)
          tb = remove_tabs(tb, right_tabs)
          Minga.Log.info(:editor, "Closed tabs to the right")

          shell_state =
            MingaEditor.Shell.Traditional.State.install_tab_bar(
              MingaEditor.Shell.Runtime.state(state.shell_runtime),
              tb
            )

          %{
            state
            | shell_runtime:
                MingaEditor.Shell.Runtime.install_traditional_state(
                  state.shell_runtime,
                  shell_state
                )
          }
          |> EditorState.prune_buffer_identities()
        end
    end
  end

  defp close_tabs_to_right(state), do: state

  @spec close_all_file_tabs(state()) :: state()
  defp close_all_file_tabs(%{shell_runtime: %{state: %{tab_bar: %TabBar{}}}} = state) do
    state
    |> close_other_tabs()
    |> execute(:kill_buffer)
  end

  defp close_all_file_tabs(state), do: state

  @spec remove_tabs(TabBar.t(), [Tab.t()]) :: TabBar.t()
  defp remove_tabs(tb, tabs) do
    Enum.reduce(tabs, tb, fn tab, acc ->
      case TabBar.remove(acc, tab.id) do
        {:ok, new_tb} -> new_tb
        :last_tab -> acc
      end
    end)
  end

  # The native Quit asks the same question in the same prompt as `SPC q q`, so the frontend shows no
  # dialog of its own: the correlated request waits for the answer while the prompt shows. Native
  # Quit counts unsaved files whatever `confirm_quit` says, because macOS expects the question.
  @spec begin_application_quit_resolution(state(), non_neg_integer()) :: state()
  defp begin_application_quit_resolution(state, request_id) do
    case quit_prompt(state, {:application, request_id}, true) do
      nil ->
        proceed_application_quit(state, request_id, :inventory)

      %QuitPrompt{} = prompt ->
        # Needs decision tells the frontend that Minga asks in its own prompt, so the frontend stops
        # holding the native quit and waits for the outcome.
        state
        |> prepare_application_quit_response(
          request_id,
          :inventory,
          :needs_decision,
          prompt.unsaved,
          "",
          ""
        )
        |> show_application_quit_prompt(request_id, prompt)
    end
  end

  # The prompt shows only once the frontend has Needs decision, so an answer always finds the request
  # waiting for it. A retried response shows it when the retry is delivered; a lost frontend shows none.
  @spec show_application_quit_prompt(state(), non_neg_integer(), QuitPrompt.t()) :: state()
  defp show_application_quit_prompt(
         %{session: %{application_quit: {:awaiting_decision, request_id}}} = state,
         request_id,
         prompt
       ),
       do: show_quit_prompt(state, prompt)

  defp show_application_quit_prompt(state, _request_id, _prompt), do: state

  @spec dirty_quit_buffers(state()) :: [{pid(), String.t()}]
  defp dirty_quit_buffers(state) do
    state
    |> BufferRegistry.buffer_inventory()
    |> Enum.reduce([], fn buffer, dirty ->
      try do
        if Buffer.dirty?(buffer),
          do: [{buffer, Helpers.buffer_display_name(buffer)} | dirty],
          else: dirty
      catch
        :exit, _reason -> dirty
      end
    end)
    |> Enum.reverse()
  end

  # The quit prompt's `s`, whichever quit asked, saves each unsaved file through format-on-save, one at a
  # time, then quits. The first file that cannot be formatted or saved cancels the quit and says why.
  @spec save_quit_buffers(state(), QuitPrompt.origin(), [{pid(), String.t()}]) ::
          state()
  defp save_quit_buffers(state, origin, []) do
    case dirty_quit_buffers(state) do
      [] ->
        Minga.Log.info(:editor, "Saved every unsaved file before quitting")
        finish_quit_save(state, origin)

      dirty_buffers ->
        save_quit_buffers(state, origin, dirty_buffers)
    end
  end

  defp save_quit_buffers(state, origin, [{buffer, name} | rest]) do
    try do
      save_quit_buffer(state, origin, buffer, name, rest)
    catch
      :exit, reason ->
        fail_quit_save(state, origin, name, "buffer closed: #{inspect(reason)}")
    end
  end

  @spec save_quit_buffer(
          state(),
          QuitPrompt.origin(),
          pid(),
          String.t(),
          [{pid(), String.t()}]
        ) :: state()
  defp save_quit_buffer(state, origin, buffer, name, rest) do
    case {Buffer.dirty?(buffer), Buffer.file_path(buffer)} do
      {false, _path} ->
        save_quit_buffers(state, origin, rest)

      {true, nil} ->
        fail_quit_save(
          state,
          origin,
          name,
          "A destination is required. Use :w <filename> before quitting."
        )

      {true, _path} ->
        version = Buffer.version(buffer)
        action = {:quit_save, origin, rest, name}
        continuation = {:save_after_format, buffer, version, action}

        case format_quit_buffer(state, buffer, continuation) do
          {:pending, state} ->
            state

          {:not_configured, state} ->
            elem(finish_save_continuation(state, continuation, :unchanged), 1)

          {:failed, reason, state} ->
            fail_quit_save(
              state,
              origin,
              name,
              application_quit_setup_failure_detail(reason)
            )
        end
    end
  end

  @spec format_quit_buffer(state(), pid(), save_continuation()) ::
          {:pending, state()}
          | {:not_configured, state()}
          | {:failed, Commands.Formatting.application_quit_setup_failure(), state()}
  defp format_quit_buffer(state, buffer, continuation) do
    if Buffer.get_option(buffer, :format_on_save) do
      Commands.Formatting.format_for_application_quit(state, buffer, continuation)
    else
      {:not_configured, state}
    end
  end

  @spec application_quit_setup_failure_detail(
          Commands.Formatting.application_quit_setup_failure()
        ) :: String.t()
  defp application_quit_setup_failure_detail({:formatter_not_found, command}),
    do: "formatter not found: #{command}"

  defp application_quit_setup_failure_detail(:scheduler_unavailable),
    do: "formatter scheduler unavailable"

  defp application_quit_setup_failure_detail({:scheduling_rejected, reason}),
    do: "format was not scheduled: #{reason}"

  @spec proceed_application_quit(
          state(),
          non_neg_integer(),
          MingaEditor.State.Session.application_quit_policy_intent()
        ) :: state()
  defp proceed_application_quit(state, origin, intent) when intent in [:inventory, :save] do
    prepare_application_quit_response(state, origin, intent, :proceeding, 0, "", "")
  end

  @spec fail_quit_save(
          state(),
          QuitPrompt.origin(),
          String.t(),
          String.t()
        ) :: state()
  defp fail_quit_save(state, origin, buffer_name, detail) do
    state = NoticeWorkflow.publish(state, "Quit cancelled: #{buffer_name}: #{detail}")

    case origin do
      :editor ->
        state

      {:application, request_id} ->
        prepare_application_quit_response(
          state,
          request_id,
          :save,
          :save_failed,
          length(dirty_quit_buffers(state)),
          buffer_name,
          detail
        )
    end
  end

  # Every file is saved: an editor quit shuts down, and a native quit tells the frontend it proceeds.
  @spec finish_quit_save(state(), QuitPrompt.origin()) :: state()
  defp finish_quit_save(state, :editor), do: with_durable_drafts(state, :all, &shutdown_editor/1)

  defp finish_quit_save(state, {:application, request_id}),
    do: proceed_application_quit(state, request_id, :save)

  @spec prepare_application_quit_response(
          state(),
          non_neg_integer(),
          MingaEditor.State.Session.application_quit_policy_intent(),
          MingaEditor.Frontend.Protocol.application_quit_outcome(),
          non_neg_integer(),
          String.t(),
          String.t()
        ) :: state()
  defp prepare_application_quit_response(
         state,
         request_id,
         intent,
         outcome,
         dirty_count,
         buffer_name,
         detail
       ) do
    case MingaEditor.State.Session.prepare_application_quit_response(
           state.session,
           request_id,
           intent,
           outcome
         ) do
      {:ok, session} ->
        state = EditorState.accept_application_quit_transition(state, session)

        deliver_application_quit_response(
          state,
          request_id,
          outcome,
          dirty_count,
          buffer_name,
          detail
        )

      :stale ->
        state
    end
  end

  @spec deliver_application_quit_response(
          state(),
          non_neg_integer(),
          MingaEditor.Frontend.Protocol.application_quit_outcome(),
          non_neg_integer(),
          String.t(),
          String.t()
        ) :: state()
  defp deliver_application_quit_response(
         state,
         request_id,
         outcome,
         dirty_count,
         buffer_name,
         detail
       ) do
    case emit_application_quit_response(
           state,
           request_id,
           outcome,
           dirty_count,
           buffer_name,
           detail
         ) do
      {:accepted, state} ->
        complete_application_quit_response(state, request_id, outcome)

      {:unwritable, state} ->
        Process.send_after(
          self(),
          {:retry_application_quit_response, request_id, outcome, dirty_count, buffer_name,
           detail},
          @application_quit_retry_ms
        )

        state

      {:disconnected, state} ->
        cancel_unreachable_application_quit(state, request_id)
    end
  end

  @spec complete_application_quit_response(
          state(),
          non_neg_integer(),
          MingaEditor.Frontend.Protocol.application_quit_outcome()
        ) :: state()
  defp complete_application_quit_response(state, request_id, outcome) do
    case MingaEditor.State.Session.complete_application_quit_response(
           state.session,
           request_id,
           outcome
         ) do
      {:ok, session, intent} ->
        state
        |> EditorState.accept_application_quit_transition(session)
        |> finish_application_quit_response(intent, outcome)

      :stale ->
        state
    end
  end

  @spec finish_application_quit_response(
          state(),
          MingaEditor.State.Session.application_quit_policy_intent(),
          MingaEditor.Frontend.Protocol.application_quit_outcome()
        ) :: state()
  defp finish_application_quit_response(state, :discard, :proceeding) do
    :ok = WaitRequests.cancel_all("discarded after native quit confirmation")
    shutdown_editor(state)
  end

  defp finish_application_quit_response(state, intent, :proceeding)
       when intent in [:inventory, :save],
       do: shutdown_editor(state)

  defp finish_application_quit_response(state, _intent, _outcome), do: state

  @spec cancel_unreachable_application_quit(state(), non_neg_integer()) :: state()
  defp cancel_unreachable_application_quit(state, request_id) do
    case MingaEditor.State.Session.cancel_application_quit(state.session, request_id) do
      {:ok, session} ->
        state
        |> EditorState.accept_application_quit_transition(session)
        |> NoticeWorkflow.publish("Quit cancelled: native frontend communication is unavailable")

      :stale ->
        state
    end
  end

  @spec emit_application_quit_response(
          state(),
          non_neg_integer(),
          MingaEditor.Frontend.Protocol.application_quit_outcome(),
          non_neg_integer(),
          String.t(),
          String.t()
        ) :: {MingaEditor.Frontend.Manager.lifecycle_admission(), state()}
  defp emit_application_quit_response(
         state,
         request_id,
         outcome,
         dirty_count,
         buffer_name,
         detail
       ) do
    response =
      MingaEditor.Frontend.Protocol.encode_application_quit_response(
        request_id,
        outcome,
        dirty_count,
        buffer_name,
        detail
      )

    admission = MingaEditor.Frontend.send_lifecycle_command(state.frontend.port_manager, response)
    {admission, state}
  catch
    :exit, _reason -> {:disconnected, state}
  end

  @spec save_active_buffer(state(), :save | :save_quit) :: save_result() | {:pending, state()}
  defp save_active_buffer(state, action \\ :save)

  defp save_active_buffer(%{workspace: %{buffers: %{active: buf}}} = state, action) do
    try do
      version = Buffer.version(buf)

      action =
        if action == :save_quit,
          do: {:save_quit, state.shell_runtime.state.tab_bar.active_id},
          else: action

      continuation = {:save_after_format, buf, version, action}

      case maybe_format_on_save(state, buf, continuation) do
        {:pending, state} ->
          {:pending, state}

        {:ready, state} ->
          finish_save_continuation(state, continuation, :unchanged)
      end
    catch
      :exit, reason ->
        {:error, NoticeWorkflow.publish(state, "Save failed: #{inspect(reason)}")}
    end
  end

  @spec save_all_buffers(state()) :: save_result()
  defp save_all_buffers(state),
    do: save_all_buffers(state, BufferRegistry.buffer_inventory(state))

  @spec save_all_buffers(state(), [pid()]) :: save_result()
  defp save_all_buffers(state, []), do: {:ok, state}

  defp save_all_buffers(state, [buf | rest]) do
    try do
      if Buffer.dirty?(buf) do
        case Buffer.save(buf) do
          :ok -> save_all_buffers(state, rest)
          {:error, _reason} -> {:error, state}
        end
      else
        save_all_buffers(state, rest)
      end
    catch
      :exit, _reason -> {:error, state}
    end
  end

  @spec complete_wait_requests_for_tabs([Tab.t()]) :: :ok
  defp complete_wait_requests_for_tabs(tabs) do
    Enum.each(tabs, fn %Tab{context: context} ->
      case TabContext.to_workspace_map(context) do
        %{buffers: %Buffers{active: buffer}} -> complete_wait_on_close(buffer)
        _other -> :ok
      end
    end)
  end

  @spec complete_active_wait_on_close(state()) :: :ok
  defp complete_active_wait_on_close(%{workspace: %{buffers: %{active: buffer}}}) do
    complete_wait_on_close(buffer)
  end

  defp complete_active_wait_on_close(_state), do: :ok

  @spec complete_retained_wait_on_close(state()) :: :ok
  defp complete_retained_wait_on_close(%{workspace: %{buffers: %{active: buffer}}})
       when is_pid(buffer) do
    if Buffer.dirty?(buffer), do: :ok, else: complete_wait_on_close(buffer)
  catch
    :exit, _reason -> WaitRequests.cancel(buffer, "buffer closed unexpectedly")
  end

  defp complete_retained_wait_on_close(_state), do: :ok

  @spec complete_wait_on_close(pid() | nil) :: :ok
  defp complete_wait_on_close(buffer) when is_pid(buffer) do
    if Buffer.dirty?(buffer) do
      WaitRequests.cancel(buffer, "closed with unsaved changes")
    else
      case Buffer.file_path(buffer) do
        path when is_binary(path) -> WaitRequests.close(buffer, path)
        _other -> WaitRequests.cancel(buffer, "buffer closed without the requested target")
      end
    end
  catch
    :exit, _ -> WaitRequests.cancel(buffer, "buffer closed unexpectedly")
  end

  defp complete_wait_on_close(_buffer), do: :ok

  @spec cancel_active_wait_request(state(), String.t()) :: state()
  defp cancel_active_wait_request(
         %{workspace: %{buffers: %{active: buffer}}} = state,
         reason
       )
       when is_pid(buffer) do
    if Buffer.dirty?(buffer), do: WaitRequests.cancel(buffer, reason)
    state
  catch
    :exit, _ ->
      :ok = WaitRequests.cancel(buffer, reason)
      state
  end

  defp cancel_active_wait_request(state, _reason), do: state

  # Exits the editor. Single exit decision: every ordinary exit (`:q`, `:qa`,
  # `:wq`, `:wqa`, `ZZ`, the quit prompt, native quit) passes the staged agent
  # edit gate here, and every force exit (`:q!`, `:qa!`) discards them
  # explicitly. `:cq` discards in `abort_quit_editor/1`.
  @spec shutdown_editor(state(), exit_intent()) :: state()
  defp shutdown_editor(state, exit \\ :gated) do
    case pass_exit_gate(state, exit) do
      {:ok, state} -> exit_editor(state, 0)
      {:blocked, state} -> state
    end
  end

  @spec pass_exit_gate(state(), exit_intent()) :: {:ok, state()} | {:blocked, state()}
  defp pass_exit_gate(state, exit) do
    with {:ok, state} <- FileTreeMutation.require_idle(state) do
      case exit do
        :gated -> EditPublication.before_quit(state)
        :discard -> {:ok, EditPublication.discard_all(state)}
      end
    end
  end

  # The shutdown function is injectable via application config so the chaos
  # fuzzer can prevent `System.stop/1` from killing the VM mid-test.
  @spec exit_editor(state(), 0) :: state()
  defp exit_editor(state, 0) do
    # The next `minga .` in this project picks up exactly where this quit left off.
    :ok = MingaEditor.Handlers.SessionHandler.save_now(state)
    exit_status = release_swap_exit_status(state, 0)

    if any_buffer_dirty?(state) do
      :ok = WaitRequests.cancel_all("editor closed with unsaved changes")
    else
      :ok = WaitRequests.accept_all()
    end

    shutdown_fn = Application.get_env(:minga, :shutdown_fn, &System.stop/1)
    shutdown_fn.(exit_status)
    state
  end

  # A quit is the user's decision about every open buffer: its changes are saved, or given up.
  # The supervisor stops buffers without running their `terminate/2`, so their swap files are released here.
  # After a crash, a kill or a lost frontend nobody decided, and the swap files stay for the next start.
  @spec release_swap_exit_status(state(), 0 | 1) :: 0 | 1
  defp release_swap_exit_status(state, requested) do
    case Keyword.get(MingaEditor.State.Session.swap_opts(state.session), :swap_dir) do
      swap_dir when is_binary(swap_dir) ->
        case Minga.Buffer.release_swaps(swap_dir) do
          :ok ->
            requested

          {:error, failed} ->
            Enum.each(failed, fn {path, reason} ->
              Minga.Log.warning(
                :editor,
                "Quit did not discard the swap for #{path}: #{inspect(reason)}. It may still be available for recovery."
              )
            end)

            1
        end

      nil ->
        requested
    end
  end

  # Aborts the editor with a non-zero exit code. Used by `:cq` / `:cquit`
  # so external tools (like `git commit`) can detect the user cancelled.
  @spec abort_quit_editor(state()) :: state()
  defp abort_quit_editor(state) do
    state = EditPublication.discard_all(state)
    :ok = WaitRequests.cancel_all("editor aborted")
    exit_status = release_swap_exit_status(state, 1)
    shutdown_fn = Application.get_env(:minga, :shutdown_fn, &System.stop/1)
    shutdown_fn.(exit_status)
    state
  end

  defp close_file_tab(state, preferred_replacement_id) do
    tb = state.shell_runtime.state.tab_bar
    closed_buffer = state.workspace.buffers.active
    active_tab = MingaEditor.Shell.Runtime.active_tab(state.shell_runtime)
    label = if active_tab, do: active_tab.label, else: "tab"

    replacement_id =
      (TabBar.has_tab?(tb, preferred_replacement_id) && preferred_replacement_id) ||
        (active_tab && replacement_tab_id(tb, active_tab))

    :ok = complete_retained_wait_on_close(state)
    Minga.Log.info(:editor, "Closed: #{label}")

    state
    |> remove_current_tab(replacement_id)
    |> restore_after_tab_close(preferred_replacement_id)
    |> MingaEditor.Agent.QueuedInputEdit.retire_closed_buffer(closed_buffer)
  end

  @spec has_neighbor_tab?(state()) :: boolean()
  defp has_neighbor_tab?(%{shell_runtime: %{state: %{tab_bar: %TabBar{tabs: [_, _ | _]}}}}),
    do: true

  defp has_neighbor_tab?(_state), do: false

  @doc "Restores the next tab, or the project home, when the last active file buffer closes."
  @spec restore_after_last_buffer(state()) :: state()
  def restore_after_last_buffer(state) do
    if has_neighbor_tab?(state) do
      state
      |> remove_current_tab(nil)
      |> restore_remaining_tab()
      |> EditorState.prune_buffer_identities()
    else
      EditorState.enter_empty_state(state)
    end
  end

  @spec restore_remaining_tab(state()) :: state()
  defp restore_remaining_tab(state) do
    state = restore_active_tab_context(state)

    case {state.workspace.buffers.active, Runtime.active_tab_kind(state.shell_runtime)} do
      {nil, :agent} ->
        state

      {nil, _file} ->
        EditorState.enter_empty_state(state)

      {_buffer, _kind} ->
        MingaEditor.BufferActivation.activate(state, state.workspace.buffers,
          notify_shell?: false
        )
    end
  end

  @spec remove_current_tab(state(), Tab.id() | nil) :: state()
  defp remove_current_tab(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{active_id: active_id} = tb}}} = state,
         replacement_id
       )
       when is_integer(active_id) do
    case TabBar.remove(tb, active_id) do
      {:ok, new_tb} ->
        state = EditorState.retire_lsp_operations_for_tab(state, active_id)
        tab_bar = maybe_switch_to_replacement(new_tb, replacement_id)

        shell_state =
          MingaEditor.Shell.Traditional.State.install_tab_bar(
            MingaEditor.Shell.Runtime.state(state.shell_runtime),
            tab_bar
          )

        %{
          state
          | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell_state)
        }

      :last_tab ->
        EditorState.retire_lsp_operations_for_tab(state, active_id)
    end
  end

  defp remove_current_tab(state, _replacement_id), do: state

  @spec maybe_switch_to_replacement(TabBar.t(), Tab.id() | nil) :: TabBar.t()
  defp maybe_switch_to_replacement(tb, nil), do: tb
  defp maybe_switch_to_replacement(tb, replacement_id), do: TabBar.switch_to(tb, replacement_id)

  @spec replacement_tab_id(TabBar.t(), Tab.t()) :: Tab.id() | nil
  defp replacement_tab_id(%TabBar{} = tb, %Tab{id: active_id, group_id: group_id}) do
    replacement_file_tab_id(tb, active_id) ||
      replacement_tab_in_workspace_id(tb, active_id, group_id)
  end

  @spec replacement_file_tab_id(TabBar.t(), Tab.id()) :: Tab.id() | nil
  defp replacement_file_tab_id(%TabBar{} = tb, active_id) do
    tabs = TabBar.visible_file_tabs(tb)

    case Enum.find_index(tabs, &(&1.id == active_id)) do
      nil -> nil
      idx -> replacement_file_tab_id(tabs, idx)
    end
  end

  @spec replacement_file_tab_id([Tab.t()], non_neg_integer()) :: Tab.id() | nil
  defp replacement_file_tab_id(tabs, idx) do
    right = Enum.drop(tabs, idx + 1)
    left = tabs |> Enum.take(idx) |> Enum.reverse()

    case right ++ left do
      [%Tab{id: id} | _] -> id
      [] -> nil
    end
  end

  @spec replacement_tab_in_workspace_id(TabBar.t(), Tab.id(), non_neg_integer()) :: Tab.id() | nil
  defp replacement_tab_in_workspace_id(%TabBar{tabs: tabs}, active_id, group_id) do
    case Enum.find(tabs, &(&1.group_id == group_id and &1.id != active_id)) do
      %Tab{id: id} -> id
      nil -> nil
    end
  end

  # Restores the now-active tab's snapshotted context into live editor state.
  # Called after removing a tab to switch the editor to the neighbor tab's
  # buffers, windows, viewport, and Agent presentation.
  @spec restore_active_tab_context(state()) :: state()
  defp restore_active_tab_context(state) do
    case MingaEditor.Shell.Runtime.active_tab(state.shell_runtime) do
      %Tab{kind: :agent, context: context} ->
        MingaEditor.TabWorkflow.restore_context(state, context)

      %Tab{context: context} when is_map(context) ->
        if TabContext.empty?(context) do
          state
        else
          MingaEditor.TabWorkflow.restore_context(state, context)
        end

      _ ->
        state
    end
  end

  # Returns the lowest unused untitled number so long sessions reuse freed
  # names instead of drifting to Untitled-14.
  @spec next_new_buffer_number([pid()]) :: pos_integer()
  defp next_new_buffer_number(buffers) do
    used =
      buffers
      |> Enum.flat_map(fn buf ->
        try do
          [Buffer.buffer_name(buf)]
        catch
          :exit, _ -> []
        end
      end)
      |> Enum.flat_map(fn
        "Untitled-" <> rest ->
          case Integer.parse(rest) do
            {n, ""} -> [n]
            _ -> []
          end

        _ ->
          []
      end)
      |> MapSet.new()

    Enum.find(Stream.iterate(1, &(&1 + 1)), &(not MapSet.member?(used, &1)))
  end

  # ── Save-as ──────────────────────────────────────────────────────────────

  # Writes the active buffer to `path` and adopts it as the buffer's
  # identity: the buffer drops any scratch display name (e.g. Untitled-1),
  # re-detects filetype, and the tab label / picker / statusline all derive
  # from the new basename.
  @spec save_buffer_as(state(), String.t(), overwrite: boolean()) :: state()
  defp save_buffer_as(%{workspace: %{buffers: %{active: buf}}} = state, path,
         overwrite: overwrite
       )
       when is_pid(buf) do
    save_buffer_as(state, buf, path, overwrite: overwrite)
  end

  defp save_buffer_as(state, _path, _opts) do
    NoticeWorkflow.publish(state, "No active buffer")
  end

  @spec save_buffer_as(state(), pid(), String.t(), overwrite: boolean()) :: state()
  defp save_buffer_as(state, buf, path, overwrite: overwrite) when is_pid(buf) do
    case Buffer.prepare_save_as(buf, Path.expand(path), overwrite) do
      {:ok, intent} ->
        write_buffer_as(state, buf, intent)

      {:error, :file_exists} ->
        NoticeWorkflow.publish(state, "File exists: #{Path.basename(path)} (use :w! to override)")

      {:error, reason} ->
        NoticeWorkflow.publish(state, "Save failed: #{inspect(reason)}")
    end
  end

  @spec write_buffer_as(state(), pid(), Buffer.save_intent()) :: state()
  defp write_buffer_as(state, buf, intent) do
    adopt_target_filetype(buf, intent.target)
    version = Buffer.version(buf)
    continuation = {:save_after_format, buf, version, {:save_as, intent}}

    case maybe_format_on_save(state, buf, continuation) do
      {:pending, state} -> state
      {:ready, state} -> elem(finish_save_continuation(state, continuation, :unchanged), 1)
    end
  end

  # Pre-save transforms (format-on-save) must run against the filetype the
  # buffer is about to become, not the scratch default, so the first
  # `:w foo.ex` of an untitled buffer formats as Elixir. The `save_as`
  # handler re-detects afterwards, which is idempotent with this.
  @spec adopt_target_filetype(pid(), String.t()) :: :ok
  defp adopt_target_filetype(buf, target) do
    if Buffer.file_path(buf) == nil do
      first_line = buf |> Buffer.lines(0, 1) |> List.first("")
      Buffer.set_filetype(buf, Minga.Language.detect_filetype_from_content(target, first_line))
    end

    :ok
  end

  # ── Pre-save transforms ─────────────────────────────────────────────────

  @spec maybe_format_on_save(state(), pid(), save_continuation()) ::
          {:pending, state()} | {:ready, state()}
  defp maybe_format_on_save(state, buf, continuation) do
    if Buffer.get_option(buf, :format_on_save) do
      Commands.Formatting.format_for_save(state, buf, continuation)
    else
      {:ready, state}
    end
  end

  @spec continue_after_format(state(), save_continuation(), format_terminal()) :: state()
  def continue_after_format(state, continuation, terminal) do
    elem(finish_save_continuation(state, continuation, terminal), 1)
  end

  @spec finish_save_continuation(state(), save_continuation(), format_terminal()) :: save_result()
  defp finish_save_continuation(
         state,
         {:save_after_format, buffer, requested_version, {:quit_save, origin, rest, name}},
         terminal
       ) do
    finish_quit_format(
      state,
      buffer,
      requested_version,
      origin,
      rest,
      name,
      terminal
    )
  end

  defp finish_save_continuation(
         state,
         {:save_after_format, buf, requested_version, action},
         terminal
       ) do
    case terminal do
      :stale ->
        stale_save(state)

      :canceled ->
        stale_save(state)

      {:failed, :not_alive} ->
        {:error, NoticeWorkflow.publish(state, "Save failed: buffer closed")}

      :unchanged ->
        save_continued(state, buf, requested_version, action)

      {:failed, %Minga.Editing.Formatter.Failure{}} ->
        {:error, NoticeWorkflow.publish(state, "Save skipped: formatter failed")}

      {:failed, _reason} ->
        save_continued(state, buf, requested_version, action)

      {:committed, committed_version} ->
        save_continued(state, buf, committed_version, action)
    end
  catch
    :exit, _reason ->
      {:error, NoticeWorkflow.publish(state, "Save failed: buffer closed")}
  end

  defp stale_save(state) do
    {:error, NoticeWorkflow.publish(state, "Save skipped: buffer changed during formatting")}
  end

  @spec finish_quit_format(
          state(),
          pid(),
          non_neg_integer(),
          QuitPrompt.origin(),
          [{pid(), String.t()}],
          String.t(),
          format_terminal()
        ) :: save_result()
  defp finish_quit_format(
         state,
         buffer,
         requested_version,
         origin,
         rest,
         name,
         :unchanged
       ),
       do:
         save_continued(
           state,
           buffer,
           requested_version,
           {:quit_save, origin, rest, name}
         )

  defp finish_quit_format(
         state,
         buffer,
         _requested_version,
         origin,
         rest,
         name,
         {:committed, committed_version}
       ),
       do:
         save_continued(
           state,
           buffer,
           committed_version,
           {:quit_save, origin, rest, name}
         )

  defp finish_quit_format(
         state,
         _buffer,
         _requested_version,
         origin,
         _rest,
         name,
         terminal
       ) do
    detail = application_quit_format_failure_detail(terminal)
    {:error, fail_quit_save(state, origin, name, detail)}
  end

  @spec application_quit_format_failure_detail(format_terminal()) :: String.t()
  defp application_quit_format_failure_detail(:stale),
    do: "buffer changed during formatting"

  defp application_quit_format_failure_detail(:canceled), do: "formatting was cancelled"
  defp application_quit_format_failure_detail({:failed, :not_alive}), do: "buffer closed"

  defp application_quit_format_failure_detail({:failed, %Minga.Editing.Formatter.Failure{}}),
    do: "formatter failed"

  defp application_quit_format_failure_detail({:failed, reason}),
    do: "formatting failed: #{inspect(reason)}"

  defp save_continued(state, buf, version, :save) do
    case Buffer.save_if_version(buf, version, save_transform_opts(buf)) do
      :ok ->
        name = Helpers.buffer_display_name(buf)
        {:ok, NoticeWorkflow.publish(state, "Wrote #{name}")}

      {:error, :stale} ->
        stale_save(state)

      {:error, :file_changed} ->
        {:error, handle_file_changed_on_save(state, buf)}

      {:error, :no_file_path} ->
        {:error, NoticeWorkflow.publish(state, "No file name — use :w <filename>")}

      {:error, reason} ->
        {:error, NoticeWorkflow.publish(state, "Save failed: #{inspect(reason)}")}
    end
  end

  defp save_continued(state, buf, version, {:save_quit, origin_tab_id}) do
    case save_continued(state, buf, version, :save) do
      {:ok, state} -> {:ok, close_file_tab_or_quit(state, origin_tab_id)}
      error -> error
    end
  end

  defp save_continued(
         state,
         buffer,
         version,
         {:quit_save, origin, rest, name}
       ) do
    case Buffer.save_if_version(buffer, version, save_transform_opts(buffer)) do
      :ok ->
        {:ok, save_quit_buffers(state, origin, rest)}

      {:error, :stale} ->
        {:error, fail_quit_save(state, origin, name, "buffer changed before save")}

      {:error, :file_changed} ->
        {:error, fail_quit_save(state, origin, name, "file changed outside Minga")}

      {:error, :no_file_path} ->
        {:error,
         fail_quit_save(
           state,
           origin,
           name,
           "A destination is required. Use :w <filename> before quitting."
         )}

      {:error, reason} ->
        {:error, fail_quit_save(state, origin, name, inspect(reason))}
    end
  catch
    :exit, reason ->
      {:error, fail_quit_save(state, origin, name, "buffer closed: #{inspect(reason)}")}
  end

  defp save_continued(state, buf, version, {:save_as, intent}) do
    case Buffer.save_as_if_version(buf, version, intent, save_transform_opts(buf)) do
      :ok ->
        state =
          state
          |> MingaEditor.BufferFileIdentity.rebind(buf, intent.target)
          |> MingaEditor.BufferActivation.refresh_presentation()
          |> setup_highlight_or_defer()
          |> NoticeWorkflow.publish("Wrote #{Path.basename(intent.target)}")

        {:ok, state}

      {:error, :stale} ->
        stale_save(state)

      {:error, :file_changed} ->
        {:error, handle_file_changed_on_save(state, buf)}

      {:error, :file_exists} ->
        {:error,
         NoticeWorkflow.publish(
           state,
           "File exists: #{Path.basename(intent.target)} (use :w! to override)"
         )}

      {:error, reason} ->
        {:error, NoticeWorkflow.publish(state, "Save failed: #{inspect(reason)}")}
    end
  end

  defp save_transform_opts(buf) do
    [
      trim_trailing_whitespace: Buffer.get_option(buf, :trim_trailing_whitespace),
      insert_final_newline: Buffer.get_option(buf, :insert_final_newline)
    ]
  end

  # Opens a special buffer (like *Messages* or *Warnings*) as a popup if a
  # matching popup rule exists, otherwise falls back to normal buffer switching.
  # If the buffer is already open in a popup, toggles it closed.
  @doc """
  Opens a special buffer in a popup window or switches to it.
  """
  @spec open_special_buffer(state(), String.t(), pid()) :: state()
  def open_special_buffer(state, buffer_name, buffer_pid) do
    case find_popup_for_buffer(state, buffer_pid) do
      {:ok, popup_window_id} ->
        # Toggle: close the existing popup
        PopupLifecycle.close_popup(state, popup_window_id)

      :none ->
        open_special_buffer_new(state, buffer_name, buffer_pid)
    end
  end

  @doc "Shows a special buffer without toggling an already open popup closed."
  @spec show_special_buffer(state(), String.t(), pid()) :: state()
  def show_special_buffer(%{workspace: %{windows: %{map: map}}} = state, _name, buffer_pid)
      when map_size(map) == 0,
      do: switch_or_add_buffer(state, buffer_pid)

  def show_special_buffer(state, buffer_name, buffer_pid) do
    case find_popup_for_buffer(state, buffer_pid) do
      {:ok, popup_window_id} -> MingaEditor.WindowFocus.focus(state, popup_window_id)
      :none -> open_special_buffer_new(state, buffer_name, buffer_pid)
    end
  end

  # Opens a new popup for the buffer, or falls back to normal buffer switching.
  # Always focuses the popup since this is an explicit user command (not an
  # automatic popup trigger where the rule's focus setting would apply).
  @spec open_special_buffer_new(state(), String.t(), pid()) :: state()
  defp open_special_buffer_new(state, buffer_name, buffer_pid) do
    case PopupLifecycle.open_popup(state, buffer_name, buffer_pid) do
      {:ok, new_state} ->
        focus_popup_window(new_state, buffer_pid)

      :no_match ->
        switch_or_add_buffer(state, buffer_pid)
    end
  end

  # Ensures the popup window displaying the given buffer is focused.
  @spec focus_popup_window(state(), pid()) :: state()
  defp focus_popup_window(state, buffer_pid) do
    case find_popup_for_buffer(state, buffer_pid) do
      {:ok, popup_window_id} ->
        MingaEditor.WindowFocus.focus(state, popup_window_id)

      :none ->
        state
    end
  end

  @spec switch_or_add_buffer(state(), pid()) :: state()
  defp switch_or_add_buffer(state, buffer_pid) do
    idx = Enum.find_index(state.workspace.buffers.list, &(&1 == buffer_pid))

    case idx do
      nil -> Commands.add_buffer(state, buffer_pid)
      i -> switch_to_buffer(state, i)
    end
  end

  # Finds an existing popup window displaying the given buffer pid.
  @spec find_popup_for_buffer(state(), pid()) :: {:ok, Window.id()} | :none
  defp find_popup_for_buffer(state, buffer_pid) do
    result =
      Enum.find(state.workspace.windows.map, fn {_id, window} ->
        Window.popup?(window) and match?({:buffer, ^buffer_pid}, window.content)
      end)

    case result do
      {id, _window} -> {:ok, id}
      nil -> :none
    end
  end

  command(:save, "Save the current file", requires_buffer: true)
  command(:open_file_dialog, "Open files with the native dialog", requires_buffer: false)
  command(:save_as_dialog, "Save the current file as", requires_buffer: true)
  command(:force_save, "Force save the current file", requires_buffer: true)
  command(:reload, "Reload file from disk", requires_buffer: true)
  command(:quit, "Close tab or quit", requires_buffer: false)
  command(:force_quit, "Force close tab or quit", requires_buffer: false)
  command(:close_other_tabs, "Close all tabs except the active tab", requires_buffer: true)
  command(:kill_other_buffers, "Close all tabs except the active tab", requires_buffer: true)

  command(:close_tabs_to_right, "Close all tabs to the right of the active tab",
    requires_buffer: true
  )

  command(:kill_all_buffers, "Close all file tabs", requires_buffer: true)
  command(:quit_all, "Quit the editor (all tabs)", requires_buffer: false)
  command(:force_quit_all, "Force quit the editor (all tabs)", requires_buffer: false)
  command(:abort_quit, "Abort and quit with error exit code", requires_buffer: false)
  command(:quit_prompt_save, "Quit prompt: save all and quit", requires_buffer: false)
  command(:quit_prompt_discard, "Quit prompt: discard and quit", requires_buffer: false)
  command(:quit_prompt_cancel, "Quit prompt: cancel", requires_buffer: false)
  command(:buffer_list, "Switch buffer", requires_buffer: false)
  command(:buffer_list_all, "Switch buffer (all)", requires_buffer: true)
  command(:buffer_next, "Next buffer", requires_buffer: true)
  command(:buffer_prev, "Previous buffer", requires_buffer: true)
  command(:kill_buffer, "Kill current buffer", requires_buffer: true)
  command(:force_kill_buffer, "Force kill current buffer", requires_buffer: true)
  command(:view_messages, "Show messages in bottom panel", requires_buffer: false)
  command(:view_warnings, "Show warnings in bottom panel", requires_buffer: false)
  command(:open_config, "Open config file", requires_buffer: false)
  command(:tab_next, "Next tab", requires_buffer: true)
  command(:tab_prev, "Previous tab", requires_buffer: true)
  command(:pin_tab, "Toggle pin for the active tab", requires_buffer: true)
  command(:unpin_tab, "Unpin the active tab", requires_buffer: true)
  command(:move_tab_left, "Move active tab left", requires_buffer: true)
  command(:move_tab_right, "Move active tab right", requires_buffer: true)
  command(:new_buffer, "Create new empty buffer", requires_buffer: false)
  command(:reload_config, "Reload config", requires_buffer: false, execute: &reload_config/1)

  command(:alternate_file, "Switch to alternate file",
    requires_buffer: true,
    execute: &alternate_file/1
  )

  numbered_commands(:pinned_goto, 1..4, "Open pinned file",
    requires_buffer: false,
    execute: &pinned_goto/2
  )

  numbered_commands(:tab_goto, 1..9, "Switch to tab",
    requires_buffer: true,
    execute: &tab_goto/2
  )

  command(:cycle_line_numbers, "Cycle line number style (hybrid → absolute → relative → none)",
    requires_buffer: true,
    option_toggle:
      {:line_numbers,
       fn
         :hybrid -> :absolute
         :absolute -> :relative
         :relative -> :none
         :none -> :hybrid
       end}
  )

  command(:toggle_wrap, "Toggle word wrap",
    requires_buffer: true,
    option_toggle: :wrap
  )

  command(:toggle_invisible, "Toggle invisible characters",
    requires_buffer: true,
    option_toggle: :show_invisible
  )

  # ── Message panel commands ────────────────────────────────────────────────

  @spec view_messages(state()) :: state()
  defp view_messages(state) do
    new_panel = state.shell_runtime.state.bottom_panel |> BottomPanel.show()

    shell_state =
      MingaEditor.Shell.Traditional.State.install_bottom_panel(
        MingaEditor.Shell.Runtime.state(state.shell_runtime),
        new_panel
      )

    %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }
  end

  @spec view_warnings(state()) :: state()
  defp view_warnings(state) do
    new_panel = state.shell_runtime.state.bottom_panel |> BottomPanel.show(:warnings)

    shell_state =
      MingaEditor.Shell.Traditional.State.install_bottom_panel(
        MingaEditor.Shell.Runtime.state(state.shell_runtime),
        new_panel
      )

    %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }
  end

  # In headless mode, apply highlight setup synchronously; otherwise defer.
  @spec setup_highlight_or_defer(state()) :: state()
  defp setup_highlight_or_defer(%{frontend: %{backend: :headless}} = state),
    do: HighlightSync.setup_for_buffer(state)

  defp setup_highlight_or_defer(state) do
    send(self(), :setup_highlight)
    state
  end

  @spec execute_minga_review(state(), pid(), Minga.Command.Parser.range(), :keep | :reject) ::
          state()
  defp execute_minga_review(state, buffer, range, decision) do
    case review_range(state.workspace.editing.mode_state, buffer, range) do
      {:ok, selection} ->
        InFileReview.decide(state, buffer, selection, decision)

      {:error, :stale_selection} ->
        stale_ex_selection(state)
    end
  end

  @spec stale_ex_selection(state()) :: state()
  defp stale_ex_selection(state),
    do: NoticeWorkflow.publish(state, "The selection changed. Select the lines again.")

  @spec review_range(Mode.state(), pid(), Minga.Command.Parser.range()) ::
          {:ok, BufferProcess.review_selection()} | {:error, :stale_selection}
  defp review_range(
         %Minga.Mode.CommandState{visual_lines: {buffer, version, first, last}},
         buffer,
         :visual
       ),
       do: {:ok, {:lines, {first, last}, version}}

  defp review_range(_mode, _buffer, :visual), do: {:error, :stale_selection}
  defp review_range(_mode, _buffer, :whole_buffer), do: {:ok, {:lines, :whole, :current}}

  defp review_range(_mode, buffer, :current_line) do
    %{line: line, version: version} = Buffer.cursor_context(buffer)
    {:ok, {:lines, {line, line}, version}}
  end

  defp review_range(_mode, _buffer, :last_line), do: {:ok, {:lines, :last, :current}}

  defp review_range(_mode, _buffer, {:absolute, first, last}),
    do: {:ok, {:lines, {first - 1, last - 1}, :current}}

  # ── :sort command ──────────────────────────────────────────────────────────

  @spec execute_sort(state(), pid(), Minga.Command.Parser.range(), [
          Minga.Command.Parser.sort_flag()
        ]) :: state()
  defp execute_sort(state, buf, range, flags) do
    total_lines = Buffer.line_count(buf)
    {start_line, end_line} = resolve_range(range, buf, total_lines)

    if start_line < 0 or end_line >= total_lines or start_line > end_line do
      NoticeWorkflow.publish(
        state,
        "Invalid range: #{start_line + 1},#{end_line + 1}"
      )
    else
      content = Buffer.content(buf)
      lines = String.split(content, "\n")

      sorted_lines = do_sort(lines, start_line, end_line, flags)
      new_content = Enum.join(sorted_lines, "\n")

      Buffer.replace_content(buf, new_content)

      NoticeWorkflow.publish(
        state,
        "Sorted lines #{start_line + 1}-#{end_line + 1}"
      )
    end
  end

  @spec do_sort([String.t()], non_neg_integer(), non_neg_integer(), [
          Minga.Command.Parser.sort_flag()
        ]) :: [String.t()]
  defp do_sort(lines, start_line, end_line, flags) do
    {prefix, rest} = Enum.split(lines, start_line)
    {selected, suffix} = Enum.split(rest, end_line - start_line + 1)

    sorted =
      if :numeric in flags do
        Enum.sort_by(selected, &numeric_sort_key/1)
      else
        Enum.sort(selected)
      end

    sorted = if :reverse in flags, do: Enum.reverse(sorted), else: sorted
    sorted = if :unique in flags, do: Enum.uniq(sorted), else: sorted
    prefix ++ sorted ++ suffix
  end

  @spec numeric_sort_key(String.t()) :: integer()
  defp numeric_sort_key(line) do
    case Integer.parse(String.trim_leading(line)) do
      {num, _} -> num
      :error -> 0
    end
  end

  # ── :read command ──────────────────────────────────────────────────────────

  @spec execute_read(state(), pid(), String.t()) :: state()
  defp execute_read(state, buf, filename) do
    expanded_path = Path.expand(filename)

    case File.read(expanded_path) do
      {:ok, content} ->
        cursor = Buffer.cursor(buf)
        {_line, col} = cursor

        content_to_insert =
          if col == 0 do
            content <> "\n"
          else
            "\n" <> content <> "\n"
          end

        Buffer.insert_text(buf, content_to_insert)
        NoticeWorkflow.publish(state, "Read #{expanded_path}")

      {:error, reason} ->
        NoticeWorkflow.publish(
          state,
          "Failed to read #{filename}: #{inspect(reason)}"
        )
    end
  end

  # ── :! command ─────────────────────────────────────────────────────────────

  @spec execute_shell_command(state(), String.t()) :: state()
  defp execute_shell_command(state, command) do
    Minga.CommandOutput.run("*shell*", command,
      events_registry: state.extension_surfaces.events_registry
    )

    case Minga.CommandOutput.buffer("*shell*") do
      nil ->
        NoticeWorkflow.publish(
          state,
          "Failed to create output buffer"
        )

      buffer_pid ->
        Commands.add_buffer(state, buffer_pid)
    end
  end

  @spec handle_file_changed_on_save(state(), GenServer.server()) :: state()
  defp handle_file_changed_on_save(state, buf) do
    case Buffer.storage(buf) do
      {:remote, node, _base_path} ->
        handle_remote_file_changed_on_save(state, buf, node)

      _ ->
        NoticeWorkflow.publish(
          state,
          "WARNING: File changed on disk. Use :w! to force save."
        )
    end
  catch
    :exit, _reason ->
      NoticeWorkflow.publish(
        state,
        "WARNING: File changed on disk. Use :w! to force save."
      )
  end

  @spec handle_remote_file_changed_on_save(state(), GenServer.server(), node()) :: state()
  defp handle_remote_file_changed_on_save(state, buf, remote_node) do
    path = Buffer.file_path(buf)

    case read_remote_conflict_content(remote_node, path) do
      {:ok, content} ->
        state
        |> NoticeWorkflow.publish(
          "File changed on server since you opened it. Reload first, keep editing, show diff, or force save."
        )
        |> PickerUI.open(MingaEditor.UI.Picker.RemoteFileConflictSource, %{
          buffer: buf,
          path: path,
          content: content
        })

      {:error, reason} ->
        NoticeWorkflow.publish(
          state,
          "File changed on server since you opened it. Reload first, or force save. Could not load remote version: #{inspect(reason)}"
        )
    end
  catch
    :exit, reason ->
      NoticeWorkflow.publish(
        state,
        "File changed on server since you opened it. Reload first, or force save. Could not inspect remote conflict: #{inspect(reason)}"
      )
  end

  @spec read_remote_conflict_content(node(), String.t() | nil) ::
          {:ok, binary()} | {:error, term()}
  defp read_remote_conflict_content(_remote_node, nil), do: {:error, :no_file_path}

  defp read_remote_conflict_content(remote_node, path) do
    Minga.Distribution.File.read(remote_node, path,
      max_bytes: Minga.Distribution.File.max_file_bytes()
    )
  end

  # ── :global command ────────────────────────────────────────────────────────

  @spec execute_global(state(), pid(), String.t(), String.t()) :: state()
  defp execute_global(state, buf, pattern, command) do
    content = Buffer.content(buf)
    lines = String.split(content, "\n")

    matches? =
      case Regex.compile(pattern) do
        {:ok, regex} -> &Regex.match?(regex, &1)
        {:error, _reason} -> &String.contains?(&1, pattern)
      end

    matching_indexes = for {line, index} <- Stream.with_index(lines), matches?.(line), do: index

    case matching_indexes do
      [] ->
        NoticeWorkflow.publish(
          state,
          "Pattern not found: #{pattern}"
        )

      indexes ->
        nested_command = {:execute_ex_command, Minga.Command.Parser.parse(command)}

        Enum.reduce(indexes, state, fn index, acc_state ->
          Buffer.move_to(buf, {index, 0})
          execute(acc_state, nested_command)
        end)
    end
  end

  # ── :normal command ────────────────────────────────────────────────────────

  @spec execute_normal(state(), pid(), Minga.Command.Parser.range(), String.t()) :: state()
  defp execute_normal(state, buf, range, keys) do
    total_lines = Buffer.line_count(buf)
    {start_line, end_line} = resolve_range(range, buf, total_lines)

    if start_line < 0 or end_line >= total_lines or start_line > end_line do
      NoticeWorkflow.publish(
        state,
        "Invalid range: #{start_line + 1},#{end_line + 1}"
      )
    else
      key_tuples = keys |> String.graphemes() |> Enum.map(&string_to_key_tuple/1)

      state
      |> feed_keys_on_range(buf, start_line, end_line, key_tuples)
      |> NoticeWorkflow.publish("Normal executed on #{start_line + 1}-#{end_line + 1}")
    end
  end

  @spec feed_keys_on_range(state(), pid(), non_neg_integer(), non_neg_integer(), [Mode.key()]) ::
          state()
  defp feed_keys_on_range(state, buf, start_line, end_line, key_tuples) do
    Enum.reduce(start_line..end_line, state, fn line_idx, acc_state ->
      Buffer.move_to(buf, {line_idx, 0})
      feed_keys_to_fsm(acc_state, key_tuples)
    end)
  end

  @spec feed_keys_to_fsm(state(), [Mode.key()]) :: state()
  defp feed_keys_to_fsm(%{workspace: %{editing: vim}} = state, key_tuples) do
    vim = VimState.normalize(vim)

    {final_vim, final_state} =
      Enum.reduce(key_tuples, {vim, state}, fn key_tuple, {vim_state, acc_state} ->
        {new_mode, commands, new_mode_state} =
          Minga.Mode.process(vim_state.mode, key_tuple, vim_state.mode_state)

        updated_vim =
          if new_mode == vim_state.mode do
            VimState.set_mode_state(vim_state, new_mode_state)
          else
            VimState.transition(vim_state, new_mode, new_mode_state)
          end

        updated_state =
          Enum.reduce(List.wrap(commands), acc_state, fn cmd, s ->
            Commands.execute(s, cmd)
          end)

        {updated_vim, updated_state}
      end)

    %{
      final_state
      | workspace: MingaEditor.Session.State.set_editing(final_state.workspace, final_vim)
    }
  end

  @spec string_to_key_tuple(String.t()) :: Minga.Mode.key()
  defp string_to_key_tuple(key_str) do
    case key_str do
      "^" ->
        {94, 0}

      "$" ->
        {36, 0}

      "\\" ->
        {92, 0}

      c ->
        case String.to_charlist(c) do
          [code] -> {code, 0}
          _ -> {32, 0}
        end
    end
  end

  # ── Range resolution ───────────────────────────────────────────────────────

  @spec resolve_range(Minga.Command.Parser.range(), pid(), pos_integer()) ::
          {non_neg_integer(), non_neg_integer()}
  defp resolve_range(:whole_buffer, _buf, total_lines) do
    {0, max(0, total_lines - 1)}
  end

  defp resolve_range(:current_line, buf, _total_lines) do
    {line, _col} = Buffer.cursor(buf)
    {line, line}
  end

  defp resolve_range(:last_line, _buf, total_lines) do
    {max(0, total_lines - 1), max(0, total_lines - 1)}
  end

  defp resolve_range({:absolute, start, finish}, _buf, _total_lines) do
    start_line = max(0, start - 1)
    end_line = max(0, finish - 1)
    {start_line, end_line}
  end
end
