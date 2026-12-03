defmodule MingaEditor.Input do
  @moduledoc """
  Key input dispatch infrastructure.

  The active shell supplies two ordered handler lists:

  1. **Overlay handlers** — modal UI overlays (picker, completion,
     conflict prompt) that take priority over everything and run before
     the active surface.

  2. **Surface handlers** — scope-specific dispatch (Scoped), global
     bindings (Ctrl+S, Ctrl+Q), and the mode FSM (vim normal/insert/
     visual). These live inside the active surface and are called
     after overlays pass through.
  """

  alias MingaEditor.Input.AgentHelp
  alias MingaEditor.Input.ActMenu
  alias MingaEditor.Input.AgentNav
  alias MingaEditor.Input.AgentPanel
  alias MingaEditor.Input.Completion
  alias MingaEditor.Input.ConflictPrompt
  alias MingaEditor.Input.EmptyState
  alias MingaEditor.Input.GitStatus
  alias MingaEditor.Input.GlobalBindings
  alias MingaEditor.Input.Hover
  alias MingaEditor.Input.InlineAsk
  alias MingaEditor.Input.InlineEdit
  alias MingaEditor.Input.Interrupt
  alias MingaEditor.Input.MentionCompletion
  alias MingaEditor.Input.OperationCancellation
  alias MingaEditor.Input.OutputDrawer
  alias MingaEditor.Input.Picker
  alias MingaEditor.Input.Popup
  alias MingaEditor.Input.Prompt
  alias MingaEditor.Input.Queue
  alias MingaEditor.Input.RecoveryNotice
  alias MingaEditor.Input.ResultList
  alias MingaEditor.Input.Scoped
  alias MingaEditor.Input.Sidebar
  alias MingaEditor.Input.SignatureHelp
  alias MingaEditor.Input.SubagentPeek
  alias MingaEditor.Input.TaskReview
  alias MingaEditor.Input.TasksDrawer
  alias MingaEditor.Input.DiagnosticsDrawer
  alias MingaEditor.Input.QuickfixDrawer
  alias MingaEditor.Input.ToolApproval
  alias MingaEditor.Input.WhichKey

  @typedoc "Source that contributed registry entries."
  @type contribution_source :: :builtin | :config | {:extension, atom()}

  @type handler_entry :: {module(), contribution_source(), integer()}

  @typedoc "Input handler paired with its authoritative contribution source."
  @type sourced_handler :: {module(), contribution_source()}

  @typedoc "Input handler dispatched by the active shell."
  @type dispatch_handler :: module() | sourced_handler()

  alias MingaEditor.Input.HandlerRegistry

  # MingaEditor.Input.CUA.SpaceTarget.resolve/1 mirrors the order in which these handlers claim SPC.
  # Update it when a handler that claims SPC is added, removed, or moved.
  @builtin_surface_handlers [
    {MentionCompletion, 10},
    # The drawer answers the task it selects, so it runs ahead of the conversation's approval keys.
    {TasksDrawer, 15},
    {DiagnosticsDrawer, 15},
    {QuickfixDrawer, 15},
    {OutputDrawer, 15},
    {SubagentPeek, 16},
    {TaskReview, 17},
    {ResultList, 18},
    {ToolApproval, 20},
    {Queue, 35},
    {AgentPanel, 40},
    {Sidebar, 45},
    {EmptyState, 50},
    {GitStatus, 60},
    {Popup, 80},
    {MingaEditor.Input.CUA.TUISpaceLeader, 90},
    {Scoped, 100},
    {GlobalBindings, 120},
    # Last surface handler: agent chat navigation consumes keys the chat does
    # not own, so editor-wide chords must already have had their turn.
    {AgentNav, 130},
    {RecoveryNotice, 135}
  ]

  @builtin_handler_entries (for {module, priority} <- @builtin_surface_handlers do
                              {module, :builtin, priority}
                            end)

  @doc "Returns the built-in handler entries. Used by `HandlerRegistry` on init."
  @spec builtin_handler_entries() :: [handler_entry()]
  def builtin_handler_entries, do: @builtin_handler_entries

  @doc """
  Returns interactive transient handlers in precedence order above the active surface.

  Exclusive modals and completion run first, followed by focused hover, signature help, and finally operation cancellation. Which-key sits above the prompt and the picker: a leader sequence never runs under them, and the prompt or picker keys the mode pill opens over them get the key first (esc closes only the panel). If none consumes the key, the Editor delegates to the active surface.
  """
  @spec overlay_handlers() :: [module()]
  def overlay_handlers do
    [
      Interrupt,
      ConflictPrompt,
      ActMenu,
      InlineEdit,
      InlineAsk,
      Completion,
      WhichKey,
      Prompt,
      Picker,
      AgentHelp,
      Hover,
      SignatureHelp,
      OperationCancellation
    ]
  end

  @doc "Registers an input handler for the surface stack."
  @spec register_handler(contribution_source(), module(), keyword()) :: :ok
  def register_handler(source, module, opts \\ []) when is_atom(module) and is_list(opts) do
    Minga.Extension.ContributionCleanup.register(:input_handlers, &__MODULE__.unregister_source/1)
    HandlerRegistry.register(source, module, opts)
  end

  @doc "Removes every input handler contributed by a source."
  @spec unregister_source(contribution_source()) :: :ok
  def unregister_source(:builtin), do: :ok

  def unregister_source(source) do
    HandlerRegistry.unregister_source(source)
  end

  @doc "Resets the surface handler registry to built-ins only."
  @spec reset_handlers() :: :ok
  def reset_handlers do
    HandlerRegistry.reset()
  end

  @doc """
  Returns the editor-level handlers for buffer editing.

  These handle scope-specific dispatch, global bindings, and the
  editing model's key handler. The last handler in the list is
  determined by the active editing model: `ModeFSM` for vim,
  `CUA.Dispatch` for CUA.
  """
  @spec surface_handlers() :: [module()]
  def surface_handlers do
    surface_handlers(%{editing_model: Minga.Editing.active_model()})
  end

  @doc """
  Returns the surface handlers for the given editor state.

  The editing model is read from `state.editing_model` to determine
  whether the bottom-of-stack handler is ModeFSM (vim) or CUA.Dispatch.
  """
  @spec surface_handlers(map()) :: [module()]
  def surface_handlers(state) do
    state
    |> surface_handler_entries()
    |> Enum.map(fn {module, _source} -> module end)
  end

  @doc "Returns surface handlers paired with their authoritative contribution sources."
  @spec surface_handler_entries(map()) :: [sourced_handler()]
  def surface_handler_entries(state) do
    bottom_handler = editing_dispatch_handler(state)
    Enum.concat(registered_surface_handler_entries(), [{bottom_handler, :builtin}])
  end

  @doc """
  Returns the appropriate bottom-of-stack dispatch handler for the
  active editing model. Each model owns its own handler module via the
  `Minga.Editing.Model.dispatch_handler/0` callback; adding a new model
  requires no changes here.
  """
  @spec editing_dispatch_handler(map()) :: module()
  def editing_dispatch_handler(%MingaEditor.RenderPipeline.Input{
        intent: %{frame: %{editing_model: :cua}}
      }),
      do: MingaEditor.Input.CUA.Dispatch

  def editing_dispatch_handler(%MingaEditor.RenderPipeline.Input{
        intent: %{frame: %{editing_model: :vim}}
      }),
      do: MingaEditor.Input.ModeFSM

  def editing_dispatch_handler(%MingaEditor.RenderPipeline.Input{}), do: raise(ArgumentError)

  def editing_dispatch_handler(state) do
    Minga.Editing.active_model(state).dispatch_handler()
  end

  @doc """
  Returns true when the editing model is mid-sequence and should receive
  the next key before any handler-specific dispatch runs.

  For vim: leader key sequences, pending `g` prefix, operator-pending
  mode, and command-line mode. For CUA: always false (no multi-key
  sequences). Used by AgentPanel and FileTreeHandler to decide whether
  to delegate directly to the bottom-of-stack dispatch handler.
  """
  @spec key_sequence_pending?(MingaEditor.State.t()) :: boolean()
  def key_sequence_pending?(state) do
    Minga.Editing.key_sequence_pending?(state)
  end

  @spec registered_surface_handler_entries() :: [sourced_handler()]
  defp registered_surface_handler_entries do
    HandlerRegistry.snapshot()
  end

  # ── Modifier constants ───────────────────────────────────────────────────

  @doc "Keyboard modifier flag for Ctrl."
  @spec mod_ctrl() :: non_neg_integer()
  def mod_ctrl, do: 0x02

  @doc "Keyboard modifier flag for Alt/Option."
  @spec mod_alt() :: non_neg_integer()
  def mod_alt, do: 0x04
end
