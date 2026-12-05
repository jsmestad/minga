defmodule Minga.Test.Storyboard.Session do
  @moduledoc """
  Drives one headless editor through the BEAM for the storyboard factory.

  A session wraps `Minga.Test.EditorCase.start_editor/2` with a project in a private temporary directory, so every scenario starts from the same cold start: `minga .` in a project with no saved session, which lands on the project home with the project's search module as recent file 1. The project is a copy of the frozen fixture in `test/fixtures/storyboard/project/` (see `fixture_project/0`): a small Elixir and Go application with docs, tests and the long lines, nested blocks and UTF-8 text of a real working day. `press/2` takes the key notation from `docs/design/scenarios.toml` (see `Minga.Test.Storyboard.Keys`), `click/2` sends a semantic click, and `model/1` returns the committed semantic frame as a `Minga.Test.Storyboard.Model`.

  Call `start/1` from an ExUnit test process: the editor is started with `start_supervised`, so it stops with the test. Rendering is disabled by default because the model is built from editor state with the same builder the render pipeline uses; pass `rendering: :enabled` when a caller also needs rendered frames (#4036).
  """

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.Syntax
  alias Minga.Events.LogMessageEvent
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.Shell.Traditional.RejectWorkflow
  alias Minga.Test.EditorCase
  alias Minga.Test.FakeTaskSession
  alias Minga.Test.Storyboard.Keys
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.StubServer
  alias Minga.Test.TempDir
  alias MingaEditor.Agent.{Activity, UIState}
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.Tasks.Entry, as: TaskEntry
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaAgent.ToolApproval.{Public, Target}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Effects.ActMenuReviewDiff
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.MinibufferData
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.RenderCorrelation
  alias MingaEditor.State.Windows
  alias MingaEditor.RenderModel.UI.Builder, as: UIBuilder
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.StatusBar.Data, as: StatusBarData
  alias MingaEditor.UI.Picker.MatchEffect
  alias MingaEditor.UI.Prompt.NewTask

  @mod_ctrl MingaEditor.Input.mod_ctrl()

  @fixture_project Path.expand("../../fixtures/storyboard/project", __DIR__)

  # The file every scenario starts in, and where you last left it: inside a nested map in `parse_grep_line/1`,
  # so the editor opens on a scrolled viewport with three-digit gutter numbers, folds and deep breadcrumbs.
  @default_file "lib/ledger/search/project_search.ex"
  @default_cursor {293, 21}

  # The project home's recent files after the start file, most recent first.
  @recent_files [
    "lib/ledger/workspace/root.ex",
    "test/ledger/search/project_search_test.exs",
    "README.md"
  ]

  @type t :: %__MODULE__{
          ctx: EditorCase.editor_ctx(),
          child_id: reference(),
          children: [term()],
          root: Path.t(),
          file: Path.t(),
          peek_parent:
            {GenServer.server(), MingaAgent.SessionManager.foreground_identity()} | nil,
          home_window: pos_integer(),
          parser: GenServer.server(),
          staged: pid() | nil,
          path: [String.t()]
        }

  @enforce_keys [:ctx, :root, :file, :home_window, :child_id]
  defstruct [
    :ctx,
    :root,
    :file,
    :home_window,
    :child_id,
    :parser,
    :peek_parent,
    :staged,
    children: [],
    path: []
  ]

  @typedoc "A semantic click: a mouse press at a cell, or a GUI action the frontend would send."
  @type click ::
          {:mouse, non_neg_integer(), non_neg_integer()}
          | {:gui_action, term()}
          | {:subagent_started, String.t()}
          | {:tasks_row, String.t(), String.t()}

  @doc """
  Starts a headless editor at the factory's cold start.

  Options: `:file_name` (the start file, relative to the project root, default `#{@default_file}`), `:content` (replaces that file's text), `:cursor` (a 0-indexed `{line, byte_col}`: where the start file opens, as if you left it there), `:width` and `:height` (default 120 by 36), and `:rendering` (`:disabled` by default).

  Every project is a copy of the fixture project (`fixture_project/0`). Without `:file_name` and `:content`, the start file opens mid-file at `default_cursor/0`; otherwise it opens at `:cursor`, or on the first line when none is given.

  `:initial_file` starts with the fixture file already open, as when launching with a file argument. `:log_messages` delivers typed events on the editor's private registry before the first input.

  `:place` says where `minga` was started: `:project` (default, the project home), `:folder` (a directory without project markers) or `:outside` (no project; the home lists the project as a recent project). `:restored` (default false) gives the project a saved session that shows the file in a vertical split, so the start is `minga .` picking up where you left off.

  Every session runs the real tree-sitter parser, and `settle/1` returns only once an open file's highlights are applied, so parser-dependent keys (structural motions, text objects, folds) behave as in the app and every frame is highlighted. The parser is the suite's shared one (`shared_parser/0`) unless `:parser_manager` names another running `Minga.Parser.Pool` or `Minga.Parser.Worker`.

  `:minga` seeds a named background conversation and reports its status through normal editor events before the first key. Use `{:thinking, :in_file}` to make the fixture file the task's last edited file.

  `:conversation` starts a real Agent session before the first key. It takes `messages:`, `notices:`, `prompt:`, `turn:` (`:idle`, `:working`, `:stopped` or `:completed`), and `queue:` (follow-up messages queued while Minga works). Its held fixture provider finishes only when explicitly released. By default the fixture returns to the file before the first key, so `SPC a v` opens the seeded conversation. Set `open?: true` when the scenario begins inside that conversation.

  `:agent_provider_module` chooses a fixture provider without opening a conversation first, for flows that start their own task.

  `:review_edits` opens the fixture file and applies attributed edits before the keys or clicks that lead to a review scenario.
  `:save_review_edits?` saves those edits before input for scenarios that need the saved-file review path.

  `:review_neighbor` (`{relative_path, edits}`) tracks a second project file with its own attributed edits for a multi-file review journey.
  `:review_created` (`{relative_path, text, edit_source}`) writes a newly created project file through conditional mutation.
  `:review_keep` (`[{relative_path, task_id, source_line}]`) keeps already-attributed exact Review offers before opening the pane.

  `:review_task` binds the fixture's task identity and title. Its `:open?` option opens the review with the real leader keys and waits for the generated buffer before another key acts on it.

  `:diagnostics` publishes diagnostic records as `{relative_path, [diagnostic]}` pairs, for the start file and any other project file. `:hover_source` supplies an isolated language-server hover response for the same file. The scenario still drives the editor's real input and render paths.

  `:recovery_problem` supplies a config failure or language server exit to the private editor before input. The focused live checks exercise the external loader and server separately.

  `:file_picker_inventory` supplies a list of project-relative file paths before the first input. The scenario still opens, fetches and filters through the live editor.

  `:terminal_report` supplies terminal capability entries through the editor's frontend input route.

  `:options` applies scenario-specific config to a private options server before the editor starts.

  `:open` (default false) opens the start file with `1` and waits for its syntax before the first key, for key paths that need the parser's folds or text objects on their first key.

  The storyboard renderer (#4036) adds four more: `:root` (a fixed project directory, so the path the chrome shows is the same on every machine; the caller keeps it unique among concurrent sessions in one run, and the directory is written atomically and never deleted, so concurrent runs on one machine can share it), `:theme` (a built-in theme name such as `:astrodark`, set on a private options server before the editor starts), `:capabilities` (the `MingaEditor.Frontend.Capabilities` the frontend would report), and `:record_packets` (keep every packet for `packets/1`).

  A session that creates a reviewed file always gets a private project, even when the renderer supplies a fixed root.

  `:paste_draft?` is for text-grid checks only: paste the fixture composer's draft instead of sending one key per character.
  """
  @spec start(keyword()) :: t()
  def start(opts \\ []) do
    content = Keyword.get(opts, :content)
    file_name = Keyword.get(opts, :file_name, @default_file)
    cursor = Keyword.get_lazy(opts, :cursor, fn -> start_cursor(opts) end)
    verified_source? = get_in(opts, [:conversation, :verified_source?]) == true

    root =
      make_project(
        opts[:root],
        file_name,
        content,
        opts[:review_created] != nil or verified_source?
      )

    root =
      if verified_source? do
        # Use the same canonical private project as the real mutation owner on Darwin.
        {:ok, canonical_root} = Minga.Project.Root.canonical_path(root)
        canonical_root
      else
        root
      end

    file = Path.join(root, file_name)
    Enum.each(Keyword.get(opts, :empty_dirs, []), &File.mkdir_p!(Path.join(root, &1)))
    inventory = Keyword.get(opts, :file_picker_inventory)

    child_id = make_ref()
    parser = Keyword.get_lazy(opts, :parser_manager, &shared_parser!/0)

    place = Keyword.get(opts, :place, :project)
    initial_file? = Keyword.get(opts, :initial_file, false)

    {conversation_opts, conversation_children} =
      conversation_editor_opts(Keyword.get(opts, :conversation), root)

    editor_opts =
      [
        child_id: child_id,
        empty: not initial_file?,
        file_path: if(initial_file?, do: file),
        project_root: if(place == :outside, do: nil, else: root),
        home: home_opts(place, root, file_name),
        width: Keyword.get(opts, :width, 120),
        height: Keyword.get(opts, :height, 36),
        rendering: Keyword.get(opts, :rendering, :disabled),
        record_packets: Keyword.get(opts, :record_packets, false),
        parser_manager: parser
      ] ++
        restored_opts(Keyword.get(opts, :restored, false), root, file) ++
        Keyword.merge(conversation_opts, Keyword.take(opts, [:agent_task_clock]))

    {option_opts, option_children} = fixture_options(opts)

    {project_opts, project_children} =
      if verified_source? do
        isolated_project(root, Minga.Project.FileFind)
      else
        project_opts(
          Keyword.get(opts, :directory_workspace, false) or is_list(inventory),
          place,
          root
        )
      end

    ctx =
      EditorCase.start_editor(
        if(initial_file?, do: content || File.read!(file), else: ""),
        editor_opts ++
          Keyword.take(opts, [:capabilities, :agent_provider_module]) ++
          option_opts ++ project_opts
      )

    relay = start_relay(ctx, parser)
    restored? = Keyword.get(opts, :restored, false)
    staged = if restored?, do: nil, else: stage_cursor(ctx, file, cursor)

    # Outside a project nothing restores at start; the saved session waits for the project to be opened.
    await_restore!(ctx, place != :outside and restored?)
    settle_highlights(ctx, parser)

    if entries = Keyword.get(opts, :terminal_report) do
      report = MingaEditor.Frontend.TerminalReport.new(entries)
      send(ctx.editor, {:minga_input, {:terminal_report, report}})
      :sys.get_state(ctx.editor)
    end

    seed_tasks(ctx, Keyword.get(opts, :tasks, []))
    install_git_status(ctx, root, Keyword.get(opts, :git_status))

    peek_parent =
      start_conversation(
        ctx,
        parser,
        file,
        Keyword.get(opts, :conversation),
        Keyword.get(opts, :paste_draft?, false)
      )

    session = %__MODULE__{
      ctx: ctx,
      root: root,
      file: file,
      home_window: 0,
      child_id: child_id,
      parser: parser,
      peek_parent: peek_parent,
      staged: staged,
      children: [relay | option_children ++ project_children ++ conversation_children]
    }

    session =
      seed_review(session, Keyword.get(opts, :review_edits, []), opts[:save_review_edits?])

    session = seed_review_neighbor(session, Keyword.get(opts, :review_neighbor))
    session = seed_review_created(session, Keyword.get(opts, :review_created))
    session = seed_review_keep(session, Keyword.get(opts, :review_keep, []))
    session = %{session | home_window: home_window(ctx)}
    session = seed_review_task(session, Keyword.get(opts, :review_task))
    install_minga_status(ctx, file, Keyword.get(opts, :minga))

    session
    |> seed_diagnostics(Keyword.get(opts, :diagnostics, []))
    |> seed_hover_source(Keyword.get(opts, :hover_source))
    |> seed_recovery_problem(Keyword.get(opts, :recovery_problem))
    |> seed_file_picker(project_opts[:project_server], inventory)
    |> seed_log_messages(Keyword.get(opts, :log_messages, []))
    |> open_start_file(Keyword.get(opts, :open, false))
  end

  @spec home_window(EditorCase.editor_ctx()) :: MingaEditor.Window.id()
  defp home_window(ctx) do
    state = EditorCase.editor_state(ctx)

    case Windows.active_struct(state.workspace.windows) do
      %{content: {:agent_chat, _id}, launched_from: launcher} when is_integer(launcher) ->
        launcher

      %{id: window} ->
        window
    end
  end

  @spec seed_log_messages(t(), [LogMessageEvent.t()]) :: t()
  defp seed_log_messages(session, []), do: session

  defp seed_log_messages(%__MODULE__{ctx: ctx} = session, events) do
    Enum.each(events, fn %LogMessageEvent{} = event ->
      :ok = Minga.Events.broadcast(:log_message, event, ctx.events_registry)
    end)

    _ = EditorCase.editor_state(ctx)
    session
  end

  @spec seed_recovery_problem(t(), :config | :lsp | nil) :: t()
  defp seed_recovery_problem(session, nil), do: session

  defp seed_recovery_problem(%__MODULE__{ctx: %{editor: editor}, root: root} = session, :config) do
    path = Path.join(root, "config.exs")
    atomic_write!(path, "use Minga.Config\n\n)\n")
    failure = Minga.Config.LoadFailure.new(path, "Unexpected closing parenthesis", 3)

    :sys.replace_state(editor, fn state ->
      MingaEditor.Handlers.Notifications.report_config_load(state, failure)
    end)

    session
  end

  defp seed_recovery_problem(%__MODULE__{ctx: %{editor: editor}, root: root} = session, :lsp) do
    event = %Minga.Events.LspStatusEvent{
      name: :expert,
      status: :crashed,
      uri: "file://" <> root,
      failure: {:server_exited, 1}
    }

    send(editor, {:minga_event, :lsp_status_changed, event})
    session
  end

  @spec open_start_file(t(), boolean()) :: t()
  defp open_start_file(session, false), do: session

  defp open_start_file(session, true),
    do: if(file_open?(session), do: settle(session), else: open_file(session))

  @spec seed_diagnostics(t(), [{Path.t(), [Minga.Diagnostics.Diagnostic.t()]}]) :: t()
  defp seed_diagnostics(session, []), do: session

  defp seed_diagnostics(session, diagnostics) do
    session = if file_open?(session), do: session, else: open_file(session)

    for {relative, records} <- diagnostics do
      uri = Minga.LSP.SyncServer.path_to_uri(Path.join(session.root, relative))
      Minga.Diagnostics.publish(:storyboard_diagnostics, uri, records)

      ExUnit.Callbacks.on_exit({:storyboard_diagnostics, uri}, fn ->
        Minga.Diagnostics.clear(:storyboard_diagnostics, uri)
      end)
    end

    session
  end

  @doc """
  The 0-indexed `{line, byte_col}` where `needle` starts on `line` of a fixture file.

  Raises unless `needle` appears exactly once on that line, so a scenario cannot silently point at other code.
  """
  @spec fixture_position(Path.t(), non_neg_integer(), String.t()) ::
          Minga.Buffer.Document.position()
  def fixture_position(relative, line, needle) do
    text =
      @fixture_project
      |> Path.join(relative)
      |> File.read!()
      |> String.split("\n")
      |> Enum.at(line, "")

    case :binary.matches(text, needle) do
      [{col, _length}] ->
        {line, col}

      matches ->
        raise ArgumentError,
              "expected #{inspect(needle)} once on line #{line} of #{relative}, found #{length(matches)}"
    end
  end

  @doc "An attributed edit that replaces `old` on `line` of a fixture file with `new` (see `fixture_position/3`)."
  @spec fixture_edit(Path.t(), non_neg_integer(), String.t(), String.t(), EditSource.t()) ::
          review_edit()
  def fixture_edit(relative, line, old, new, source),
    do: {fixture_position(relative, line, old), byte_size(old), new, source}

  @doc "The frozen fixture project every session copies into its root."
  @spec fixture_project() :: Path.t()
  def fixture_project, do: @fixture_project

  @doc "The start file, relative to the project root."
  @spec default_file() :: Path.t()
  def default_file, do: @default_file

  @doc "Where the default start file opens: a 0-indexed `{line, byte_col}`."
  @spec default_cursor() :: Minga.Buffer.Document.position()
  def default_cursor, do: @default_cursor

  @spec start_cursor(keyword()) :: Minga.Buffer.Document.position() | nil
  defp start_cursor(opts) do
    if Keyword.has_key?(opts, :file_name) or Keyword.has_key?(opts, :content),
      do: nil,
      else: @default_cursor
  end

  # Minga opens a file at its buffer's cursor. Acquiring the start file's buffer the way the editor does, with the
  # cursor where you left it, makes the first open land mid-file. Returns the buffer so `stop/1` can stop it.
  @spec stage_cursor(EditorCase.editor_ctx(), Path.t(), Minga.Buffer.Document.position() | nil) ::
          pid() | nil
  defp stage_cursor(_ctx, _file, nil), do: nil

  defp stage_cursor(ctx, file, cursor) do
    options_server = EditorCase.editor_state(ctx).interaction.options_server

    {:ok, buffer} =
      MingaEditor.Commands.start_buffer(file, options_server,
        allow_missing: true,
        events_registry: ctx.events_registry
      )

    :ok = Buffer.move_to(buffer, cursor)
    ExUnit.Callbacks.on_exit(fn -> unlink_and_stop(buffer) end)
    buffer
  end

  @spec seed_hover_source(t(), keyword() | nil) :: t()
  defp seed_hover_source(session, nil), do: session

  defp seed_hover_source(session, markdown: markdown) do
    session = if file_open?(session), do: session, else: open_file(session)
    buffer = EditorCase.active_window_buffer(session.ctx)
    reply = %{"contents" => %{"kind" => "markdown", "value" => markdown}}
    child = {:storyboard_hover_provider, make_ref()}

    client =
      ExUnit.Callbacks.start_supervised!({Task, fn -> reply_to_hover(reply) end}, id: child)

    Minga.LSP.SyncServer.put_clients(buffer, [client])
    ExUnit.Callbacks.on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)
    %{session | children: [child | session.children]}
  end

  @spec reply_to_hover(map()) :: no_return()
  defp reply_to_hover(reply) do
    receive do
      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)

      {:"$gen_cast", {:async_request, "textDocument/hover", _params, caller, ref}} ->
        send(caller, {:lsp_response, ref, {:ok, reply}})

      _notification ->
        :ok
    end

    reply_to_hover(reply)
  end

  @typedoc "An attributed edit: replace `length` bytes at a `{line, byte_col}` position with the text."
  @type review_edit ::
          {Minga.Buffer.Document.position(), non_neg_integer(), binary(), EditSource.t()}

  @typedoc "The `:conversation` start option."
  @type conversation :: [
          messages: [MingaAgent.Message.t()],
          notices: [{String.t(), :info | :warning | :error}],
          prompt: String.t(),
          turn: :idle | :working | :stopped | :completed,
          queue: [String.t()],
          draft: String.t(),
          peek?: boolean(),
          verified_source?: boolean(),
          open?: boolean(),
          review_edits: (String.t() -> [review_edit()]) | nil
        ]

  @spec conversation_editor_opts(conversation() | nil, Path.t()) :: {keyword(), [term()]}
  defp conversation_editor_opts(nil, _root), do: {[], []}

  defp conversation_editor_opts(conversation, root) do
    cond do
      conversation[:peek?] ->
        native_conversation_fixture(root, Minga.Test.Storyboard.SubagentPeekProvider)

      conversation[:verified_source?] ->
        native_conversation_fixture(root, Minga.Test.Storyboard.TranscriptSourceProvider)

      true ->
        {[
           agent_provider_module: Minga.Test.SessionSlowMockProvider,
           agent_arrival_budget_ms: 4_000
         ], []}
    end
  end

  @spec native_conversation_fixture(Path.t(), module()) :: {keyword(), [term()]}
  defp native_conversation_fixture(root, provider) do
    # The real Native route waits for the packaged catalog even with a fixture resolver. Complete that prerequisite before timing the conversation's startup.
    {:ok, :ready} = MingaAgent.ModelCatalog.load()

    :ok = provider.prepare_files(root)
    suffix = System.unique_integer([:positive])
    sessions_id = make_ref()
    manager_id = make_ref()
    artifacts_id = make_ref()

    artifact_root =
      Path.join(System.tmp_dir!(), "minga-storyboard-peek-artifacts-#{System.pid()}-#{suffix}")

    ExUnit.Callbacks.on_exit(artifacts_id, fn -> File.rm_rf!(artifact_root) end)

    artifact_opts = [
      name: nil,
      root: artifact_root,
      quota: :"storyboard_peek_quota_#{suffix}",
      registry: :"storyboard_peek_artifact_registry_#{suffix}",
      store_supervisor: :"storyboard_peek_artifact_stores_#{suffix}"
    ]

    ExUnit.Callbacks.start_supervised!(
      Supervisor.child_spec({MingaAgent.ArtifactSupervisor, artifact_opts}, id: artifacts_id)
    )

    {:ok, artifact_runtime} = MingaAgent.ArtifactSupervisor.runtime(artifact_opts)

    sessions =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec(
          {DynamicSupervisor,
           name: :"storyboard_peek_sessions_#{suffix}", strategy: :one_for_one},
          id: sessions_id
        )
      )

    manager =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec(
          {MingaAgent.SessionManager,
           name: :"storyboard_peek_manager_#{suffix}",
           session_supervisor: sessions,
           artifact_runtime: artifact_runtime,
           foreground_provider_opts: provider.opts()},
          id: manager_id
        )
      )

    {
      [
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: provider.opts(),
        agent_session_manager: manager,
        agent_arrival_budget_ms: 4_000,
        agent_task_clock: provider.task_clock()
      ],
      [manager_id, sessions_id, artifacts_id]
    }
  end

  # Opens the conversation once to start its session, fills it through the
  # Session API, then closes it so the scenario's own keys open it again.
  @spec start_conversation(
          EditorCase.editor_ctx(),
          GenServer.server() | nil,
          Path.t(),
          conversation() | nil,
          boolean()
        ) :: {GenServer.server(), MingaAgent.SessionManager.foreground_identity()} | nil
  defp start_conversation(_ctx, _parser, _file, nil, _paste_draft?), do: nil

  defp start_conversation(ctx, parser, file, conversation, paste_draft?) do
    conversation =
      Keyword.validate!(conversation,
        messages: [],
        notices: [],
        prompt: nil,
        turn: :idle,
        queue: [],
        draft: "",
        peek?: false,
        verified_source?: false,
        open?: false,
        review_edits: nil
      )

    EditorCase.send_keys_sync(ctx, "1")

    EditorCase.wait_until(
      ctx,
      fn state ->
        case state.workspace.buffers.active do
          buffer when is_pid(buffer) -> Minga.Buffer.file_path(buffer) == file
          nil -> false
        end
      end,
      message: "expected home shortcut 1 to open the conversation fixture file #{file}"
    )

    await_highlights!(ctx, parser)
    EditorCase.send_keys_sync(ctx, "<SPC>av")
    session = await_conversation_session!(ctx)

    if conversation[:messages] != [] do
      :ok = MingaAgent.Session.seed_messages(session, conversation[:messages])
      await_transcript!(ctx, session)
    end

    # Notices follow the seeded messages, the way Minga adds them to a conversation.
    for {text, level} <- conversation[:notices],
        do: MingaAgent.Session.add_system_message(session, text, level)

    peek_parent =
      cond do
        conversation[:peek?] ->
          run_peek_turn(ctx, session, conversation)

        conversation[:verified_source?] ->
          run_verified_source_turn(ctx, session, conversation)
          nil

        true ->
          run_turn(ctx, session, conversation)
          nil
      end

    await_transcript!(ctx, session)
    seed_conversation_review(ctx, file, session, conversation[:review_edits])

    if conversation[:open?] do
      await_queue_contents!(ctx, conversation[:queue])
      seed_conversation_draft(ctx, conversation[:draft], paste_draft?)
    else
      EditorCase.send_keys_sync(ctx, "<Esc><Esc>q")

      EditorCase.wait_until(
        ctx,
        fn state ->
          is_nil(Windows.find_conversation(state.workspace.windows, state.last_conversation))
        end,
        max_attempts: 500,
        message: "expected the storyboard conversation's split to close before the first key"
      )
    end

    peek_parent
  end

  @spec seed_conversation_draft(EditorCase.editor_ctx(), String.t(), boolean()) :: :ok
  defp seed_conversation_draft(_ctx, "", _paste_draft?), do: :ok
  defp seed_conversation_draft(ctx, draft, true), do: send_paste(ctx, draft)

  defp seed_conversation_draft(ctx, draft, false) do
    EditorCase.send_keys_sync(ctx, draft)
    :ok
  end

  @spec seed_conversation_review(
          EditorCase.editor_ctx(),
          Path.t(),
          pid(),
          (String.t() -> [review_edit()]) | nil
        ) :: :ok
  defp seed_conversation_review(_ctx, _file, _session, nil), do: :ok

  defp seed_conversation_review(ctx, file, session, edits) do
    state =
      EditorCase.wait_until(ctx, fn state ->
        match?(
          %ConnectionSnapshot{target: %ConnectionTarget{session: ^session, session_id: id}}
          when is_binary(id),
          state.workspace.agent_ui.connection
        )
      end)

    id = UIState.task_id(state.workspace.agent_ui)
    {_, %{launched_from: launching}} = Windows.find_conversation(state.workspace.windows, id)
    %{content: {:buffer, buffer}} = Map.fetch!(state.workspace.windows.map, launching)
    ^file = Buffer.file_path(buffer)

    apply_review_edits(buffer, edits.(id))
  end

  @spec await_queue_contents!(EditorCase.editor_ctx(), [String.t()]) :: :ok
  defp await_queue_contents!(_ctx, []), do: :ok

  defp await_queue_contents!(ctx, expected) do
    EditorCase.wait_until(
      ctx,
      fn state ->
        case state.workspace.agent_ui.queue.contents do
          %{pending: pending} -> Enum.map(pending, & &1.preview) == expected
          _loading -> false
        end
      end,
      max_attempts: 500,
      message: "expected the open conversation to display its seeded queue"
    )

    :ok
  end

  @spec project_opts(boolean(), atom(), Path.t()) :: {keyword(), [term()]}
  defp project_opts(true, _place, root), do: isolated_project(root, Minga.Project.SlowFileFind)
  defp project_opts(false, :outside, _root), do: isolated_project(nil, Minga.Project.FileFind)
  defp project_opts(false, _place, _root), do: {[], []}

  @spec isolated_project(Path.t() | nil, module()) :: {keyword(), [term()]}
  defp isolated_project(root, file_find_module) do
    id = make_ref()
    name = :"storyboard_project_#{System.unique_integer([:positive])}"

    project =
      ExUnit.Callbacks.start_supervised!(
        {Minga.Project,
         name: name,
         subscribe: false,
         command_frecency: %{},
         startup_directory: root,
         file_find_module: file_find_module},
        id: id
      )

    {[project_server: project], [id]}
  end

  @spec seed_file_picker(t(), pid() | nil, [String.t()] | nil) :: t()
  defp seed_file_picker(session, _project, nil), do: session

  defp seed_file_picker(%__MODULE__{ctx: ctx, root: root} = session, project, paths) do
    Enum.each(paths, fn path -> atomic_write!(Path.join(root, path), path <> "\n") end)
    %{rebuild_pid: worker} = :sys.get_state(project)
    :ok = Minga.Project.SlowFileFind.complete(worker, {:ok, paths})

    EditorCase.wait_until(
      ctx,
      fn _state ->
        match?(
          %Minga.Project.WorkspaceSnapshot{rebuilding?: false},
          Minga.Project.snapshot(project)
        )
      end,
      message: "expected the file-list fixture inventory to be installed"
    )

    session
  end

  @doc """
  Waits until an open file's highlights are applied, after a key path opened one (`1` on the home).

  Returns at once when no file is open. `Minga.Test.Storyboard.Registry.drive/2` calls it after every reach. A session that renders also waits for the frame that shows the reached state, so the committed viewport `model/1` observes is the one the keys produced.
  """
  @spec settle(t()) :: t()
  def settle(%__MODULE__{ctx: ctx, parser: parser} = session) do
    settle_highlights(ctx, parser)
    if rendering?(ctx), do: await_rendered!(ctx)
    session
  end

  @spec rendering?(EditorCase.editor_ctx()) :: boolean()
  defp rendering?(%{rendering: :disabled}), do: false
  defp rendering?(_ctx), do: true

  @doc "Opens the project's file from the home with `1`, the way `edit.plain` is reached, and waits for its highlights."
  @spec open_file(t()) :: t()
  def open_file(%__MODULE__{} = session), do: session |> press("1") |> settle()

  @spec seed_review(t(), [review_edit()], boolean() | nil) :: t()
  defp seed_review(session, [], _save?), do: session

  defp seed_review(session, edits, save?) do
    session = open_file(session)
    buffer = EditorCase.active_buffer(session.ctx)
    Enum.each(edits, &apply_drawn_edit(session.ctx, buffer, &1))
    if save?, do: :ok = Buffer.save(buffer)
    settle(session)
  end

  # Each edit moves the file's cursor, and the view follows the cursor only when a frame draws it, so where the view
  # stops depends on which cursor positions were drawn. An agent's edits arrive one at a time and each is drawn.
  # Without waiting for that frame, a render that happened to land between two edits moved the view in some runs only.
  # A session that never renders computes no view until it is read, so it sees only the last cursor.
  @spec apply_drawn_edit(EditorCase.editor_ctx(), pid(), review_edit()) :: :ok
  defp apply_drawn_edit(ctx, buffer, edit) do
    :ok = apply_review_edits(buffer, [edit])

    if rendering?(ctx) do
      version = Buffer.version(buffer)

      EditorCase.wait_until(ctx, &drawn?(&1, buffer, version),
        message: "expected the editor to draw the file after each review edit"
      )
    end

    :ok
  end

  @spec drawn?(MingaEditor.State.t(), pid(), non_neg_integer()) :: boolean()
  defp drawn?(state, buffer, version) do
    match?(
      %MingaEditor.Window{content: {:buffer, ^buffer}, render_cache: %{buffer_version: drawn}}
      when drawn >= version,
      MingaEditor.State.Windows.active_struct(state.workspace.windows)
    )
  end

  @spec seed_review_neighbor(t(), nil | {Path.t(), [review_edit()]}) :: t()
  defp seed_review_neighbor(session, nil), do: session

  defp seed_review_neighbor(%__MODULE__{ctx: ctx, root: root} = session, {relative, edits}) do
    path = Path.join(root, relative)

    buffer =
      ExUnit.Callbacks.start_supervised!(
        {Buffer, file_path: path, events_registry: ctx.events_registry},
        id: make_ref()
      )

    apply_review_edits(buffer, edits)

    retain_review_fixture(ctx, buffer)

    session
  end

  @spec seed_review_created(t(), nil | {Path.t(), String.t(), EditSource.t()}) :: t()
  defp seed_review_created(session, nil), do: session

  defp seed_review_created(%__MODULE__{ctx: ctx, root: root} = session, {relative, text, source}) do
    path = Path.join(root, relative)

    buffer =
      ExUnit.Callbacks.start_supervised!(
        {Buffer, file_path: path, allow_missing: true, events_registry: ctx.events_registry},
        id: make_ref()
      )

    {:ok, _receipt} =
      Buffer.conditional_mutate(buffer, :absent, {:create, text}, {:buffer, path}, source)

    retain_review_fixture(ctx, buffer)
    session
  end

  @spec seed_review_keep(t(), [{Path.t(), String.t(), non_neg_integer()}]) :: t()
  defp seed_review_keep(%__MODULE__{ctx: ctx, root: root} = session, keeps) do
    for {relative, task, line} <- keeps do
      path = Path.join(root, relative)
      state = EditorCase.editor_state(ctx)
      buffer = Enum.find(state.workspace.buffers.list, &(Buffer.file_path(&1) == path))
      {entries, _, _} = Buffer.task_review_entries(buffer, task)

      {_, offer, _, _} =
        Enum.find(entries, fn {_, _, ranges, _} ->
          Enum.any?(ranges, fn {{first, _}, _} -> first == line end)
        end)

      :ok = Buffer.decide_review(buffer, offer, :keep)
    end

    session
  end

  @spec retain_review_fixture(EditorCase.editor_ctx(), Buffer.t()) :: MingaEditor.State.t()
  defp retain_review_fixture(ctx, buffer) do
    :sys.replace_state(ctx.editor, fn state ->
      buffers = MingaEditor.State.Buffers.add_background(state.workspace.buffers, buffer)
      %{state | workspace: MingaEditor.Session.State.set_buffers(state.workspace, buffers)}
    end)
  end

  @spec apply_review_edits(pid(), [review_edit()]) :: :ok
  defp apply_review_edits(buffer, edits) do
    Enum.each(edits, fn {position, length, text, source} ->
      {:ok, _version} =
        BufferProcess.replace_byte_range_if_version(
          buffer,
          Buffer.version(buffer),
          position,
          length,
          text,
          source
        )
    end)
  end

  @spec seed_review_task(t(), keyword() | nil) :: t()
  defp seed_review_task(session, nil), do: session

  defp seed_review_task(%__MODULE__{ctx: ctx} = session, options) do
    session = if EditorCase.active_window_buffer(ctx), do: session, else: open_file(session)
    session = %{session | home_window: window_id(session)}
    task = Keyword.fetch!(options, :id)
    title = Keyword.fetch!(options, :title)
    pid = start_fixture_session()
    connection = fixture_connection(pid, task)
    :sys.replace_state(pid, &Map.put(&1, :connection, connection))

    :sys.replace_state(ctx.editor, fn state ->
      ui = UIState.project_connection(state.workspace.agent_ui, connection)

      state =
        state
        |> Conversations.open(Conversation.new(task, ui) |> Conversation.attach(pid))
        |> TaskWorkflow.follow(pid, session_id: task, title: title)
        |> TaskWorkflow.observe(pid, {:connection_changed, connection})
        |> Workflow.install_agent_ui(ui)

      if options[:completed?] do
        state
        |> TaskWorkflow.observe(pid, {:status_changed, :thinking})
        |> TaskWorkflow.observe(pid, {:status_changed, :idle})
      else
        state
      end
    end)

    if Keyword.get(options, :open?, false) do
      session = press(session, "SPC a r")

      EditorCase.wait_until(ctx, &(TaskReviewWorkflow.focused(&1) != nil),
        message: "expected the task review split to open"
      )

      session
    else
      session
    end
  end

  @spec fixture_connection(pid(), String.t()) :: ConnectionSnapshot.t()
  defp fixture_connection(pid, id) do
    %ConnectionSnapshot{
      target: ConnectionTarget.new(pid, id, nil, make_ref()),
      credential_readiness: :configured,
      model_selection: nil,
      provider_phase: :running,
      operation: :idle,
      problem: nil
    }
  end

  @spec start_fixture_session() :: pid()
  defp start_fixture_session do
    ExUnit.Callbacks.start_supervised!({StubServer, []}, id: make_ref())
  end

  # The project home's reads are fixed so every machine shows the same home: the start file is recent file 1.
  @spec home_opts(:project | :folder | :outside, Path.t(), String.t()) :: keyword()
  defp home_opts(:project, _root, file_name),
    do: [
      place: :project,
      recents: [file_name | @recent_files -- [file_name]],
      git: nil,
      projects: []
    ]

  defp home_opts(:folder, _root, _file_name),
    do: [place: :folder, recents: [], git: nil, projects: []]

  defp home_opts(:outside, root, _file_name),
    do: [place: :outside, recents: [], git: nil, projects: [root]]

  # A saved session for the project: the file in a vertical split, with its cursor where the default start leaves it.
  @spec restored_opts(boolean(), Path.t(), Path.t()) :: keyword()
  defp restored_opts(false, _root, _file), do: []

  defp restored_opts(true, root, file) do
    sessions = Path.join(root, ".storyboard-sessions-#{System.unique_integer([:positive])}")
    {line, col} = @default_cursor
    pane = %Minga.Session.Pane{file: file, cursor_line: line, cursor_col: col}

    snapshot = %Minga.Session.Snapshot{
      version: Minga.Session.Snapshot.current_version(),
      project_root: root,
      buffers: [%Minga.Session.BufferEntry{file: file, cursor_line: line, cursor_col: col}],
      active_file: file,
      layout: {:split, :vertical, {:pane, pane}, {:pane, %{pane | cursor_line: 0}}, 0},
      active_pane: 0
    }

    :ok = Minga.Session.save(snapshot, session_dir: sessions, project_root: root)
    [session_dir: sessions]
  end

  @spec await_restore!(EditorCase.editor_ctx(), boolean()) :: :ok
  defp await_restore!(_ctx, false), do: :ok

  defp await_restore!(ctx, true) do
    EditorCase.wait_until(ctx, &match?([_ | _], &1.workspace.buffers.list),
      max_attempts: 200,
      message: "the storyboard session was not restored"
    )

    :ok
  end

  # The Editor names the task and fills its transcript when it hears the Session's
  # messages changed; wait for that, so every theme's frame starts from the same state.
  @spec await_transcript!(EditorCase.editor_ctx(), pid()) :: map()
  defp await_transcript!(ctx, session) do
    expected = length(MingaAgent.Session.messages(session))

    EditorCase.wait_until(
      ctx,
      fn state ->
        MingaEditor.Agent.UIState.TranscriptProjection.source_count(
          state.workspace.agent_ui.panel.transcript
        ) == expected
      end,
      max_attempts: 500,
      message: "expected the Editor to hold the storyboard conversation's transcript"
    )
  end

  # The local inference route leaves the other three children working. Observe the real handback before checking its editor projection, so a slow reader does not spend the UI wait budget on provider work.
  @spec run_peek_turn(EditorCase.editor_ctx(), pid(), conversation()) ::
          {GenServer.server(), MingaAgent.SessionManager.foreground_identity()}
  defp run_peek_turn(ctx, parent, conversation) do
    :ok = MingaAgent.Session.subscribe(parent)

    try do
      run_turn(ctx, parent, conversation)
      key = await_peek_report!(parent)
      await_peek_fanout!(ctx, parent, key)
    after
      :ok = MingaAgent.Session.unsubscribe(parent)
    end
  end

  @spec await_peek_report!(pid()) :: MingaAgent.Tool.Invocation.key()
  defp await_peek_report!(parent) do
    receive do
      {:agent_event, ^parent,
       {:tool_ended,
        %MingaAgent.Event.ToolEnd{name: "subagent", outcome: :complete, invocation_key: key}}}
      when key != nil ->
        key

      {:agent_event, ^parent, {:tool_ended, %MingaAgent.Event.ToolEnd{name: "subagent"} = event}} ->
        raise ExUnit.AssertionError, message: "Fixture subagent failed: #{inspect(event)}"
    after
      15_000 ->
        raise ExUnit.AssertionError,
          message: "No subagent reported: #{inspect(MingaAgent.Session.messages(parent))}"
    end
  end

  @spec await_peek_fanout!(EditorCase.editor_ctx(), pid(), MingaAgent.Tool.Invocation.key()) ::
          {GenServer.server(), MingaAgent.SessionManager.foreground_identity()}
  defp await_peek_fanout!(ctx, parent, key) do
    id = MingaAgent.Session.session_id(parent)
    token = MingaEditor.Agent.Tasks.Subagent.action_token({id, key})
    manager = EditorCase.editor_state(ctx).agent_connection.session_manager

    ExUnit.Callbacks.on_exit({__MODULE__, id}, fn ->
      if Process.alive?(manager), do: MingaAgent.SessionManager.stop_session(manager, id)
    end)

    EditorCase.wait_until(
      ctx,
      fn state ->
        case MingaEditor.RenderModel.UI.SubagentPeekBuilder.capture(state) do
          {%{steps: [{_entry, ^token, _, "1 of 4 reports in"}, _, _, _]}, nil} ->
            true

          _not_ready ->
            false
        end
      end,
      max_attempts: 500,
      message: "expected the fixture's four Started rows and the exact committed first report"
    )

    {manager, {id, key}}
  rescue
    error in ExUnit.AssertionError ->
      snapshot = MingaAgent.Session.editor_snapshot(parent)
      messages = MingaAgent.Session.messages(parent)
      state = EditorCase.editor_state(ctx)
      projection = MingaEditor.RenderModel.UI.SubagentPeekBuilder.capture(state)

      reraise %{
                error
                | message:
                    "#{error.message}\nParent status: #{inspect(snapshot.status)}\n" <>
                      "Peek offers: #{inspect(projection)}\nLast messages: #{inspect(Enum.take(messages, -8))}"
              },
              __STACKTRACE__
  end

  @spec run_verified_source_turn(EditorCase.editor_ctx(), pid(), conversation()) :: :ok
  defp run_verified_source_turn(ctx, session, conversation) do
    :ok = MingaAgent.Session.send_prompt(session, conversation[:prompt])

    EditorCase.wait_until(
      ctx,
      fn _state ->
        match?(%{pending_approval: %{target: _}}, MingaAgent.Session.editor_snapshot(session))
      end,
      max_attempts: 500,
      message: "expected the real conditional edit's approval request"
    )

    %{pending_approval: %{target: target}} = MingaAgent.Session.editor_snapshot(session)
    :ok = MingaAgent.Session.respond_to_approval(session, target, :approve)

    EditorCase.wait_until(
      ctx,
      fn state ->
        agent_status(state) == :idle and
          Enum.any?(MingaAgent.Session.messages(session), fn
            {:tool_call, %MingaAgent.ToolCall{source: source}} when not is_nil(source) -> true
            _other -> false
          end)
      end,
      max_attempts: 500,
      message: "expected the real completed edit to retain its verified source"
    )

    :ok
  rescue
    error in ExUnit.AssertionError ->
      snapshot = MingaAgent.Session.editor_snapshot(session)
      messages = MingaAgent.Session.messages(session)

      reraise %{
                error
                | message:
                    "#{error.message}\nSession status: #{inspect(snapshot.status)}\n" <>
                      "Last messages: #{inspect(Enum.take(messages, -8))}"
              },
              __STACKTRACE__
  end

  @spec run_turn(EditorCase.editor_ctx(), pid(), conversation()) :: :ok
  defp run_turn(ctx, session, conversation) do
    case conversation[:turn] do
      :idle ->
        :ok

      turn when turn in [:working, :stopped, :completed] ->
        :ok = MingaAgent.Session.send_prompt(session, conversation[:prompt] || "Keep going")
        await_working!(ctx)

        for text <- conversation[:queue] do
          {:queued, :follow_up} = MingaAgent.Session.queue_follow_up(session, text)
        end

        case turn do
          :working -> :ok
          :stopped -> stop_turn!(ctx, session)
          :completed -> finish_turn!(ctx, session)
        end
    end
  end

  @spec finish_turn!(EditorCase.editor_ctx(), pid()) :: :ok
  defp finish_turn!(ctx, session) do
    :ok = Minga.Test.SessionSlowMockProvider.proceed(MingaAgent.Session.get_provider(session))

    EditorCase.wait_until(ctx, &(agent_status(&1) == :idle),
      max_attempts: 500,
      message: "expected the storyboard conversation to finish its turn"
    )

    :ok
  end

  @spec stop_turn!(EditorCase.editor_ctx(), pid()) :: :ok
  defp stop_turn!(ctx, session) do
    %{stop_target: {_, _} = target} = MingaAgent.Session.editor_snapshot(session)
    :ok = MingaAgent.Session.stop_turn(session, target)

    EditorCase.wait_until(ctx, &(agent_status(&1) == :stopped),
      max_attempts: 500,
      message: "expected the storyboard conversation to stop"
    )

    :ok
  end

  @spec await_working!(EditorCase.editor_ctx()) :: map()
  defp await_working!(ctx) do
    EditorCase.wait_until(ctx, &(agent_status(&1) in [:thinking, :tool_executing]),
      max_attempts: 500,
      message: "expected the storyboard conversation to be working"
    )
  end

  @spec await_conversation_session!(EditorCase.editor_ctx()) :: pid()
  defp await_conversation_session!(ctx) do
    state =
      EditorCase.wait_until(
        ctx,
        fn state ->
          session = MingaEditor.State.Conversations.session(state)

          is_pid(session) and
            match?(
              %{connection: %{provider_phase: :running, target: %{session: ^session}}},
              state.workspace.agent_ui
            )
        end,
        max_attempts: 500,
        interval_ms: 20,
        message: "expected SPC a v to start the storyboard conversation's session"
      )

    MingaEditor.State.Conversations.session(state)
  end

  @spec agent_status(map()) :: atom()
  defp agent_status(state),
    do: MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state).runtime.status

  @spec install_minga_status(
          EditorCase.editor_ctx(),
          String.t(),
          Minga.Design.Tokens.agent_status()
          | {Minga.Design.Tokens.agent_status(), :in_file}
          | nil
        ) :: :ok
  defp install_minga_status(_ctx, _file, nil), do: :ok

  defp install_minga_status(%{editor: editor} = ctx, file, minga) do
    {status, changed_file} =
      case minga do
        {status, :in_file} -> {status, file}
        status -> {status, nil}
      end

    connection =
      case EditorCase.editor_state(ctx).workspace.agent_ui.connection do
        %ConnectionSnapshot{} = connection ->
          connection

        nil ->
          pid = start_fixture_session()
          fixture_connection(pid, FakeTaskSession.approval(pid).target.session_id)
      end

    %ConnectionTarget{session: pid, session_id: id} = connection.target
    {raw_status, display_status, pending} = fixture_status(status, pid, id)

    :sys.replace_state(pid, fn snapshot ->
      Map.merge(snapshot, %{
        connection: connection,
        status: raw_status,
        display_status: display_status,
        pending_approval: pending
      })
    end)

    :sys.replace_state(editor, fn state ->
      ui = UIState.project_connection(state.workspace.agent_ui, connection)
      ui = record_fixture_file(ui, id, changed_file)

      state
      |> Conversations.open(Conversation.new(id, ui) |> Conversation.attach(pid))
      |> Conversations.remember(id)
      |> TaskWorkflow.follow(pid, session_id: id)
      |> Workflow.install_agent_ui(ui)
    end)

    send(editor, {:agent_event, pid, {:status_changed, raw_status}})
    if pending, do: send(editor, {:agent_event, pid, {:approval_pending, pending}})
    send(editor, {:agent_event, pid, {:display_status_changed, display_status}})

    _ = EditorCase.editor_state(ctx)
    :ok
  end

  @spec record_fixture_file(UIState.t(), String.t(), String.t() | nil) :: UIState.t()
  defp record_fixture_file(ui, _id, nil), do: ui

  defp record_fixture_file(ui, id, file) do
    activity =
      Activity.record_file(
        ui.activity,
        Activity.task_author(id),
        file,
        Buffer.file_identity(file)
      )

    UIState.replace_activity(ui, activity)
  end

  @spec fixture_status(atom(), pid(), String.t()) :: {atom(), atom(), Public.t() | nil}
  defp fixture_status(status, pid, id) when status in [:approval_waiting, :needs_you] do
    %Public{target: target, name: name, args: args, preview: preview} =
      FakeTaskSession.approval(pid)

    target = Target.new(id, target.request_id, target.tool_call_id)
    {:tool_executing, :approval_waiting, Public.new(target, name, args, preview)}
  end

  defp fixture_status(status, _pid, _id), do: {status, status, nil}

  # Git Status comes from an extension (GitExtended), so a scenario installs the core panel with the repository facts it needs.
  @spec install_git_status(EditorCase.editor_ctx(), Path.t(), map() | nil) :: :ok
  defp install_git_status(_ctx, _root, nil), do: :ok

  defp install_git_status(%{editor: editor}, root, facts) do
    panel =
      MingaEditor.GitStatus.Panel.new(Map.merge(%{git_root: root, entry_base_path: root}, facts))

    :sys.replace_state(editor, fn state ->
      state
      |> SidebarWorkflow.replace_git_status(panel)
      |> SidebarWorkflow.handle_git_status_action("activate", :builtin)
      |> MingaEditor.Renderer.render()
    end)

    :ok
  end

  # Fake agent sessions for scenarios that show Minga's tasks (`Minga.Test.FakeTaskSession`), oldest first.
  @spec seed_tasks(EditorCase.editor_ctx(), [{String.t(), Minga.Test.FakeTaskSession.seed()}]) ::
          :ok
  defp seed_tasks(_ctx, []), do: :ok

  defp seed_tasks(ctx, tasks) do
    Enum.each(tasks, fn {title, seed} ->
      Minga.Test.FakeTaskSession.start(ctx.editor, title, seed)
    end)

    _ = EditorCase.editor_state(ctx)
    :ok
  end

  @doc """
  Presses a key path in inventory notation, or already parsed key steps. Raises if the editor dies.

  Between keys, wait for a focused file-tree scan or an opening picker's fetch to settle before navigating their rows, so a list key moves through the loaded list.
  The final key may still leave a scan in flight.
  Review and picker match effects settle after each press, before another key or frame observation.
  """
  @spec press(t(), String.t() | [Keys.step()]) :: t()
  def press(%__MODULE__{} = session, notation) when is_binary(notation) do
    session
    |> press(Keys.parse!(notation))
    |> record(notation)
  end

  def press(%__MODULE__{ctx: ctx} = session, steps) when is_list(steps) do
    _ =
      Enum.reduce(steps, EditorCase.editor_state(ctx), fn key_step, state ->
        await_file_tree_scan!(ctx, state)
        await_picker_load!(ctx, state)
        state = press_step(session, state, key_step)

        if action_pending?(ctx) do
          await_action!(ctx)
        else
          state
        end
      end)

    await_picker_fetch!(ctx)
    await_queue_edit!(ctx)
    await_peek_reader!(ctx)
    await_keep!(ctx)
    session
  end

  @doc "Pastes setup text through the frontend input path without adding keys to a grid-only drive."
  @spec paste(t(), String.t()) :: t()
  def paste(%__MODULE__{ctx: ctx} = session, text) do
    :ok = send_paste(ctx, text)
    session
  end

  @spec send_paste(EditorCase.editor_ctx(), String.t()) :: :ok
  defp send_paste(%{editor: editor}, text) do
    send(editor, {:minga_input, {:paste_event, text}})
    :ok
  end

  @spec await_action!(EditorCase.editor_ctx()) :: map()
  defp await_action!(ctx) do
    EditorCase.wait_until(
      ctx,
      fn _state -> not action_pending?(ctx) end,
      max_attempts: 500,
      message: "expected the storyboard action to settle"
    )
  end

  @spec action_pending?(EditorCase.editor_ctx()) :: boolean()
  defp action_pending?(%{editor: editor}) do
    owner = self()
    ref = make_ref()

    # Inspect at the editor owner: a state snapshot can predate a deferred
    # refresh even when a subsequent scheduler query reports its lane idle.
    :sys.replace_state(editor, fn state ->
      scheduler = state.effect_scheduler

      pending? =
        TaskReviewWorkflow.pending?(state) or
          EffectScheduler.active?(scheduler, ActMenuReviewDiff) or
          EffectScheduler.active?(scheduler, RejectWorkflow) or
          EffectScheduler.active?(scheduler, MatchEffect)

      send(owner, {ref, pending?})
      state
    end)

    receive do
      {^ref, pending?} -> pending?
    end
  end

  @spec await_drawer_task_turn!(EditorCase.editor_ctx(), String.t()) :: map()
  defp await_drawer_task_turn!(ctx, goal) do
    EditorCase.wait_until(
      ctx,
      fn state ->
        Enum.any?(Tasks.tree(state.agent_connection.tasks), fn
          %{item: %TaskEntry{title: ^goal} = task} -> TaskEntry.state(task) == :working
          _other -> false
        end)
      end,
      max_attempts: 500,
      message: "expected the drawer task to begin its first turn"
    )
  end

  @spec await_file_tree_scan!(EditorCase.editor_ctx(), map() | nil) :: :ok
  defp await_file_tree_scan!(ctx, %{workspace: %{keymap_scope: :file_tree, file_tree: tree}}) do
    if FileTreeState.status(tree) == :loading do
      EditorCase.wait_until(ctx, &(FileTreeState.status(&1.workspace.file_tree) != :loading),
        max_attempts: 250,
        interval_ms: 20,
        message: "expected the file tree scan to settle before the next key"
      )
    end

    :ok
  end

  defp await_file_tree_scan!(_ctx, _state), do: :ok

  @spec await_picker_load!(EditorCase.editor_ctx(), map() | nil) :: :ok
  defp await_picker_load!(_ctx, nil), do: :ok

  defp await_picker_load!(ctx, state) do
    if picker_loading?(state), do: await_picker_fetch!(ctx)
    :ok
  end

  @spec await_keep!(EditorCase.editor_ctx()) :: map()
  defp await_keep!(ctx) do
    EditorCase.wait_until(ctx, &is_nil(&1.interaction.keep_requests),
      max_attempts: 500,
      message: "expected the in-file Keep decision to settle"
    )
  end

  @spec await_queue_edit!(EditorCase.editor_ctx()) :: :ok
  defp await_queue_edit!(ctx) do
    case EditorCase.editor_state(ctx).workspace.agent_ui.queue.edit_request do
      ref when is_reference(ref) ->
        EditorCase.wait_until(ctx, &(&1.workspace.agent_ui.queue.edit_request != ref),
          max_attempts: 500,
          message: "expected the queue's Enter action to settle"
        )

      nil ->
        :ok
    end

    :ok
  end

  @spec await_peek_reader!(EditorCase.editor_ctx()) :: map()
  defp await_peek_reader!(ctx) do
    EditorCase.wait_until(
      ctx,
      fn state ->
        case state.agent_connection.peek_session do
          %{link: {:connecting, _, _}} -> false
          %{read: {_request, _dirty}} -> false
          _settled -> true
        end
      end,
      max_attempts: 500,
      message: "expected the selected child reader to settle"
    )
  end

  @doc "Sends one semantic click and waits for the editor's Review and picker match effects to settle, as for a key."
  @spec click(t(), click()) :: t()
  def click(%__MODULE__{ctx: %{editor: editor} = ctx} = session, {:mouse, row, col}) do
    send(editor, {:minga_input, {:mouse_event, row, col, :left, 0, :press, 1}})
    send(editor, {:minga_input, {:mouse_event, row, col, :left, 0, :release, 1}})
    await_action!(ctx)
    record(session, "click #{row},#{col}")
  end

  def click(%__MODULE__{ctx: %{editor: editor} = ctx} = session, {:gui_action, action}) do
    send(editor, {:minga_input, {:gui_action, action}})
    await_action!(ctx)
    record(session, "click #{inspect(action)}")
  end

  def click(%__MODULE__{} = session, {:tasks_row, title, action}) do
    %{ui: %{tasks_drawer: %{visible?: true, rows: rows}}} = model(session)
    row = Enum.find(rows, &(&1.title == title))

    unless row && (action == "select" || List.keymember?(row.actions, action, 0)) do
      raise ExUnit.AssertionError, message: "No displayed #{inspect(action)} action on #{title}"
    end

    click(
      session,
      {:gui_action,
       {:tasks_drawer_action, {:click, row.id, action},
        {row.approval_offer, row.approval_offer != 0}}}
    )
  end

  def click(%__MODULE__{} = session, {:subagent_started, label}) do
    %{ui: %{subagent_peek: %{parent_window_id: parent, steps: steps}}} = model(session)
    {_, target, ^label, _report} = Enum.find(steps, fn {_, _, text, _} -> text == label end)

    session
    |> click({:gui_action, {:subagent_peek_action, :started, parent, "", target, {0, 0}}})
    |> then(fn session ->
      await_peek_reader!(session.ctx)
      session
    end)
  end

  @doc """
  Scrolls the focused window by `lines` with the mouse wheel or a touchpad, and waits for the frame that commits it. Positive lines scroll down.

  Both frontends report a wheel or touchpad gesture as one intent, a `scroll_batch` of whole lines for the window under the pointer (Go `scrollWindowByWheel`, Swift `EditorNSView.scrollWheel`), after moving their own local presentation offset. This sends that intent, so the BEAM commits the position the frontend already shows. Requires `rendering: :enabled`.
  """
  @spec wheel(t(), integer()) :: t()
  def wheel(%__MODULE__{ctx: %{editor: editor} = ctx} = session, lines)
      when is_integer(lines) and lines in -0x8000..0x7FFF do
    direction = if lines < 0, do: :up, else: :down
    send(editor, {:minga_input, {:scroll_batch, window_id(session), lines, direction}})
    _ = EditorCase.editor_state(ctx)
    await_rendered!(ctx)
    record(session, "wheel #{lines}")
  end

  @typedoc "One row a frontend paints: the buffer line it belongs to, its row kind and its text."
  @type presented_row :: %{
          line: non_neg_integer(),
          kind: :normal | :fold_start | :virtual_line | :block | :wrap_continuation,
          text: String.t()
        }

  @typedoc """
  The focused window as its last committed frame presents it: the committed viewport (`top`, `row_offset`, `left`, `rows`, `text_cols`), the store's size (`total_lines`, `total_visual_rows`), and `visible`, the rows a resident frontend paints with no local scroll offset, top to bottom.

  `last_row_visible?` is true when the store's last row, the bottom of the buffer, is among them.
  """
  @type presented :: %{
          top: non_neg_integer(),
          row_offset: non_neg_integer(),
          left: non_neg_integer(),
          rows: pos_integer(),
          text_cols: pos_integer(),
          total_lines: non_neg_integer(),
          total_visual_rows: non_neg_integer(),
          visible: [presented_row()],
          last_row_visible?: boolean()
        }

  @doc """
  What the focused window's last committed frame shows, read from the frame the headless frontend applied (see `t:presented/0`).

  The rows are the store the frontend holds, minus the rows a closed fold hides, starting at the committed top. This is what both frontends paint once their local offset is gone, so a scroll that commits the wrong rows, or no rows, shows here. Requires `rendering: :enabled`.
  """
  @spec presented(t()) :: presented()
  def presented(%__MODULE__{ctx: ctx} = session) do
    await_rendered!(ctx)

    present(
      Minga.Test.HeadlessPort.window(ctx.port, window_id(session)),
      Minga.Test.HeadlessPort.capabilities(ctx.port)
    )
  end

  @spec present(map(), Capabilities.t()) :: presented()
  defp present(%{rows: rows, geometry: %{viewport: viewport}} = window, capabilities) do
    shown = shown_rows(rows, Map.get(window, :hidden_ranges, []))
    start = Enum.find_index(shown, &group_start?(&1, viewport.top)) || 0
    visible = Enum.slice(shown, start + viewport.visual_row_offset, viewport.rows)

    %{
      top: viewport.top,
      row_offset: viewport.visual_row_offset,
      left: viewport.left,
      rows: viewport.rows,
      text_cols: text_columns(window, shown, capabilities),
      total_lines: viewport.total_lines,
      total_visual_rows: viewport.total_visual_rows,
      visible: Enum.map(visible, &presented_row/1),
      last_row_visible?: shown != [] and List.last(shown) in visible
    }
  end

  # The wire text rectangle includes room for Go's one-cell vertical scrollbar unless a trailing margin was already
  # authored. Like windowRowComposition/computeScrollbar in the Go frontend, count visible resident rows, not source
  # lines, and leave the native GUI's text rectangle unchanged.
  @spec text_columns(map(), [map()], Capabilities.t()) :: pos_integer()
  defp text_columns(%{geometry: geometry} = window, shown, %{frontend_type: :tui}) do
    %{
      viewport: viewport,
      content_rect: {_, content_col, content_width, _},
      text_rect: {_, text_col, text_width, _}
    } = geometry

    total_rows =
      case window do
        %{wrapped_rows: true} -> viewport.total_visual_rows
        %{scroll_presentation: %{wrapped: true}} -> 0
        %{sequential_rows: true} -> length(shown)
        _windowed -> viewport.total_lines
      end

    if total_rows > viewport.rows and content_col + content_width == text_col + text_width do
      max(viewport.cols - 1, 1)
    else
      viewport.cols
    end
  end

  defp text_columns(%{geometry: %{viewport: viewport}}, _shown, _capabilities),
    do: viewport.cols

  @spec shown_rows([map()], [{non_neg_integer(), non_neg_integer()}]) :: [map()]
  defp shown_rows(rows, []), do: rows

  defp shown_rows(rows, hidden) do
    rows
    |> Enum.with_index()
    |> Enum.reject(fn {_row, index} ->
      Enum.any?(hidden, fn {first, count} -> index >= first and index < first + count end)
    end)
    |> Enum.map(&elem(&1, 0))
  end

  @spec group_start?(map(), non_neg_integer()) :: boolean()
  defp group_start?(%{buf_line: line, row_type: kind}, top),
    do: line == top and kind in [:normal, :fold_start]

  @spec presented_row(map()) :: presented_row()
  defp presented_row(row), do: %{line: row.buf_line, kind: row.row_type, text: row.text}

  @doc """
  Delivers an interruption while you are somewhere else: a warning arrives in the editor's log, the way a failing background job reports one.

  The event goes through this session's private events registry, never the global bus.
  """
  @spec interrupt(t(), String.t()) :: t()
  def interrupt(%__MODULE__{} = session, text) do
    session
    |> seed_log_messages([%LogMessageEvent{text: text, level: :warning}])
    |> record("interrupt #{inspect(text)}")
  end

  @doc """
  Returns every packet the editor has sent to its frontend so far, oldest first.

  Requires `record_packets: true` and `rendering: :enabled`. Replaying the packets in order through a frontend's production decoder rebuilds the frame the session shows now.
  """
  @spec packets(t()) :: [binary()]
  def packets(%__MODULE__{ctx: ctx}) do
    _ = EditorCase.editor_state(ctx)
    Minga.Test.HeadlessPort.packets(ctx.port)
  end

  @doc "The text grid the headless frontend shows now, one string per row. Requires `rendering: :enabled`."
  @spec screen_text(t()) :: [String.t()]
  def screen_text(%__MODULE__{ctx: ctx}) do
    await_rendered!(ctx)
    Minga.Test.HeadlessPort.get_screen_text(ctx.port)
  end

  @doc "True when the focused window shows a file, not the project home."
  @spec file_open?(t()) :: boolean()
  def file_open?(%__MODULE__{ctx: ctx}) do
    state = EditorCase.editor_state(ctx)

    match?(
      %{content: {:buffer, _}},
      MingaEditor.Session.State.active_window_struct(state.workspace)
    )
  end

  @doc "Returns whether the focused buffer has a supported Tree-sitter grammar."
  @spec highlight_expected?(t()) :: boolean()
  def highlight_expected?(%__MODULE__{ctx: ctx}) do
    case EditorCase.active_buffer(ctx) do
      buffer when is_pid(buffer) ->
        match?({:ok, _}, Minga.Language.Grammar.language_for_filetype(Buffer.filetype(buffer)))

      _no_buffer ->
        false
    end
  end

  @doc """
  Waits for the headless frontend to show the frame the capture will measure.

  Every file on screen must be highlighted from its current text first: an edit made after the last settle (the scripted agent's review edits, a key) is reparsed asynchronously, so without this wait the edited lines are sometimes captured without syntax.
  """
  @spec await_frame(t()) :: t()
  def await_frame(%__MODULE__{ctx: ctx, parser: parser} = session) do
    settle_highlights(ctx, parser)
    await_rendered!(ctx)
    session
  end

  # A key schedules its render on a short timer, so the grid can lag the editor.
  # A conversation that is still arriving holds its frame back, so nothing is
  # scheduled yet while the grid still shows the tab the user left. Wait until no
  # frame is held or scheduled and the frontend has acknowledged the latest one.
  @spec await_rendered!(EditorCase.editor_ctx()) :: map()
  defp await_rendered!(ctx) do
    alias MingaEditor.State.RenderCorrelation

    EditorCase.wait_until(
      ctx,
      fn %{render: %{render_correlation: correlation}} = state ->
        not MingaEditor.Agent.Arrival.defer_frame?(state) and
          not RenderCorrelation.scheduled?(correlation) and
          RenderCorrelation.last_receipt_revision(correlation) ==
            RenderCorrelation.latest_intent_revision(correlation)
      end,
      max_attempts: 500,
      message: "expected the headless frontend to show the editor's latest frame"
    )
  end

  @doc """
  Whether any open buffer has tree-sitter spans. This includes the file beside a focused composer or picker.
  """
  @spec highlighted?(t()) :: boolean()
  def highlighted?(%__MODULE__{ctx: ctx}) do
    state = EditorCase.editor_state(ctx)

    Enum.any?(state.parser.highlighting.highlights, fn {_buffer, highlight} ->
      highlight |> MingaEditor.UI.Highlight.syntax() |> Syntax.has_records?()
    end)
  end

  @doc "Relays a changed frontend grid size and waits for the frame laid out for it."
  @spec resize(t(), pos_integer(), pos_integer()) :: t()
  def resize(%__MODULE__{ctx: %{width: cols, height: rows}} = session, cols, rows), do: session

  def resize(%__MODULE__{ctx: ctx} = session, cols, rows) do
    ctx = EditorCase.send_resize(ctx, cols, rows)
    await_rendered!(ctx)
    %{session | ctx: ctx}
  end

  @doc """
  Installs the macOS composer's reported fit and waits for the frame laid out for it.

  The storyboard has no retained frontend prompt presentation, so it installs the fit through the panel owner, as `MingaEditor.Agent.PromptInput.fit/5` does after admitting a live frontend's report.
  """
  @spec fit_prompt(t(), pos_integer(), pos_integer()) :: t()
  def fit_prompt(%__MODULE__{ctx: %{editor: editor} = ctx} = session, cols, rows) do
    :sys.replace_state(editor, fn state ->
      agent_ui = state.workspace.agent_ui
      panel = MingaEditor.Agent.UIState.Panel.fit_prompt(agent_ui.panel, cols, rows)

      state
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
        MingaEditor.Agent.UIState.replace_panel(agent_ui, panel)
      )
      |> MingaEditor.Renderer.render()
    end)

    await_rendered!(ctx)

    case EditorCase.editor_state(ctx).workspace.agent_ui.panel.prompt_viewport.fit do
      {^cols, ^rows} ->
        session

      other ->
        raise "the editor did not keep the composer fit #{cols}x#{rows}; it holds #{inspect(other)}"
    end
  end

  @doc "Returns the semantic frame the editor would commit now, or for the state a wait just read."
  @spec model(t()) :: Model.t()
  def model(%__MODULE__{ctx: ctx} = session), do: model(session, EditorCase.editor_state(ctx))

  @spec model(t(), MingaEditor.State.t()) :: Model.t()
  def model(%__MODULE__{ctx: ctx}, %MingaEditor.State{} = state) do
    ui = semantic_ui(state)

    ui
    |> with_resident_transcript(state)
    |> Model.from_ui(state.appearance.theme)
    |> Model.observe_review(review_text(state))
    |> Model.observe_help(help_text(state))
    |> Model.observe_window(committed_window(ctx, state))
  end

  # The focused buffer window's cursor and the viewport its last committed frame shows. Only a rendering session
  # commits frames, so a session without rendering observes none.
  @spec committed_window(EditorCase.editor_ctx(), MingaEditor.State.t()) :: Model.window() | nil
  defp committed_window(ctx, state) do
    if rendering?(ctx), do: committed_buffer_window(ctx, state)
  end

  @spec committed_buffer_window(EditorCase.editor_ctx(), MingaEditor.State.t()) ::
          Model.window() | nil
  defp committed_buffer_window(ctx, state) do
    with %{id: id, content: {:buffer, buffer}} <-
           MingaEditor.Session.State.active_window_struct(state.workspace),
         %{geometry: %{viewport: _viewport}} = window <-
           Minga.Test.HeadlessPort.window(ctx.port, id) do
      presented = present(window, Minga.Test.HeadlessPort.capabilities(ctx.port))

      %{
        cursor: Buffer.cursor(buffer),
        top: presented.top,
        row_offset: presented.row_offset,
        left: presented.left,
        rows: presented.rows,
        text_cols: presented.text_cols,
        lines: presented.total_lines,
        shown: presented.visible |> Enum.map(& &1.line) |> Enum.dedup(),
        last_line_shown?: presented.last_row_visible?
      }
    else
      _no_committed_buffer_window -> nil
    end
  end

  @spec help_text(MingaEditor.State.t()) :: String.t() | nil
  defp help_text(%{workspace: %{buffers: %{help: pid, active: pid}}}) when is_pid(pid),
    do: Buffer.content(pid)

  defp help_text(_state), do: nil

  @spec review_text(MingaEditor.State.t()) :: String.t() | nil
  defp review_text(state) do
    case TaskReviewWorkflow.focused(state) do
      {_, {buffer, _, _}} -> Buffer.content(buffer)
      nil -> nil
    end
  end

  @spec semantic_ui(map()) :: Minga.RenderModel.UI.t()
  defp semantic_ui(state) do
    status_bar = StatusBarData.from_state(state)
    minibuffer = MinibufferData.from_state(state)

    state |> Context.from_editor_state() |> UIBuilder.build_ui(status_bar, minibuffer)
  end

  # The conversation's resident transcript belongs to the renderer, so a model
  # built from editor state alone has no messages. Admit a fresh seed the way a
  # new renderer would, so checks see the transcript the frontends draw.
  @spec with_resident_transcript(Minga.RenderModel.UI.t(), map()) :: Minga.RenderModel.UI.t()
  defp with_resident_transcript(%{agent_chat: %{visible?: true}} = ui, state),
    do: %{ui | agent_chat: Minga.Test.AgentWorkflowDriver.chat_model(state)}

  defp with_resident_transcript(ui, _state), do: ui

  @doc """
  Stops the session's editor, buffer and headless port before the test ends.

  Callers that start many sessions in one test (the flow explorer, the key walk) stop each one when done, so idle editors do not pile up. Safe to call on a session whose editor already died.
  """
  @spec stop(t()) :: :ok
  def stop(
        %__MODULE__{ctx: ctx, child_id: child_id, children: children, peek_parent: peek} = session
      ) do
    stop_peek_fixture(peek)

    # The editor opened its files itself, under the global buffer supervisor; they go with the session, so the next
    # session on the same project directory opens fresh buffers. So does the start file's staged buffer.
    opened = Enum.uniq(opened_buffers(ctx) ++ List.wrap(session.staged))
    _ = ExUnit.Callbacks.stop_supervised(child_id)
    Enum.each(opened, &unlink_and_stop/1)
    Enum.each(children, &ExUnit.Callbacks.stop_supervised/1)

    for pid <- [ctx.buffer, ctx.port], is_pid(pid), Process.alive?(pid) do
      unlink_and_stop(pid)
    end

    :ok
  end

  @spec stop_peek_fixture(
          {GenServer.server(), MingaAgent.SessionManager.foreground_identity()}
          | nil
        ) :: :ok
  defp stop_peek_fixture(nil), do: :ok

  defp stop_peek_fixture({manager, {parent, _key} = identity}) do
    :ok = Minga.Events.subscribe(:foreground_subagent_disposed)

    try do
      case MingaAgent.SessionManager.stop_session(manager, parent) do
        :ok ->
          receive do
            {:minga_event, :foreground_subagent_disposed, %{identity: ^identity}} -> :ok
          after
            5_000 -> raise "the storyboard fixture's managed child was not disposed"
          end

        {:error, :not_found} ->
          :ok
      end
    after
      Minga.Events.unsubscribe(:foreground_subagent_disposed)
    end
  end

  @doc "True while the editor process is alive."
  @spec alive?(t()) :: boolean()
  def alive?(%__MODULE__{ctx: %{editor: editor}}), do: Process.alive?(editor)

  @doc "The key path pressed so far, in inventory notation."
  @spec path(t()) :: String.t()
  def path(%__MODULE__{path: path}), do: path |> Enum.reverse() |> Enum.join(" · ")

  @doc "The id of the window that has focus now."
  @spec window_id(t()) :: pos_integer()
  def window_id(%__MODULE__{ctx: ctx}), do: EditorCase.active_window_id(ctx)

  @spec press_step(t(), MingaEditor.State.t(), Keys.step()) :: MingaEditor.State.t()
  defp press_step(%__MODULE__{ctx: ctx} = session, state, {:key, codepoint, mods} = key) do
    action =
      case MingaEditor.FocusOwner.derive(state).surface do
        :tasks ->
          offer = model(session).ui.tasks_drawer.key_offer
          {:tasks_drawer_action, {:key, codepoint, mods}, {offer, offer != 0}}

        :act_menu ->
          case model(session).ui.act_menu do
            %{bound_keys?: true, id: offer} -> {:act_menu_key, offer, codepoint, mods, true}
            _ordinary -> nil
          end

        :prompt when codepoint in [?y, ?Y, ?n, ?N] and mods in [0, 1] ->
          case model(session).ui.minibuffer do
            %{mode: :review_confirm, generation: generation} ->
              %MingaEditor.Target{
                surface: :command_completion,
                intent: :accept,
                generation: generation,
                item_id: if(codepoint in [?y, ?Y], do: "Yes", else: "No")
              }

            _ordinary ->
              nil
          end

        :editor when codepoint in [?y, ?n, ?Y] and mods in [0, 1] ->
          case model(session).ui.task_review do
            %{window_id: window, generation: generation, offer: offer}
            when window == state.workspace.windows.active and offer > 0 ->
              command =
                case codepoint do
                  ?y -> :task_review_keep
                  ?n -> :task_review_reject
                  ?Y -> :task_review_keep_all
                end

              {:task_review_action, window, generation, offer, {:decision, command}}

            _ordinary ->
              nil
          end

        _other ->
          nil
      end

    if action do
      send(ctx.editor, {:minga_input, {:gui_action, action}})
      EditorCase.editor_state(ctx)
    else
      step(ctx, key)
    end
  end

  defp press_step(%__MODULE__{ctx: ctx}, _state, step), do: step(ctx, step)

  @spec step(EditorCase.editor_ctx(), Keys.step()) :: map()
  defp step(ctx, {:key, 13, 0}) do
    goal =
      case EditorCase.editor_state(ctx) do
        %{
          agent_connection: %{agent_provider_module: Minga.Test.SessionSlowMockProvider},
          shell_runtime: %{
            state: %{modal: {:prompt, %{prompt_ui: %{handler: NewTask, text: text}}}}
          }
        } ->
          String.trim(text)

        _other ->
          ""
      end

    state = EditorCase.send_key_sync(ctx, 13, 0)
    if goal == "", do: state, else: await_drawer_task_turn!(ctx, goal)
  end

  defp step(ctx, {:key, ?., @mod_ctrl}) do
    await_picker_fetch!(ctx)
    EditorCase.send_key_sync(ctx, ?., @mod_ctrl)
  end

  defp step(ctx, {:key, codepoint, mods}), do: EditorCase.send_key_sync(ctx, codepoint, mods)

  defp step(%{editor: editor} = ctx, :pause) do
    # The test config never fires the which-key timer, so a pause delivers the reveal the timer would send.
    generation = EditorCase.editor_state(ctx).shell_runtime.state.whichkey.generation
    send(editor, {:whichkey_reveal, generation})
    EditorCase.editor_state(ctx)
  end

  @spec opened_buffers(EditorCase.editor_ctx()) :: [pid()]
  defp opened_buffers(%{editor: editor} = ctx) do
    if Process.alive?(editor),
      do: MingaEditor.Handlers.BufferRegistry.buffer_inventory(EditorCase.editor_state(ctx)),
      else: []
  catch
    :exit, _reason -> []
  end

  @spec unlink_and_stop(pid()) :: :ok
  defp unlink_and_stop(pid) do
    Process.unlink(pid)
    GenServer.stop(pid, :normal)
  catch
    :exit, _reason -> :ok
  end

  @spec record(t(), String.t()) :: t()
  defp record(%__MODULE__{path: path} = session, label), do: %{session | path: [label | path]}

  @shared_parser Minga.Test.Storyboard.Parser
  @highlight_deadline_ms 10_000
  @wake_ms 20

  @doc """
  The child spec of the parser every storyboard session shares.

  `test/test_helper.exs` starts it once, before any test runs, because it opens the native `minga-parser` Port and OS processes must not be spawned while async tests run. Sessions only register their buffers with it.
  """
  @spec shared_parser_child_spec() :: Supervisor.child_spec()
  def shared_parser_child_spec,
    do: Supervisor.child_spec({Minga.Parser.Pool, name: @shared_parser}, id: @shared_parser)

  @spec shared_parser!() :: GenServer.server()
  defp shared_parser! do
    case Process.whereis(@shared_parser) do
      nil ->
        raise "the storyboard parser is not running; test/test_helper.exs starts it with Session.shared_parser_child_spec/0"

      _pid ->
        @shared_parser
    end
  end

  # File and special buffers wait for the final render. Only a supported grammar waits for the parser.
  @spec settle_highlights(EditorCase.editor_ctx(), GenServer.server()) :: :ok
  defp settle_highlights(ctx, parser) do
    if EditorCase.editor_state(ctx).workspace.buffers.active,
      do: await_highlights!(ctx, parser),
      else: :ok
  end

  # The parser answers asynchronously: the buffer takes the spans and publishes its syntax, the editor adopts it and
  # schedules a render; conceals and fold ranges follow, and the parse's completion, which the buffer publishes with its
  # fold ranges, ends the parse. A session is ready when the newest parse is complete and, when it renders, the frame
  # that shows all of it has reached the headless frontend (#4314). Parser events and the buffer's publications wake the
  # wait early; the short timeout only re-checks a render that is still in flight.
  @spec await_highlights!(EditorCase.editor_ctx(), GenServer.server()) :: :ok
  defp await_highlights!(ctx, parser) do
    :ok = Minga.Parser.Manager.subscribe(parser)
    :ok = Minga.Events.subscribe(:buffer_syntax_changed, registry: ctx.events_registry)
    deadline = System.monotonic_time(:millisecond) + @highlight_deadline_ms
    wait_for_highlights!(ctx, deadline)
    :ok = Minga.Events.unsubscribe(:buffer_syntax_changed, registry: ctx.events_registry)
    flush_parser_events()
  end

  defp wait_for_highlights!(ctx, deadline) do
    state = EditorCase.editor_state(ctx)

    cond do
      highlights_settled?(state) and rendered?(ctx, state) ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        raise "the storyboard parser applied no highlights, or never completed the parse, within " <>
                "#{@highlight_deadline_ms} ms; is priv/minga-parser built and current (mix native.build.support)?"

      true ->
        receive do
          {:minga_highlight, _event} -> :ok
          {:minga_event, :buffer_syntax_changed, _event} -> :ok
        after
          @wake_ms -> :ok
        end

        wait_for_highlights!(ctx, deadline)
    end
  end

  @spec rendered?(EditorCase.editor_ctx(), MingaEditor.State.t()) :: boolean()
  defp rendered?(%{rendering: :disabled}, _state), do: true

  defp rendered?(%{port: port}, state) do
    correlation = state.render.render_correlation

    settled =
      not RenderCorrelation.scheduled?(correlation) and
        RenderCorrelation.last_receipt_revision(correlation) >=
          RenderCorrelation.latest_intent_revision(correlation)

    # The receipt says the renderer handed the frame over; reading the port orders this after the port applied it.
    if settled, do: Minga.Test.HeadlessPort.ready?(port)
    settled
  end

  @fetch_deadline_ms 10_000

  # An async picker (project search, find file) opens while it loads and fills in when its fetch lands.
  # A scenario that ends on one is the frame after the fetch, so pressing waits for it, and for the frame that shows it.
  @spec await_picker_fetch!(EditorCase.editor_ctx()) :: :ok
  defp await_picker_fetch!(ctx) do
    wait_for_fetch!(ctx, System.monotonic_time(:millisecond) + @fetch_deadline_ms)
  end

  defp wait_for_fetch!(ctx, deadline) do
    state = EditorCase.editor_state(ctx)

    cond do
      not picker_loading?(state) and not tree_loading?(state) and rendered?(ctx, state) ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        raise "the picker fetch or file tree load did not finish within #{@fetch_deadline_ms} ms"

      true ->
        receive do
        after
          @wake_ms -> wait_for_fetch!(ctx, deadline)
        end
    end
  end

  # A rerooted or opened file tree lists its folder off the Editor process.
  @spec tree_loading?(MingaEditor.State.t()) :: boolean()
  defp tree_loading?(state),
    do: MingaEditor.State.FileTree.status(state.workspace.file_tree) == :loading

  @spec picker_loading?(MingaEditor.State.t()) :: boolean()
  defp picker_loading?(state),
    do: match?({:picker, %{picker_ui: %{load_status: :loading}}}, state.shell_runtime.state.modal)

  @spec flush_parser_events() :: :ok
  defp flush_parser_events do
    receive do
      {:minga_highlight, _event} -> flush_parser_events()
      {:minga_event, :buffer_syntax_changed, _event} -> flush_parser_events()
    after
      0 -> :ok
    end
  end

  @spec highlights_settled?(MingaEditor.State.t()) :: boolean()
  defp highlights_settled?(state) do
    buffer =
      case TaskReviewWorkflow.focused(state) do
        {_, {_, _, parent}} ->
          %MingaEditor.Window{content: {:buffer, buffer}} = state.workspace.windows.map[parent]
          buffer

        nil ->
          state.workspace.buffers.active
      end

    focused_highlighted?(state, buffer) and
      Enum.all?(MingaEditor.HighlightSync.shown_buffers(state), &highlight_current?(state, &1))
  end

  # The focused file shows spans, so a scenario never passes on a parse that applied none.
  @spec focused_highlighted?(MingaEditor.State.t(), pid()) :: boolean()
  defp focused_highlighted?(state, buffer) do
    not grammar?(buffer) or
      MingaEditor.UI.Highlight.has_line_spans?(
        MingaEditor.HighlightSync.get_highlight(state, buffer)
      )
  end

  # A buffer's highlights are current when its newest parse is complete and read the buffer's text as it is now.
  # A settled parse of older text is not enough: after an edit (a scripted agent's review edits, a key) the old parse
  # stays settled until the reparse arrives, and the frame would show the edited lines without syntax.
  @spec highlight_current?(MingaEditor.State.t(), pid()) :: boolean()
  defp highlight_current?(state, buffer) do
    if grammar?(buffer) do
      highlight = MingaEditor.HighlightSync.get_highlight(state, buffer)
      {_version, sequence} = Buffer.sync_revision(buffer)

      MingaEditor.UI.Highlight.parse_settled?(highlight) and
        match?(
          {_, _, parsed} when parsed >= sequence,
          Syntax.parse(MingaEditor.UI.Highlight.syntax(highlight))
        )
    else
      true
    end
  end

  @spec grammar?(pid()) :: boolean()
  defp grammar?(buffer),
    do:
      match?(
        {:ok, _language},
        Minga.Language.Grammar.language_for_filetype(Buffer.filetype(buffer))
      )

  # The relay is a supervised child of the test, stopped with the session.
  @spec start_relay(EditorCase.editor_ctx(), GenServer.server()) :: term()
  defp start_relay(ctx, parser) do
    id = {:storyboard_parser_relay, make_ref()}

    ExUnit.Callbacks.start_supervised!(
      {Minga.Test.Storyboard.ParserRelay, registry: ctx.events_registry, parser: parser},
      id: id
    )

    id
  end

  @spec fixture_options(keyword()) :: {keyword(), [term()]}
  defp fixture_options(opts) do
    values = Keyword.get(opts, :options, [])
    theme = Keyword.get(opts, :theme)
    start_options(if theme, do: Keyword.put(values, :theme, theme), else: values)
  end

  @spec start_options(keyword()) :: {keyword(), [term()]}
  defp start_options([]), do: {[], []}

  defp start_options(values) do
    # A scenario's edits must still be unsaved when it is captured. The default one-second autosave would save them
    # on a slow machine before the capture, so the tab drops its [+] and themes draw different grids.
    values = Keyword.put_new(values, :auto_save_delay_ms, 0)
    events = :"minga_storyboard_events_#{System.unique_integer([:positive])}"
    ExUnit.Callbacks.start_supervised!({Minga.Events, name: events}, id: events)
    options_id = {:storyboard_options, events}

    options =
      ExUnit.Callbacks.start_supervised!(
        {Minga.Config.Options, name: nil, events_registry: events},
        id: options_id
      )

    Enum.each(values, fn {key, value} ->
      {:ok, _configured} = Minga.Config.Options.set(options, key, value)
    end)

    {[events_registry: events, options_server: options], [options_id, events]}
  end

  # A review creation writes a new file to disk, so it must not use the fixed render root a later theme or another
  # capture will open.
  @spec make_project(Path.t() | nil, Path.t(), String.t() | nil, boolean()) :: Path.t()
  # Under `tmp/MingaEditor.*`, the project registry treats the root as a test fixture and never remembers it, so a
  # session that opens its project (the home's recent-project row) cannot add it to another session's project list.
  defp make_project(root, file_name, content, private?) when is_nil(root) or private? do
    name = if root, do: Path.basename(root), else: "project"
    private_root = Path.join([TempDir.create!(), "tmp", "MingaEditor.Storyboard", name])
    write_project(private_root, file_name, content, :private)
  end

  defp make_project(root, file_name, content, false) do
    write_project(root, file_name, content, :shared)
  end

  @spec write_project(Path.t(), Path.t(), String.t() | nil, :private | :shared) :: Path.t()
  defp write_project(root, file_name, content, sharing) do
    Enum.each(fixture_files(), fn relative ->
      contents = File.read!(Path.join(@fixture_project, relative))
      write_fixture!(Path.join(root, relative), contents, sharing)
    end)

    if content, do: write_fixture!(Path.join(root, file_name), content, sharing)

    # The scenarios search for words the project does not hold, so the search answers from memory, never ripgrep.
    :ok = Minga.Test.ProjectSearchStub.set_results(root, [])
    root
  end

  @spec fixture_files() :: [Path.t()]
  defp fixture_files do
    @fixture_project
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, @fixture_project))
  end

  @spec write_fixture!(Path.t(), String.t(), :private | :shared) :: :ok
  defp write_fixture!(path, content, :private) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp write_fixture!(path, content, :shared) do
    # The next theme and concurrent captures already have most of these files.
    case File.read(path) do
      {:ok, ^content} -> :ok
      _needs_refresh -> atomic_write!(path, content)
    end
  end

  @spec atomic_write!(Path.t(), String.t()) :: :ok
  defp atomic_write!(path, content) do
    File.mkdir_p!(Path.dirname(path))
    temporary = "#{path}.#{System.unique_integer([:positive])}.tmp"
    File.write!(temporary, content)
    File.rename!(temporary, path)
  end
end
