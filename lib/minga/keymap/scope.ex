defmodule Minga.Keymap.Scope do
  @moduledoc """
  Behaviour and resolution logic for buffer-type-specific keybindings.

  A keymap scope determines which keybindings are active based on the type of
  view the user is interacting with. Think of scopes as Neovim's which-key
  groups: flat, explicit declarations of what keys do in a given context.

  ## Design rules

  The keymap follows Neovim's flat model, not Emacs's composed hierarchy.
  See AGENTS.md § "Keymap Architecture" for the full rationale. Three rules:

  1. **Keymap is the single authority.** If a key resolves through a scope
     trie, the command runs. Commands never re-check context internally.
     Don't bind a command in a scope where it shouldn't run.

  2. **Scopes are flat.** No implicit inheritance or minor-mode stacking.
     Shared bindings come in through bulk registration helpers that merge
     named binding groups at compile time. See #1278.

  3. **Derived scope.** The active scope should follow from what's on screen,
     not from a manually managed field. (Target architecture; today
     `workspace.keymap_scope` is still a field.)

  ## Built-in scopes

  * `:editor` — normal text editing (default)
  * `:agent` — agent chat view or side panel
  * `:file_tree` — file tree panel
  * `:git_status` — git status panel
  * `:picker`: a picker's query and list
  * `:prompt`: a minibuffer prompt or the `:` command line

  ## Resolution layers

  Each scope module implements this behaviour and declares its own keybindings
  as trie data. Keymap resolution walks layers in priority order:

  1. User overrides for the active scope + vim state
  2. Vim-state-specific bindings from the scope module
  3. Shared bindings that apply across all vim states for the scope
  4. `:not_found` (caller decides what to do: self-insert, passthrough, etc.)

  Global bindings (leader sequences, Ctrl+S) and the Mode FSM fallback are
  handled by the caller, not by this module.

  ## Context parameter

  The `keymap/2` callback receives a `context` keyword list. Phase 1 always
  passes `[]`. Phase 2 (#215) will pass `[filetype: :elixir]` so the editor
  scope can return filetype-specific bindings. Agent and file_tree scopes
  ignore context.
  """

  alias Minga.Keymap
  alias Minga.Keymap.Active, as: KeymapActive
  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Scope.Registry, as: ScopeRegistry

  @typedoc "Extra context for scope keymap resolution (e.g., filetype)."
  @type context :: keyword()

  @typedoc "A scope name atom. Built-ins use known atoms; extensions may contribute additional atoms."
  @type scope_name :: atom()

  @typedoc "Source that contributed registry entries."
  @type contribution_source :: :builtin | :config | {:extension, atom()}

  @typedoc "Scope registration failure reason."
  @type register_error ::
          {:duplicate_scope, scope_name(), existing_source :: contribution_source(),
           attempted_source :: contribution_source()}

  @typedoc "Vim state relevant to scope resolution."
  @type vim_state :: :normal | :insert | :input_normal | :cua

  @typedoc "A single help binding: `{key_string, description}`."
  @type help_binding :: {String.t(), String.t()}

  @typedoc "A group of help bindings with a category label."
  @type help_group :: {String.t(), [help_binding()]}

  @typedoc """
  Result of resolving a key through the scope system.

  * `{:command, atom()}` — execute this named command
  * `{:prefix, Bindings.node_t()}` — key is a prefix; more keys needed
  * `:not_found` — scope has no binding for this key
  """
  @type resolve_result ::
          {:command, atom()}
          | {:prefix, Bindings.node_t()}
          | :not_found

  # ── Behaviour callbacks ────────────────────────────────────────────────────

  @doc "Returns the atom name of this scope (e.g., `:agent`)."
  @callback name() :: scope_name()

  @doc "Returns a human-readable name for display (e.g., \"Agent\")."
  @callback display_name() :: String.t()

  @doc """
  Returns the keybinding trie for a specific vim state.

  The `context` parameter is a keyword list that phase 1 passes as `[]`.
  Phase 2 will pass `[filetype: :elixir]` for filetype-specific bindings.
  """
  @callback keymap(vim_state(), context()) :: Bindings.node_t()

  @doc """
  Returns bindings that apply regardless of vim state.

  These are checked after vim-state-specific bindings but before global
  bindings. Useful for keys like Ctrl+C (abort) that work the same in
  both normal and insert mode within a scope.
  """
  @callback shared_keymap() :: Bindings.node_t()

  @doc """
  Returns categorized help groups for the `?` help overlay.

  Each group is a `{category_label, [{key_string, description}]}` tuple.
  The `focus` parameter lets scopes return different help content depending
  on the current UI context (e.g., `:chat` vs `:file_viewer` in the agent
  scope).

  Return `[]` to indicate no help overlay is available for this scope.
  """
  @callback help_groups(focus :: atom()) :: [help_group()]

  @doc """
  Returns the shared binding groups this scope includes.

  Each entry is either a group name atom or a `{group_name, opts}` tuple
  with exclusion options. Used for introspection and documentation; the
  actual merge happens in the scope's trie-building functions.

  Optional callback. Returns `[]` by default.
  """
  @callback included_groups() :: [atom() | {atom(), keyword()}]

  @doc """
  Returns whether this scope's keys resolve only inside its own input handler (a picker, a prompt or the tasks drawer) rather than as a surface's workspace scope.

  Such a scope is never the workspace scope, so `surface_scopes/0` leaves it out. Optional; a scope without it is a surface scope.
  """
  @callback modal?() :: boolean()

  @optional_callbacks [included_groups: 0, modal?: 0]

  @doc "Called when this scope becomes active. Initialize scope-specific state."
  @callback on_enter(state :: term()) :: term()

  @doc "Called when this scope is deactivated. Clean up scope-specific state."
  @callback on_exit(state :: term()) :: term()

  # ── Registry ───────────────────────────────────────────────────────────────

  # Writes are serialized by `Minga.Keymap.Scope.Registry`, the sole writer. Reads use its published snapshot directly.

  @doc "Returns the canonical built-in scope declarations without extension contributions."
  @spec builtin_modules() :: [module()]
  def builtin_modules, do: ScopeRegistry.builtin_modules()

  @doc "Returns one snapshot of the currently registered scope declarations."
  @spec registered_declarations() :: %{scope_name() => module()}
  def registered_declarations, do: ScopeRegistry.snapshot().modules

  @doc "Registers a scope module for a source."
  @spec register(contribution_source(), module()) :: :ok | {:error, register_error()}
  def register(source, module) when is_atom(module) do
    register(source, module.name(), module)
  end

  @doc "Registers a scope name/module pair for a source."
  @spec register(contribution_source(), scope_name(), module()) ::
          :ok | {:error, register_error()}
  def register(source, name, module) when is_atom(name) and is_atom(module) do
    ScopeRegistry.register(source, name, module)
  end

  @doc "Removes one scope by name."
  @spec unregister(scope_name()) :: :ok
  def unregister(name) when is_atom(name), do: ScopeRegistry.unregister(name)

  @doc "Removes every scope contributed by a source."
  @spec unregister_source(contribution_source()) :: :ok
  def unregister_source(source), do: ScopeRegistry.unregister_source(source)

  @doc "Resets scopes to built-ins only."
  @spec reset() :: :ok
  def reset, do: ScopeRegistry.reset()

  @doc "Returns the scope module for a given scope name."
  @spec module_for(scope_name()) :: module() | nil
  def module_for(name) when is_atom(name) do
    Map.get(ScopeRegistry.snapshot().modules, name)
  end

  @doc "Returns all registered scope names."
  @spec all_scopes() :: [scope_name()]
  def all_scopes, do: Map.keys(ScopeRegistry.snapshot().modules)

  @doc "Returns the registered scopes a surface can make active: every scope except modal ones (see `c:modal?/0`)."
  @spec surface_scopes() :: [scope_name()]
  def surface_scopes do
    for {name, module} <- ScopeRegistry.snapshot().modules, not modal_module?(module), do: name
  end

  @spec modal_module?(module()) :: boolean()
  defp modal_module?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :modal?, 0) and module.modal?()
  end

  # ── Help ────────────────────────────────────────────────────────────────────

  @doc """
  Returns help groups for the given scope and focus context.

  Delegates to the scope module's `help_groups/1` callback.
  Returns `[]` if the scope is not found.
  """
  @spec help_groups(scope_name(), atom()) :: [help_group()]
  def help_groups(scope_name, focus \\ :default) do
    case module_for(scope_name) do
      nil -> []
      mod -> mod.help_groups(focus)
    end
  end

  # ── Resolution ─────────────────────────────────────────────────────────────

  @doc """
  Resolves a key through the scope's keybinding layers.

  Walks layers in priority order:
  1. User overrides for the scope + vim state (from `Keymap.Active`)
  2. Vim-state-specific bindings for the active scope
  3. Shared bindings for the active scope
  4. Returns `:not_found` if no scope binding matches

  Global bindings (leader sequences, Ctrl+S) and Mode.process fallback are
  handled by the caller, not by this function.
  """
  @spec resolve_key(scope_name(), vim_state(), Bindings.key(), context()) :: resolve_result()
  def resolve_key(scope_name, vim_state, key, context \\ []) do
    case module_for(scope_name) do
      nil -> :not_found
      mod -> resolve_through_layers(mod, scope_name, vim_state, key, context)
    end
  end

  @doc """
  Returns the keys a scope answers in a vim state as one trie: user overrides over the scope's own keys over its shared keys.

  It is built from the layers `resolve_key/4` walks, so each key in it does what pressing that key does. Which-key lists a prompt or picker's keys from it.
  """
  @spec keymap_node(scope_name(), vim_state(), context()) :: Bindings.node_t()
  def keymap_node(scope_name, vim_state, context \\ []) do
    case module_for(scope_name) do
      nil ->
        Bindings.new()

      mod ->
        mod
        |> layers(scope_name, vim_state, context)
        |> Enum.reverse()
        |> Enum.reduce(&Bindings.overlay/2)
    end
  end

  @spec resolve_through_layers(module(), scope_name(), vim_state(), Bindings.key(), context()) ::
          resolve_result()
  defp resolve_through_layers(mod, scope_name, vim_state, key, context) do
    mod
    |> layers(scope_name, vim_state, context)
    |> lookup_in_layers(key)
  end

  @doc """
  Returns the single-key commands in a scope and vim state, after user overrides.

  A key that starts a longer sequence is not a single-key command. The lookup uses the same priority as `resolve_key/4`.
  """
  @spec single_key_bindings(scope_name(), vim_state(), context()) :: [{Bindings.key(), atom()}]
  def single_key_bindings(scope_name, vim_state, context \\ []) do
    case module_for(scope_name) do
      nil -> []
      mod -> mod |> layers(scope_name, vim_state, context) |> single_key_commands()
    end
  end

  @spec single_key_commands([Bindings.node_t()]) :: [{Bindings.key(), atom()}]
  defp single_key_commands(layers) do
    layers
    |> Enum.flat_map(&first_keys/1)
    |> Enum.uniq()
    |> Enum.flat_map(fn key ->
      case lookup_in_layers(layers, key) do
        {:command, command} -> [{key, command}]
        _ -> []
      end
    end)
    |> Enum.sort()
  end

  @spec first_keys(Bindings.node_t()) :: [Bindings.key()]
  defp first_keys(trie), do: for({key, _label, _kind} <- Bindings.children(trie), do: key)

  # The keybinding layers of a scope in priority order.
  @spec layers(module(), scope_name(), vim_state(), context()) :: [Bindings.node_t()]
  defp layers(mod, scope_name, vim_state, context) do
    [
      # Layer 0: user overrides for this scope + vim state
      user_scope_trie(scope_name, vim_state, context_server(context)),
      # Layer 1: vim-state-specific bindings from the scope module
      mod.keymap(vim_state, context),
      # Layer 2: shared bindings (cross vim-state)
      mod.shared_keymap()
    ]
  end

  @spec lookup_in_layers([Bindings.node_t()], Bindings.key()) :: resolve_result()
  defp lookup_in_layers(layers, key) do
    Enum.find_value(layers, :not_found, fn trie ->
      case Bindings.lookup(trie, key) do
        :not_found -> nil
        result -> result
      end
    end)
  end

  # Reads the keymap server from the resolution context. Production callers
  # are expected to pass `EditorState.keymap_context(state)`. Setting
  # `config :minga, :strict_keymap_context, true` (e.g., in dev/test) turns
  # a missing key into a hard failure to catch forgotten threading at its
  # source. Default behavior falls back to the singleton silently so a
  # forgotten context can't crash the editor in production.
  @spec context_server(context()) :: Keymap.server()
  defp context_server(context) do
    case Keyword.fetch(context, :keymap_server) do
      {:ok, server} ->
        server

      :error ->
        if Application.get_env(:minga, :strict_keymap_context, false) do
          raise ArgumentError,
                "Scope.resolve_key/4 called without :keymap_server in context. " <>
                  "Pass EditorState.keymap_context(state)."
        else
          Keymap.default_server()
        end
    end
  end

  @spec user_scope_trie(scope_name(), vim_state(), Keymap.server()) :: Bindings.node_t()
  defp user_scope_trie(scope_name, vim_state, keymap_server) do
    KeymapActive.scope_trie(keymap_server, scope_name, vim_state)
  catch
    :exit, _ ->
      Minga.Log.warning(
        :config,
        "scope_trie unavailable for #{inspect(scope_name)}/#{inspect(vim_state)}; " <>
          "using empty overrides"
      )

      Bindings.new()
  end

  @doc """
  Resolves a key against a specific trie node (for multi-key sequences).

  Used when continuing a prefix sequence within a scope. The caller tracks
  which trie node to continue from.
  """
  @spec resolve_key_in_node(Bindings.node_t(), Bindings.key()) :: resolve_result()
  def resolve_key_in_node(node, key) do
    Bindings.lookup(node, key)
  end
end
