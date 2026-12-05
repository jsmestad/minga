defmodule Minga.Events do
  @moduledoc """
  Internal event bus for cross-component notifications.

  Wraps an Elixir `Registry` in `:duplicate` mode so multiple processes
  can subscribe to the same topic and receive broadcasts without knowing
  about each other. The Editor (or any event source) calls `broadcast/2`;
  subscribers receive the payload in `Registry.dispatch/3` callbacks.

  ## Usage

      # In a subscriber (GenServer init, or any long-lived process):
      Minga.Events.subscribe(:buffer_saved)

      # In an event source:
      Minga.Events.broadcast(:buffer_saved, %Events.BufferEvent{buffer: buf, path: path})

  Subscribers receive the event synchronously in the dispatch callback,
  which runs in the broadcaster's process. For heavy work, subscribers
  should send themselves a message and handle it asynchronously.

  ## Payload types

  Each topic has a typed struct payload with `@enforce_keys`. This means
  the compiler catches missing fields at construction time, and the type
  checker flags wrong field types (e.g. atom instead of pid). Subscribers
  pattern-match on the struct, so malformed payloads can't sneak through.

  | Topic            | Payload struct    | Required fields              |
  |------------------|-------------------|------------------------------|
  | `:buffer_saved`   | `BufferEvent`        | `buffer: pid(), path: String.t()`              |
  | `:buffer_opened`  | `BufferEvent`        | `buffer: pid(), path: String.t()`              |
  | `:buffer_path_changed` | `BufferEvent`    | `buffer: pid(), path: String.t()`              |
  | `:buffer_closed`  | `BufferClosedEvent`  | `buffer: pid(), path: String.t() \| :scratch`  |
  | `:buffer_crashed` | `BufferCrashedEvent` | `buffer: pid(), path: String.t(), swap_path: String.t()` |
  | `:buffer_changed` | `BufferChangedEvent` | `buffer: pid(), source: EditSource.t(), sequence: ChangeLog.sequence()`  |
  | `:buffer_review_changed` | `BufferEvent` | `buffer, path`; review presentation changed without a text edit |
  | `:buffer_filetype_changed` | `BufferFiletypeChangedEvent` | `buffer: pid()` |
  | `:buffer_syntax_changed` | `BufferSyntaxEvent` | `buffer: pid(), syntax: Syntax.t(), deltas: [EditDelta.t()] \| :unavailable` |
  | `:buffer_conceals_changed` | `BufferConcealsChangedEvent` | `buffer: pid()`; the buffer placed or removed its tree-sitter conceals |
  | `:file_watcher_ready` | `Minga.FileWatcher.ReadyEvent` | `watcher: pid()` |
  | `:mode_changed`   | `ModeEvent`          | `old: atom(), new: atom()`        |
  | `:git_status_changed` | `GitStatusEvent` | `git_root, entries, branch, ahead, behind` plus cached `head_oid` and `last_commit_message` |
  | `:git_head_changed` | `GitHeadEvent` | `git_root, branch, head_oid`; a wakeup, not commit proof |
  | `:diagnostics_updated` | `DiagnosticsUpdatedEvent` | `uri: String.t(), source: atom()` |
  | `:lsp_status_changed` | `LspStatusEvent` | `name: atom(), status: atom(), uri: String.t() \| nil, failure: term()` |
  | `:lsp_document_synced` | `Minga.LSP.DocumentSyncedEvent` | `context: DocumentContext.t(), semantic_token_legend`; a server's copy of a buffer's document advanced |
  | `:project_rebuilt` | `ProjectRebuiltEvent` | `root: String.t()` |
  | `:review_index_changed` | `Minga.Session.ReviewIndex.ChangedEvent` | `root: String.t(), count: non_neg_integer()`; a project's list of files with unreviewed Minga changes changed |
  | `:project_rebuild_failed` | `ProjectRebuildFailedEvent` | `root: String.t() \| nil, reason: String.t()` |
  | `:command_done`    | `CommandDoneEvent`    | `name: String.t(), exit_code: non_neg_integer()` |
  | `:log_message`     | `LogMessageEvent`     | `text: String.t(), level: :debug \| :info \| :warning \| :error` |
  | `:agent_hook`      | `AgentHookEvent`        | `event, phase, tool_name, tool_call_id, tool_pattern` |
  | `:agent_tools_changed` | `AgentToolsChangedEvent` | `source: term()` |
  | `:inference_route_status_changed` | `MingaAgent.InferenceRoute.StatusChangedEvent` | `route_id: String.t(), short_name: String.t(), status: Status.t()` |
  | `:face_overrides_changed` | `FaceOverridesChangedEvent` | `buffer: pid(), overrides: map()` |
  | `:frontend_foreground_changed` | `FrontendForegroundChangedEvent` | `status: :foreground \| :background \| :unknown` |
  | `:agent_session_restarted` | `MingaAgent.SessionManager.SessionRestartedEvent` | `session_id, old_pid, new_pid, reason` |
  | `:background_subagent_started` | `MingaAgent.Subagent.Handle` | `session_id: String.t(), pid: pid(), task: String.t()` |
  | `:foreground_subagent_changed` | `MingaAgent.SessionManager.foreground_subagent()` | Starts a bound child or makes it writable after handback |
  | `:foreground_subagent_disposed` | `MingaAgent.SessionManager.foreground_disposal()` | Exact child identity and its final isolation outcome |
  | `:node_connected` | `Minga.Distribution.Events.NodeConnectedEvent` | `server_name, node, connected_at` |
  | `:node_disconnected` | `Minga.Distribution.Events.NodeDisconnectedEvent` | `server_name, node, reason, disconnected_at` |
  | `:power_thermal_state_changed` | `PowerThermalStateEvent` | `low_power?, thermal_state` |
  | `:extension_deferred_batch_complete` | `Minga.Extension.DeferredBatchCompleteEvent` | `count, failures` |

  ## Why Registry?

  `Registry` ships with OTP (no dependencies), supports pattern-based
  dispatch, and has zero overhead for topics with no subscribers. It is
  the same primitive that Phoenix PubSub builds on, without the Phoenix
  dependency. The wrapper module makes swapping to PubSub or `:pg`
  a one-file change if distributed events are ever needed.
  """

  @default_registry Minga.EventBus

  @typedoc "Registry process name used by the event bus."
  @type registry :: atom()

  @doc "Returns the production event bus registry name."
  @spec default_registry() :: registry()
  def default_registry, do: @default_registry

  # ── Payload structs ─────────────────────────────────────────────────────────

  defmodule BufferEvent do
    @moduledoc """
    Payload for file buffer events such as open, save, and path adoption.

    `author` says who wrote the file for a `:buffer_saved` event: `:you` for your saves (including auto-save), or
    Minga's source for a write Minga made through the buffer (ADR-0012). Listeners that keep state current with the
    file (the review index, LSP, git) react to both; code meant for your saves (`:after_save` hooks, extension
    save callbacks, `minga --wait`) reacts only to `:you`.

    `save_origin` distinguishes a save made by the idle timer from other writes, independently of `author`.

    For a `:buffer_opened` event, `author` says whom the buffer was opened for. Minga's author marks a buffer opened
    only for Minga's edits (ADR-0012, decision 8): it has no window, the editor does not list it, and it gets no LSP
    document, git tracking, recent-file entry or `:after_open` hook. If you open it later, the buffer announces
    `:buffer_opened` again with `author: :you`.
    """
    @enforce_keys [:buffer, :path]
    defstruct [
      :buffer,
      :path,
      history_attribution: :active_workspace,
      author: :you,
      save_origin: :manual
    ]

    @type history_attribution :: :active_workspace | :caller_managed
    @type save_origin :: :manual | :auto

    @typedoc "Who wrote the file, or whom it was opened for: you, Minga without a task, or Minga's task and step."
    @type author :: :you | :minga | Minga.Buffer.Author.key()

    @type t :: %__MODULE__{
            buffer: pid(),
            path: String.t(),
            history_attribution: history_attribution(),
            author: author(),
            save_origin: save_origin()
          }
  end

  defmodule BufferFiletypeChangedEvent do
    @moduledoc "Invalidates the filetype of an existing buffer after it changes."
    @enforce_keys [:buffer]
    defstruct [:buffer]

    @type t :: %__MODULE__{buffer: pid()}
  end

  defmodule BufferClosedEvent do
    @moduledoc "Payload for `:buffer_closed` events."
    @enforce_keys [:buffer, :path]
    defstruct [:buffer, :path]

    @type t :: %__MODULE__{buffer: pid(), path: String.t() | :scratch}
  end

  defmodule BufferCrashedEvent do
    @moduledoc """
    Payload for `:buffer_crashed` events.

    A file buffer broadcasts it from `terminate/2` when it stops for any reason other than a deliberate stop and it kept a swap file with unsaved text. `swap_path` is the file to recover. The buffer process is still alive when the event is sent and exits right after, so a subscriber that monitors the buffer sees this event before its `:DOWN`.
    """
    @enforce_keys [:buffer, :path, :swap_path]
    defstruct [:buffer, :path, :swap_path]

    @type t :: %__MODULE__{buffer: pid(), path: String.t(), swap_path: String.t()}
  end

  defmodule BufferChangedEvent do
    @moduledoc """
    Payload for `:buffer_changed` events.

    Carries the edit delta, source identity, and monotonic change sequence so subscribers can detect and coalesce synchronization work without calling back to the buffer.

    When `delta` is `nil`, the change was not described (a content replacement, a batch, or an undo or redo too
    large to describe) and subscribers should fall back to full sync. One operation can publish several events,
    one per delta, in sequence order and at the same version.

    `cursor_shift` can still carry a parked cursor through a known line insertion or deletion without a text delta.
    """

    @enforce_keys [:buffer, :source, :sequence]
    defstruct [:buffer, :source, :delta, :cursor_shift, :version, :sequence]

    @type t :: %__MODULE__{
            buffer: pid(),
            source: Minga.Buffer.EditSource.t(),
            delta: Minga.Buffer.EditDelta.t() | nil,
            cursor_shift: Minga.Buffer.CursorShift.t() | nil,
            version: non_neg_integer() | nil,
            sequence: Minga.Buffer.ChangeLog.sequence()
          }
  end

  defmodule BufferSyntaxEvent do
    @moduledoc """
    Payload for `:buffer_syntax_changed` events.

    The buffer publishes its accepted syntax (`Minga.Buffer.Syntax`) whenever a parse result, capture names, a completed parse, a cleared syntax or a reset changes it, never per edit. Its records describe the text at the syntax's sequence; `deltas` are the buffer's edits from that sequence to the buffer's sequence when it published, in edit order, or `:unavailable` when the buffer no longer keeps them. A subscriber carries the records through them to the text it has (`Minga.Buffer.Syntax.adopt/3`).
    """

    @enforce_keys [:buffer, :syntax, :deltas]
    defstruct [:buffer, :syntax, :deltas]

    @type t :: %__MODULE__{
            buffer: pid(),
            syntax: Minga.Buffer.Syntax.t(),
            deltas: Minga.Buffer.Syntax.deltas()
          }
  end

  defmodule BufferConcealsChangedEvent do
    @moduledoc """
    Payload for `:buffer_conceals_changed` events.

    The buffer placed the tree-sitter conceals of a parse in its `:ts_conceal` decorations, or removed them. The decorations are the buffer's; a subscriber that shows the buffer draws a frame.
    """
    @enforce_keys [:buffer]
    defstruct [:buffer]

    @type t :: %__MODULE__{buffer: pid()}
  end

  defmodule ModeEvent do
    @moduledoc "Payload for `:mode_changed` events."
    @enforce_keys [:old, :new]
    defstruct [:old, :new]

    @type t :: %__MODULE__{old: atom(), new: atom()}
  end

  defmodule ToolMissingEvent do
    @moduledoc "Payload for `:tool_missing` events. Sent when an LSP server or formatter command is not found and a tool recipe exists."
    @enforce_keys [:command]
    defstruct [:command]

    @type t :: %__MODULE__{command: String.t()}
  end

  defmodule FileWrittenEvent do
    @moduledoc "Payload for `:file_written` events. Published when a file is written to disk by an agent tool, FileWatcher, or external process."
    @enforce_keys [:path, :change_type]
    defstruct [:path, :change_type]

    @type change_type :: :created | :changed | :deleted
    @type t :: %__MODULE__{path: String.t(), change_type: change_type()}
  end

  defmodule ProjectRebuiltEvent do
    @moduledoc "Payload for `:project_rebuilt` events. Published when the file cache rebuild completes successfully."
    @enforce_keys [:root]
    defstruct [:root]

    @type t :: %__MODULE__{root: String.t()}
  end

  defmodule ProjectRebuildFailedEvent do
    @moduledoc "Payload for `:project_rebuild_failed` events. Published when the file cache rebuild fails, times out, refuses to start, or the worker crashes."
    @enforce_keys [:root, :reason]
    defstruct [:root, :reason]

    @type t :: %__MODULE__{root: String.t() | nil, reason: String.t()}
  end

  defmodule CommandDoneEvent do
    @moduledoc "Payload for `:command_done` events. Published when a CommandOutput process finishes."
    @enforce_keys [:name, :exit_code]
    defstruct [:name, :exit_code]

    @type t :: %__MODULE__{name: String.t(), exit_code: non_neg_integer()}
  end

  defmodule GitStatusEvent do
    @moduledoc "Payload for `:git_status_changed` events. Published by `Git.Repo` when repo status changes."
    @enforce_keys [:git_root, :entries, :branch, :ahead, :behind]
    defstruct [
      :git_root,
      :entries,
      :branch,
      :ahead,
      :behind,
      entry_base_path: nil,
      head_oid: nil,
      last_commit_message: "",
      stash_count: 0,
      degraded?: false,
      degraded_reason: nil
    ]

    @type t :: %__MODULE__{
            git_root: String.t(),
            entries: [Minga.Git.StatusEntry.t()],
            branch: String.t() | nil,
            ahead: non_neg_integer(),
            behind: non_neg_integer(),
            entry_base_path: String.t() | nil,
            head_oid: String.t() | nil,
            last_commit_message: String.t(),
            stash_count: non_neg_integer(),
            degraded?: boolean(),
            degraded_reason: Minga.Git.Repo.degraded_reason() | nil
          }
  end

  defmodule GitHeadEvent do
    @moduledoc "A named checkout or commit changed. Listeners must read their own authoritative evidence."
    @enforce_keys [:git_root, :branch, :head_oid]
    defstruct [:git_root, :branch, :head_oid]

    @type t :: %__MODULE__{
            git_root: String.t(),
            branch: String.t() | nil,
            head_oid: String.t() | nil
          }
  end

  defmodule DiagnosticsUpdatedEvent do
    @moduledoc "Payload for `:diagnostics_updated` events. Published by `Diagnostics` when diagnostics are published or cleared for a URI."
    @enforce_keys [:uri, :source]
    defstruct [:uri, :source]

    @type t :: %__MODULE__{uri: String.t(), source: atom()}
  end

  defmodule LspStatusEvent do
    @moduledoc "Status of a language server instance. The root disambiguates instances of the same server."
    @enforce_keys [:name, :status]
    defstruct [:name, :status, :uri, :failure, :reconciliation_ref]

    @type status :: :starting | :initializing | :ready | :stopped | :crashed
    @type t :: %__MODULE__{
            name: atom(),
            status: status(),
            uri: String.t() | nil,
            failure: term(),
            reconciliation_ref: reference() | nil
          }

    @doc "Publishes a lifecycle transition with its exact root and failure reason, if any."
    @spec publish(
            {atom(), String.t()},
            status(),
            Minga.Events.registry(),
            term(),
            reference() | nil
          ) ::
            :ok
    def publish({name, root_path}, status, registry, failure \\ nil, reconciliation_ref \\ nil) do
      Minga.Events.broadcast(
        :lsp_status_changed,
        %__MODULE__{
          name: name,
          status: status,
          uri: Minga.LSP.SyncServer.path_to_uri(root_path),
          failure: failure,
          reconciliation_ref: reconciliation_ref
        },
        registry
      )
    end
  end

  defmodule LogMessageEvent do
    @moduledoc """
    Payload for `:log_message` events.

    Sent by Layer 0/1 modules (LSP, Git, Agent) when they want to log to
    `*Messages*` without importing `MingaEditor`. The Editor subscribes
    to this topic and routes the message through `MessageLog`.
    `stored_by` suppresses an echo only in the process that recorded the row.
    It carries no private actionable metadata. `occurred_at` is optional; an
    absent time means the receiving editor stamps the row on arrival.
    """
    @enforce_keys [:text, :level]
    defstruct [:text, :level, :subsystem, :stored_by, :occurred_at]

    @type level :: :debug | :info | :warning | :error
    @type t :: %__MODULE__{
            text: String.t(),
            level: level(),
            subsystem: atom() | nil,
            stored_by: pid() | nil,
            occurred_at: DateTime.t() | nil
          }
  end

  defmodule ExtensionRestartRequiredEvent do
    @moduledoc "Payload for staged extension code that cannot replace the current VM generation."
    @enforce_keys [:extension, :reason]
    defstruct [:extension, :reason, :old_ref, :new_ref]

    @type t :: %__MODULE__{
            extension: atom(),
            reason: :source_changed | :updated | :installed,
            old_ref: String.t() | nil,
            new_ref: String.t() | nil
          }
  end

  defmodule AgentHookEvent do
    @moduledoc "Payload for `:agent_hook` lifecycle telemetry events."
    @enforce_keys [:event, :phase]
    defstruct [:event, :phase, :tool_name, :tool_call_id, :tool_pattern, :exit_status, :reason]

    @type phase :: :started | :allowed | :vetoed
    @type t :: %__MODULE__{
            event: String.t(),
            phase: phase(),
            tool_name: String.t() | nil,
            tool_call_id: String.t() | nil,
            tool_pattern: String.t() | nil,
            exit_status: non_neg_integer() | nil,
            reason: term()
          }
  end

  defmodule FrontendForegroundChangedEvent do
    @moduledoc """
    Payload for `:frontend_foreground_changed` events.

    Sent by the Editor when what it knows about the frontend's place changes. The frontend reports that it moved to the foreground or to the background: the terminal window got or lost focus, or the macOS app became active or resigned. A new frontend connection makes the status `:unknown` again until that frontend reports.

    A subscriber that must act only while nobody is looking keeps the last status it received. Until the first event the status is not known, and a terminal without focus reporting never sends one. Treat `:unknown` as the foreground when the action would interrupt the user: a notification that is not sent is the safe side. The editor's own "needs you" alert (`MingaEditor.Agent.TaskWorkflow`) reads the same fact from its state and follows the same rule.
    """
    @enforce_keys [:status]
    defstruct [:status]

    @type t :: %__MODULE__{status: :foreground | :background | :unknown}
  end

  defmodule FaceOverridesChangedEvent do
    @moduledoc """
    Payload for `:face_overrides_changed` events.

    Sent by `Buffer.Process` when buffer-local face overrides change so
    the Editor can pre-compute the merged face registry without a
    GenServer call back into the buffer.
    """
    @enforce_keys [:buffer, :overrides]
    defstruct [:buffer, :overrides]

    @type t :: %__MODULE__{buffer: pid(), overrides: %{String.t() => keyword()}}
  end

  defmodule SupervisorRestartedEvent do
    @moduledoc "Payload for `:supervisor_restarted` events. Published by `SystemObserver` when a monitored supervisor goes down."
    @enforce_keys [:name, :pid, :reason, :restarted_at]
    defstruct [:name, :pid, :reason, :restarted_at]

    @type t :: %__MODULE__{
            name: atom(),
            pid: pid(),
            reason: term(),
            restarted_at: DateTime.t()
          }
  end

  defmodule LoadUserThemesEvent do
    @moduledoc "Payload for `:load_user_themes` events. Signals that Config.Loader wants themes loaded."
    defstruct []
    @type t :: %__MODULE__{}
  end

  defmodule OptionChangedEvent do
    @moduledoc "Payload for `:option_changed` events. Published when a global config option changes at runtime."
    @enforce_keys [:source, :name, :value]
    defstruct [:source, :name, :value]

    @type t :: %__MODULE__{source: GenServer.server(), name: atom(), value: term()}
  end

  defmodule AgentToolsChangedEvent do
    @moduledoc "Payload for `:agent_tools_changed` events. Published when a source-owned agent tool registry changes."
    @enforce_keys [:source]
    defstruct [:source]

    @type t :: %__MODULE__{source: term()}
  end

  defmodule PowerThermalStateEvent do
    @moduledoc "Payload for `:power_thermal_state_changed` events. Published by the native GUI when macOS low power mode or thermal pressure changes."
    @enforce_keys [:low_power?, :thermal_state]
    defstruct [:low_power?, :thermal_state]

    @type thermal_state :: :nominal | :fair | :serious | :critical | {:unknown, non_neg_integer()}
    @type t :: %__MODULE__{low_power?: boolean(), thermal_state: thermal_state()}
  end

  # ── Types ───────────────────────────────────────────────────────────────────

  @typedoc "Known event topics."
  @type topic ::
          :buffer_saved
          | :buffer_opened
          | :buffer_path_changed
          | :buffer_closed
          | :buffer_crashed
          | :buffer_changed
          | :buffer_review_changed
          | :buffer_filetype_changed
          | :buffer_syntax_changed
          | :buffer_conceals_changed
          | :content_replaced
          | :mode_changed
          | :git_status_changed
          | :git_head_changed
          | :diagnostics_updated
          | :lsp_status_changed
          | :lsp_document_synced
          | :tool_install_started
          | :tool_install_progress
          | :tool_install_complete
          | :tool_install_failed
          | :tool_uninstall_complete
          | :tool_update_check_started
          | :tool_update_check_complete
          | :tool_update_check_cancelled
          | :tool_missing
          | :project_rebuilt
          | :review_index_changed
          | :command_done
          | :supervisor_restarted
          | :log_message
          | :face_overrides_changed
          | :frontend_foreground_changed
          | :agent_session_stopped
          | :agent_session_restarted
          | :agent_desktop_notification
          | :agent_hook
          | :agent_tools_changed
          | :inference_route_status_changed
          | :background_subagent_started
          | :foreground_subagent_changed
          | :foreground_subagent_disposed
          | :node_connected
          | :node_disconnected
          | :changeset_merged
          | :changeset_budget_exhausted
          | :load_user_themes
          | :option_changed
          | :power_thermal_state_changed
          | :buffer_fork_conflict
          | :file_written
          | :file_watcher_ready
          | :extension_updates_available
          | :extension_restart_required
          | :extension_deferred_batch_complete
          | :ghost_cursor_removed
          | :project_rebuild_failed

  @typedoc "Typed event payloads. Each topic has a specific struct."
  @type payload ::
          BufferEvent.t()
          | BufferClosedEvent.t()
          | BufferCrashedEvent.t()
          | FileWrittenEvent.t()
          | BufferChangedEvent.t()
          | BufferSyntaxEvent.t()
          | BufferConcealsChangedEvent.t()
          | ModeEvent.t()
          | ToolMissingEvent.t()
          | ProjectRebuiltEvent.t()
          | Minga.Session.ReviewIndex.ChangedEvent.t()
          | ProjectRebuildFailedEvent.t()
          | CommandDoneEvent.t()
          | GitStatusEvent.t()
          | GitHeadEvent.t()
          | DiagnosticsUpdatedEvent.t()
          | LspStatusEvent.t()
          | Minga.LSP.DocumentSyncedEvent.t()
          | SupervisorRestartedEvent.t()
          | LogMessageEvent.t()
          | ExtensionRestartRequiredEvent.t()
          | AgentHookEvent.t()
          | FaceOverridesChangedEvent.t()
          | FrontendForegroundChangedEvent.t()
          | LoadUserThemesEvent.t()
          | OptionChangedEvent.t()
          | AgentToolsChangedEvent.t()
          | PowerThermalStateEvent.t()
          | MingaAgent.SessionManager.SessionStoppedEvent.t()
          | MingaAgent.Subagent.Handle.t()
          | Minga.Distribution.Events.NodeConnectedEvent.t()
          | Minga.Distribution.Events.NodeDisconnectedEvent.t()
          | MingaAgent.Changeset.MergedEvent.t()
          | MingaAgent.Changeset.BudgetExhaustedEvent.t()
          | Minga.Extension.UpdatesAvailableEvent.t()
          | Minga.Extension.DeferredBatchCompleteEvent.t()
          | Minga.FileWatcher.ReadyEvent.t()
          | map()

  # ── Child spec ──────────────────────────────────────────────────────────────

  @doc """
  Returns the child spec for the event bus Registry.

  Add this to your supervision tree before any process that subscribes.
  Pass `name:` to start an isolated registry for tests.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    Registry.child_spec(keys: :duplicate, name: Keyword.get(opts, :name, default_registry()))
  end

  # ── Subscribe / Unsubscribe ─────────────────────────────────────────────────

  @doc """
  Subscribes the calling process to a topic on the default registry.

  The process will be included in `Registry.dispatch/3` callbacks when
  `broadcast/2` is called for this topic. A process can subscribe to
  multiple topics. Subscribing to the same topic multiple times from
  the same process is a no-op.
  """
  @spec subscribe(topic()) :: :ok
  def subscribe(topic) when is_atom(topic) do
    subscribe_topic(topic, [], default_registry())
  end

  @doc """
  Subscribes the calling process to a topic with metadata or a registry.

  Pass `registry: name` to subscribe without metadata on an isolated registry.
  Passing a running Registry name directly is also supported for the migration.
  Otherwise the second argument is preserved as metadata on the default registry.
  """
  @spec subscribe(topic(), keyword() | registry() | term()) :: :ok
  def subscribe(topic, opts) when is_atom(topic) and is_list(opts) do
    if registry_opts?(opts) do
      subscribe_topic(topic, [], Keyword.fetch!(opts, :registry))
    else
      subscribe_topic(topic, opts, default_registry())
    end
  end

  def subscribe(topic, registry_or_value) when is_atom(topic) do
    if registry_process?(registry_or_value) do
      subscribe_topic(topic, [], registry_or_value)
    else
      subscribe_topic(topic, registry_or_value, default_registry())
    end
  end

  @doc """
  Subscribes the calling process to a topic with metadata on a registry.

  The metadata value is passed to the dispatch callback alongside the pid,
  which lets subscribers filter or tag their registrations. Subscribing
  with the same topic and value from the same process is a no-op.
  """
  @spec subscribe(topic(), term(), keyword()) :: :ok
  @spec subscribe(topic(), term(), registry()) :: :ok
  def subscribe(topic, value, opts) when is_atom(topic) and is_list(opts) do
    subscribe_topic(topic, value, Keyword.get(opts, :registry, default_registry()))
  end

  def subscribe(topic, value, registry) when is_atom(topic) do
    subscribe_topic(topic, value, registry)
  end

  @doc """
  Unsubscribes the calling process from a topic.

  Removes all registrations for this process under the given topic key.
  """
  @spec unsubscribe(topic()) :: :ok
  @spec unsubscribe(topic(), keyword() | registry()) :: :ok
  def unsubscribe(topic, registry_or_opts \\ default_registry()) when is_atom(topic) do
    registry = registry_from_arg(registry_or_opts)

    if registry_process?(registry) do
      Registry.unregister(registry, topic)
    end

    :ok
  end

  # ── Broadcast ───────────────────────────────────────────────────────────────

  @doc """
  Broadcasts a typed payload to all subscribers of a topic.

  Accepts typed payload structs for known topics. Returns `:ok`. If no
  processes are subscribed to the topic, this is a no-op with negligible cost.
  Pass `registry:` or a registry name as the third argument to broadcast through
  an isolated registry.
  """
  @spec broadcast(
          :buffer_saved
          | :buffer_opened
          | :buffer_path_changed
          | :buffer_review_changed
          | :content_replaced,
          BufferEvent.t()
        ) :: :ok
  @spec broadcast(:buffer_closed, BufferClosedEvent.t()) :: :ok
  @spec broadcast(:buffer_crashed, BufferCrashedEvent.t()) :: :ok
  @spec broadcast(:buffer_changed, BufferChangedEvent.t()) :: :ok
  @spec broadcast(:buffer_filetype_changed, BufferFiletypeChangedEvent.t()) :: :ok
  @spec broadcast(:buffer_syntax_changed, BufferSyntaxEvent.t()) :: :ok
  @spec broadcast(:buffer_conceals_changed, BufferConcealsChangedEvent.t()) :: :ok
  @spec broadcast(:mode_changed, ModeEvent.t()) :: :ok
  @spec broadcast(:tool_missing, ToolMissingEvent.t()) :: :ok
  @spec broadcast(:project_rebuilt, ProjectRebuiltEvent.t()) :: :ok
  @spec broadcast(:review_index_changed, Minga.Session.ReviewIndex.ChangedEvent.t()) :: :ok
  @spec broadcast(:project_rebuild_failed, ProjectRebuildFailedEvent.t()) :: :ok
  @spec broadcast(:command_done, CommandDoneEvent.t()) :: :ok
  @spec broadcast(:git_status_changed, GitStatusEvent.t()) :: :ok
  @spec broadcast(:git_head_changed, GitHeadEvent.t()) :: :ok
  @spec broadcast(:diagnostics_updated, DiagnosticsUpdatedEvent.t()) :: :ok
  @spec broadcast(:lsp_status_changed, LspStatusEvent.t()) :: :ok
  @spec broadcast(:lsp_document_synced, Minga.LSP.DocumentSyncedEvent.t()) :: :ok
  @spec broadcast(:supervisor_restarted, SupervisorRestartedEvent.t()) :: :ok
  @spec broadcast(:log_message, LogMessageEvent.t()) :: :ok
  @spec broadcast(:extension_restart_required, ExtensionRestartRequiredEvent.t()) :: :ok
  @spec broadcast(:option_changed, OptionChangedEvent.t()) :: :ok
  @spec broadcast(:power_thermal_state_changed, PowerThermalStateEvent.t()) :: :ok
  @spec broadcast(:face_overrides_changed, FaceOverridesChangedEvent.t()) :: :ok
  @spec broadcast(:frontend_foreground_changed, FrontendForegroundChangedEvent.t()) :: :ok
  @spec broadcast(:agent_session_stopped, MingaAgent.SessionManager.SessionStoppedEvent.t()) ::
          :ok
  @spec broadcast(:agent_session_restarted, MingaAgent.SessionManager.SessionRestartedEvent.t()) ::
          :ok
  @spec broadcast(:agent_desktop_notification, %{
          kind: :needs_you | :withdrawn,
          id: <<_::128>>,
          owner: pid()
        }) :: :ok
  @spec broadcast(:background_subagent_started, MingaAgent.Subagent.Handle.t()) :: :ok
  @spec broadcast(:foreground_subagent_changed, MingaAgent.SessionManager.foreground_subagent()) ::
          :ok
  @spec broadcast(:foreground_subagent_disposed, MingaAgent.SessionManager.foreground_disposal()) ::
          :ok
  @spec broadcast(:node_connected, Minga.Distribution.Events.NodeConnectedEvent.t()) :: :ok
  @spec broadcast(:node_disconnected, Minga.Distribution.Events.NodeDisconnectedEvent.t()) :: :ok
  @spec broadcast(:changeset_merged, MingaAgent.Changeset.MergedEvent.t()) :: :ok
  @spec broadcast(:changeset_budget_exhausted, MingaAgent.Changeset.BudgetExhaustedEvent.t()) ::
          :ok
  @spec broadcast(:load_user_themes, LoadUserThemesEvent.t()) :: :ok
  @spec broadcast(:agent_hook, AgentHookEvent.t()) :: :ok
  @spec broadcast(:buffer_fork_conflict, map()) :: :ok
  @spec broadcast(:file_written, FileWrittenEvent.t()) :: :ok
  @spec broadcast(:file_watcher_ready, Minga.FileWatcher.ReadyEvent.t()) :: :ok
  @spec broadcast(:extension_updates_available, Minga.Extension.UpdatesAvailableEvent.t()) :: :ok
  @spec broadcast(:extension_agent_contributions_started, map()) :: :ok
  @spec broadcast(
          :extension_deferred_batch_complete,
          Minga.Extension.DeferredBatchCompleteEvent.t()
        ) :: :ok
  @spec broadcast(:agent_mcp_servers_changed, map()) :: :ok
  @spec broadcast(:agent_tools_changed, AgentToolsChangedEvent.t()) :: :ok
  @spec broadcast(
          :inference_route_status_changed,
          MingaAgent.InferenceRoute.StatusChangedEvent.t()
        ) :: :ok
  def broadcast(topic, payload) when is_atom(topic) and is_map(payload) do
    broadcast(topic, payload, default_registry())
  end

  @spec broadcast(topic(), payload(), keyword()) :: :ok
  @spec broadcast(topic(), payload(), registry()) :: :ok
  def broadcast(topic, payload, registry_or_opts) when is_atom(topic) and is_map(payload) do
    registry = registry_from_arg(registry_or_opts)
    if registry_process?(registry), do: dispatch(registry, topic, payload)
    :ok
  end

  # ── Query ───────────────────────────────────────────────────────────────────

  @doc """
  Returns the list of pids subscribed to a topic.

  Useful for debugging and testing. Not intended for production dispatch
  (use `broadcast/2` instead).
  """
  @spec subscribers(topic()) :: [pid()]
  @spec subscribers(topic(), keyword() | registry()) :: [pid()]
  def subscribers(topic, registry_or_opts \\ default_registry()) when is_atom(topic) do
    registry = registry_from_arg(registry_or_opts)

    if registry_process?(registry) do
      Registry.lookup(registry, topic) |> Enum.map(fn {pid, _} -> pid end)
    else
      []
    end
  end

  @spec dispatch(registry(), topic(), payload()) :: :ok
  defp dispatch(registry, topic, payload) do
    Registry.dispatch(registry, topic, fn entries ->
      for {pid, _value} <- entries do
        send(pid, {:minga_event, topic, payload})
      end
    end)
  end

  @spec subscribe_topic(topic(), term(), registry()) :: :ok
  defp subscribe_topic(topic, value, registry) do
    if registry_process?(registry) do
      already? =
        Registry.lookup(registry, topic)
        |> Enum.any?(fn {pid, v} -> pid == self() and v == value end)

      unless already?, do: {:ok, _} = Registry.register(registry, topic, value)
    end

    :ok
  end

  @spec registry_from_arg(keyword() | registry()) :: registry()
  defp registry_from_arg(opts) when is_list(opts),
    do: Keyword.get(opts, :registry, default_registry())

  defp registry_from_arg(registry) when is_atom(registry), do: registry

  @spec registry_opts?(list()) :: boolean()
  defp registry_opts?(opts) do
    Keyword.keyword?(opts) and Keyword.has_key?(opts, :registry)
  end

  @spec registry_process?(term()) :: boolean()
  defp registry_process?(name) when is_atom(name), do: Process.whereis(name) != nil
  defp registry_process?(_), do: false
end
