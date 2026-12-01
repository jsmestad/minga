defmodule MingaEditor.Extension.Sidebar do
  @moduledoc """
  Source-owned registry for extension sidebar contributions.

  Extensions register sidebar metadata once, then publish snapshots whenever their content changes. The editor render and layout paths read the cached registry state directly instead of invoking extension callbacks per frame.
  """

  use GenServer

  alias Minga.Extension.CallbackInvoker
  alias Minga.Extension.ContributionCleanup
  alias Minga.Extension.InvocationContext
  alias MingaEditor.Extension.Sidebar.Entry
  alias MingaEditor.Extension.Sidebar.Snapshot
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.SidebarWorkflow

  @table __MODULE__
  @git_status_id Entry.git_status_id()
  @reserved_builtin_ids MapSet.new(["file_tree", "observatory"])
  @default_notify MingaEditor

  @typedoc "Registry table name."
  @type table :: atom()

  @typedoc "Contribution source that owns a sidebar."
  @type source :: ContributionCleanup.contribution_source()

  @typedoc "Sidebar placement."
  @type placement :: Entry.placement()

  @typedoc "Action handler invoked through the editor action pipeline."
  @type action_handler :: Entry.action_handler()

  @typedoc "Registered sidebar entry."
  @type entry :: Entry.t()

  @typedoc "Outcome of selecting a registered sidebar."
  @type selection :: {:ok, MingaEditor.State.t()} | :unavailable | :no_action_handler

  @typedoc "Registration attributes."
  @type register_attrs :: %{
          required(:id) => String.t(),
          required(:display_name) => String.t(),
          optional(:description) => String.t(),
          optional(:placement) => placement(),
          optional(:priority) => integer(),
          optional(:preferred_width) => pos_integer(),
          optional(:visible?) => boolean(),
          optional(:focused?) => boolean(),
          optional(:semantic_kind) => String.t(),
          optional(:icon) => String.t(),
          optional(:input_handler) => module() | nil,
          optional(:action_handler) => action_handler(),
          optional(:badge_count) => non_neg_integer() | nil,
          optional(:snapshot) => Snapshot.t()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    id = Keyword.get(opts, :name, __MODULE__)
    %{id: id, start: {__MODULE__, :start_link, [opts]}, type: :worker}
  end

  @doc "Returns the default production sidebar registry table."
  @spec default_table() :: table()
  def default_table, do: @table

  @doc "Returns the sidebar registry table for a state-like value."
  @spec table_for(
          MingaEditor.Frontend.Emit.Context.t()
          | MingaEditor.RenderPipeline.Input.t()
          | MingaEditor.State.t()
        ) :: table()
  def table_for(%MingaEditor.Frontend.Emit.Context{intent: %{frame: %{sidebar_registry: table}}})
      when is_atom(table), do: table

  def table_for(%MingaEditor.RenderPipeline.Input{intent: %{frame: %{sidebar_registry: table}}})
      when is_atom(table), do: table

  def table_for(%MingaEditor.State{extension_surfaces: %{sidebar_registry: table}})
      when is_atom(table), do: table

  @doc "Registers or replaces a sidebar owned by `source`."
  @spec register(source(), register_attrs() | keyword()) :: :ok | {:error, term()}
  @spec register(table(), source(), register_attrs() | keyword()) :: :ok | {:error, term()}
  def register(source, attrs), do: register(@table, source, attrs)

  def register(table, source, attrs) when is_list(attrs) or is_map(attrs) do
    call_table(table, {:register, source, attrs})
  end

  @doc "Registers the reserved Git Status entry for its extension owner."
  @spec register_git_status(table(), {:extension, atom()}) :: :ok | {:error, term()}
  def register_git_status(table, {:extension, _name} = source) do
    call_table(table, {:register_git_status, source})
  end

  @doc "Synchronizes the registered Git Status entry with the visible panel."
  @spec sync_git_status(table(), non_neg_integer() | nil, boolean(), boolean()) ::
          :ok | {:error, term()}
  def sync_git_status(table, badge_count, focused?, install_fixture?) do
    call_table(table, {:sync_git_status, badge_count, focused?, install_fixture?})
  end

  @doc "Unregisters a sidebar when it is owned by the caller's source."
  @spec unregister(source(), String.t()) :: :ok | {:error, term()}
  @spec unregister(table(), source(), String.t()) :: :ok | {:error, term()}
  def unregister(source, id), do: unregister(@table, source, id)

  def unregister(table, source, id) when is_binary(id) do
    call_table(table, {:unregister, source, id})
  end

  @doc "Removes every sidebar owned by a source."
  @spec unregister_source(source()) :: :ok
  @spec unregister_source(table(), source()) :: :ok
  def unregister_source(source), do: unregister_source(@table, source)

  def unregister_source(table, source) do
    case call_table(table, {:unregister_source, source}) do
      :ok -> :ok
      {:error, :table_not_started} -> :ok
    end
  end

  @doc "Publishes a cached snapshot for a sidebar."
  @spec publish_snapshot(source(), String.t(), Snapshot.t() | keyword() | map()) ::
          :ok | {:error, term()}
  @spec publish_snapshot(table(), source(), String.t(), Snapshot.t() | keyword() | map()) ::
          :ok | {:error, term()}
  def publish_snapshot(source, id, snapshot), do: publish_snapshot(@table, source, id, snapshot)

  def publish_snapshot(table, source, id, snapshot) do
    call_table(table, {:publish_snapshot, source, id, snapshot})
  end

  @doc "Updates sidebar visibility."
  @spec set_visible(source(), String.t(), boolean()) :: :ok | {:error, term()}
  @spec set_visible(table(), source(), String.t(), boolean()) :: :ok | {:error, term()}
  def set_visible(source, id, visible?), do: set_visible(@table, source, id, visible?)

  def set_visible(table, source, id, visible?) when is_boolean(visible?) do
    call_table(table, {:set_visible, source, id, visible?})
  end

  @doc "Updates sidebar focus state."
  @spec set_focused(source(), String.t(), boolean()) :: :ok | {:error, term()}
  @spec set_focused(table(), source(), String.t(), boolean()) :: :ok | {:error, term()}
  def set_focused(source, id, focused?), do: set_focused(@table, source, id, focused?)

  def set_focused(table, source, id, focused?) when is_boolean(focused?) do
    call_table(table, {:set_focused, source, id, focused?})
  end

  @doc "Makes one visible left sidebar focused and clears focus from the rest."
  @spec focus_left(String.t() | nil) :: :ok | {:error, term()}
  @spec focus_left(table(), String.t() | nil) :: :ok | {:error, term()}
  def focus_left(id), do: focus_left(@table, id)

  def focus_left(table, id) when is_binary(id) or is_nil(id) do
    call_table(table, {:focus_left, id})
  end

  @doc "Returns a sidebar by id."
  @spec get(String.t()) :: entry() | nil
  @spec get(table(), String.t()) :: entry() | nil
  def get(id), do: get(@table, id)
  def get(table, id), do: lookup(table, id)

  @doc "Returns all registered sidebars ordered by priority and id."
  @spec all() :: [entry()]
  @spec all(table()) :: [entry()]
  def all, do: all(@table)

  def all(table) do
    if table_ready?(table) do
      table
      |> :ets.tab2list()
      |> Enum.map(fn {_id, entry} -> entry end)
      |> sort_entries()
    else
      []
    end
  end

  @doc "Returns visible registered sidebars ordered by priority and id."
  @spec visible() :: [entry()]
  @spec visible(table()) :: [entry()]
  def visible, do: visible(@table)
  def visible(table), do: all(table) |> Enum.filter(& &1.visible?)

  @doc "Returns the active visible left sidebar from a registry or its already-read entries."
  @spec active_left() :: entry() | nil
  @spec active_left(table() | [entry()]) :: entry() | nil
  def active_left, do: active_left(@table)

  def active_left(table) when is_atom(table), do: table |> all() |> active_left()

  def active_left(entries) when is_list(entries) do
    Enum.reduce(entries, nil, &prefer_active_sidebar/2)
  end

  @spec prefer_active_sidebar(entry(), entry() | nil) :: entry() | nil
  defp prefer_active_sidebar(%Entry{visible?: true, placement: :left} = entry, nil), do: entry

  defp prefer_active_sidebar(%Entry{visible?: true, placement: :left} = entry, active) do
    if {not entry.focused?, entry.priority, entry.id} <
         {not active.focused?, active.priority, active.id},
       do: entry,
       else: active
  end

  defp prefer_active_sidebar(%Entry{}, active), do: active

  @doc "Dispatches a semantic action through the registered action handler."
  @spec dispatch_action(table(), MingaEditor.State.t(), String.t(), String.t(), map()) ::
          MingaEditor.State.t()
  def dispatch_action(table, state, sidebar_id, action, context) do
    case get(table, sidebar_id) do
      %Entry{id: @git_status_id, source: source} ->
        SidebarWorkflow.handle_git_status_action(state, action, source)

      %Entry{} = entry ->
        case dispatch_entry_action(entry, state, action, context) do
          {:ok, new_state} -> new_state
          :unavailable -> state
          :no_action_handler -> report_missing_handler(state, sidebar_id, action)
        end

      nil ->
        state
    end
  end

  @doc "Activates the selected sidebar, or closes it if already active, only for the selected source."
  @spec select(MingaEditor.State.t(), source(), String.t()) :: selection()
  def select(state, source, id) do
    table = table_for(state)

    case get(table, id) do
      %Entry{source: ^source} = entry ->
        active? = match?(%Entry{id: ^id, source: ^source}, active_left(table))
        select_entry(entry, state, active?)

      _ ->
        :unavailable
    end
  end

  @spec select_entry(entry(), MingaEditor.State.t(), boolean()) :: selection()
  defp select_entry(%Entry{id: @git_status_id, source: source}, state, active?),
    do: SidebarWorkflow.select_git_status(state, source, active?)

  defp select_entry(%Entry{} = entry, state, active?) do
    action = if active?, do: "toggle", else: "activate"
    dispatch_entry_action(entry, state, action, %{kind: entry.semantic_kind})
  end

  @spec dispatch_entry_action(entry(), MingaEditor.State.t(), String.t(), map()) :: selection()
  defp dispatch_entry_action(%Entry{action_handler: nil}, _state, _action, _context),
    do: :no_action_handler

  defp dispatch_entry_action(%Entry{} = entry, state, action, context) do
    run_action_handler(
      entry.action_handler,
      entry.source,
      state,
      action,
      Map.put(context, :sidebar_id, entry.id)
    )
  end

  @impl true
  @spec init(keyword()) :: {:ok, table()}
  def init(opts) do
    table = Keyword.get(opts, :name, @table)
    notify = Keyword.get(opts, :notify, if(table == @table, do: @default_notify, else: false))
    create_owned_table(table)
    :persistent_term.put({__MODULE__, table, :notify}, notify)

    if table == @table do
      ContributionCleanup.register(:editor_sidebars, fn source ->
        unregister_source(table, source)
      end)
    end

    {:ok, table}
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), table()) :: {:reply, term(), table()}
  def handle_call({:register, source, attrs}, _from, table) do
    {:reply, do_register(table, source, attrs), table}
  end

  def handle_call({:register_git_status, source}, _from, table) do
    result =
      case lookup(table, @git_status_id) do
        nil -> put_entry(table, Entry.git_status(source))
        %{source: ^source} -> :ok
        %{source: other} -> {:error, {:duplicate_sidebar_id, @git_status_id, other}}
      end

    {:reply, result, table}
  end

  def handle_call({:sync_git_status, badge_count, focused?, install_fixture?}, _from, table) do
    result = sync_git_status_entry(table, badge_count, focused?, install_fixture?)
    {:reply, result, table}
  end

  def handle_call({:unregister, _source, @git_status_id}, _from, table) do
    {:reply, {:error, {:reserved_sidebar_id, @git_status_id}}, table}
  end

  def handle_call({:unregister, source, id}, _from, table) do
    {:reply, do_unregister(table, source, id), table}
  end

  def handle_call({:unregister_source, source}, _from, table) do
    {:reply, do_unregister_source(table, source), table}
  end

  def handle_call({:publish_snapshot, source, id, snapshot}, _from, table) do
    result =
      update_owned(table, source, id, fn entry ->
        Entry.publish_snapshot(entry, normalize_snapshot(snapshot))
      end)

    {:reply, result, table}
  end

  def handle_call({:set_visible, source, id, visible?}, _from, table) do
    {:reply, update_owned(table, source, id, &Entry.set_visible(&1, visible?)), table}
  end

  def handle_call({:set_focused, source, id, focused?}, _from, table) do
    {:reply, update_owned(table, source, id, &Entry.set_focused(&1, focused?)), table}
  end

  def handle_call({:focus_left, id}, _from, table) do
    focus_left_entries(table, id)
    {:reply, :ok, table}
  end

  @spec do_register(table(), source(), register_attrs() | keyword()) :: :ok | {:error, term()}
  defp do_register(table, source, attrs) do
    with {:ok, entry} <- build_entry(source, attrs),
         :ok <- reject_reserved_entry(entry),
         :ok <- reject_foreign_duplicate(table, source, entry.id) do
      put_entry(table, entry)
    end
  end

  @spec sync_git_status_entry(table(), non_neg_integer() | nil, boolean(), boolean()) ::
          :ok | {:error, :not_found}
  defp sync_git_status_entry(table, badge_count, focused?, install_fixture?) do
    case lookup(table, @git_status_id) do
      nil when is_nil(badge_count) ->
        :ok

      nil when install_fixture? ->
        fixture = Entry.git_status(:builtin)
        put_entry(table, Entry.present_git_status(fixture, true, badge_count, focused?))

      nil ->
        {:error, :not_found}

      %{source: :builtin} when is_nil(badge_count) ->
        do_unregister(table, :builtin, @git_status_id)

      entry ->
        put_entry(
          table,
          Entry.present_git_status(entry, not is_nil(badge_count), badge_count || 0, focused?)
        )
    end
  end

  @spec put_entry(table(), entry()) :: :ok
  defp put_entry(table, %Entry{id: id} = entry) do
    :ets.insert(table, {id, entry})
    notify_changed(table)
  end

  @spec do_unregister(table(), source(), String.t()) :: :ok | {:error, term()}
  defp do_unregister(table, source, id) do
    case lookup(table, id) do
      nil ->
        :ok

      %{source: ^source} ->
        :ets.delete(table, id)
        notify_changed(table)
        :ok

      %{source: other} ->
        {:error, {:owned_by, other}}
    end
  end

  @spec do_unregister_source(table(), source()) :: :ok
  defp do_unregister_source(table, source) do
    if remove_source_entries(table, source), do: notify_changed(table)
    :ok
  end

  @spec build_entry(source(), register_attrs() | keyword()) :: {:ok, entry()} | {:error, term()}
  defp build_entry(source, attrs) do
    attrs = Map.new(attrs)

    with {:ok, id} <- required_string(attrs, :id),
         {:ok, display_name} <- required_string(attrs, :display_name),
         {:ok, preferred_width} <- preferred_width(attrs),
         {:ok, placement} <- placement(attrs),
         {:ok, semantic_kind} <- semantic_kind(attrs, id),
         :ok <- validate_action_handler(source, Map.get(attrs, :action_handler)) do
      {:ok,
       %Entry{
         source: source,
         id: id,
         display_name: display_name,
         description: Map.get(attrs, :description, ""),
         placement: placement,
         priority: Map.get(attrs, :priority, 100),
         preferred_width: preferred_width,
         visible?: Map.get(attrs, :visible?, false),
         focused?: Map.get(attrs, :focused?, false),
         semantic_kind: semantic_kind,
         icon: Map.get(attrs, :icon, "sidebar.left"),
         input_handler: Map.get(attrs, :input_handler),
         action_handler: Map.get(attrs, :action_handler),
         badge_count: Map.get(attrs, :badge_count),
         snapshot: normalize_snapshot(Map.get(attrs, :snapshot, Snapshot.new()))
       }}
    end
  end

  @spec required_string(map(), atom()) :: {:ok, String.t()} | {:error, term()}
  defp required_string(attrs, key) do
    case Map.get(attrs, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, {:invalid, key}}
    end
  end

  @spec preferred_width(map()) :: {:ok, pos_integer()} | {:error, term()}
  defp preferred_width(attrs) do
    case Map.get(attrs, :preferred_width, 30) do
      value when is_integer(value) and value > 0 -> {:ok, value}
      _ -> {:error, {:invalid, :preferred_width}}
    end
  end

  @spec placement(map()) :: {:ok, placement()} | {:error, term()}
  defp placement(attrs) do
    case Map.get(attrs, :placement, :left) do
      :left -> {:ok, :left}
      other -> {:error, {:unsupported_placement, other}}
    end
  end

  @spec semantic_kind(map(), String.t()) :: {:ok, String.t()} | {:error, term()}
  defp semantic_kind(attrs, id) do
    case Map.get(attrs, :semantic_kind, "generic") do
      value when is_binary(value) and value != "" -> {:ok, value}
      nil -> {:ok, id}
      _ -> {:error, {:invalid, :semantic_kind}}
    end
  end

  @spec validate_action_handler(source(), term()) :: :ok | {:error, term()}
  defp validate_action_handler(_source, nil), do: :ok

  defp validate_action_handler({:extension, _name}, {module, function})
       when is_atom(module) and is_atom(function),
       do: :ok

  defp validate_action_handler({:extension, _name}, {module, function, extra})
       when is_atom(module) and is_atom(function) and is_list(extra),
       do: :ok

  defp validate_action_handler({:extension, _name}, handler),
    do: {:error, {:extension_action_handler_requires_mfa, handler}}

  defp validate_action_handler(_source, handler) when is_function(handler, 3), do: :ok

  defp validate_action_handler(_source, {module, function})
       when is_atom(module) and is_atom(function),
       do: :ok

  defp validate_action_handler(_source, {module, function, extra})
       when is_atom(module) and is_atom(function) and is_list(extra),
       do: :ok

  defp validate_action_handler(_source, handler), do: {:error, {:invalid_action_handler, handler}}

  @spec normalize_snapshot(Snapshot.t() | keyword() | map()) :: Snapshot.t()
  defp normalize_snapshot(%Snapshot{} = snapshot), do: snapshot
  defp normalize_snapshot(snapshot), do: Snapshot.new(snapshot)

  @spec focus_left_entries(table(), String.t() | nil) :: :ok
  defp focus_left_entries(table, id) do
    table
    |> :ets.tab2list()
    |> Enum.each(fn {entry_id, entry} ->
      focused? = entry.placement == :left and entry.visible? and entry_id == id
      :ets.insert(table, {entry_id, Entry.set_focused(entry, focused?)})
    end)

    notify_changed(table)
  end

  @spec remove_source_entries(table(), source()) :: boolean()
  defp remove_source_entries(table, source) do
    table
    |> :ets.tab2list()
    |> Enum.reduce(false, fn {id, entry}, removed? ->
      remove_source_entry(table, source, id, entry, removed?)
    end)
  end

  @spec remove_source_entry(table(), source(), String.t(), Entry.t(), boolean()) :: boolean()
  defp remove_source_entry(table, source, id, %Entry{source: source}, _removed?) do
    :ets.delete(table, id)
    true
  end

  defp remove_source_entry(_table, _source, _id, %Entry{}, removed?), do: removed?

  @spec reject_reserved_entry(entry()) :: :ok | {:error, term()}
  defp reject_reserved_entry(%Entry{id: @git_status_id}),
    do: {:error, {:reserved_sidebar_id, @git_status_id}}

  defp reject_reserved_entry(%Entry{semantic_kind: @git_status_id}),
    do: {:error, {:reserved_sidebar_kind, @git_status_id}}

  defp reject_reserved_entry(%Entry{source: source, id: id}),
    do: reject_reserved_builtin_id(source, id)

  @spec reject_reserved_builtin_id(source(), String.t()) :: :ok | {:error, term()}
  defp reject_reserved_builtin_id(:builtin, _id), do: :ok

  defp reject_reserved_builtin_id(_source, id) do
    if MapSet.member?(@reserved_builtin_ids, id) do
      {:error, {:reserved_sidebar_id, id}}
    else
      :ok
    end
  end

  @spec reject_foreign_duplicate(table(), source(), String.t()) :: :ok | {:error, term()}
  defp reject_foreign_duplicate(table, source, id) do
    case lookup(table, id) do
      nil -> :ok
      %{source: ^source} -> :ok
      %{source: other} -> {:error, {:duplicate_sidebar_id, id, other}}
    end
  end

  @spec update_owned(table(), source(), String.t(), (entry() -> entry())) ::
          :ok | {:error, term()}
  defp update_owned(table, source, id, fun) do
    case lookup(table, id) do
      nil ->
        {:error, :not_found}

      %Entry{id: @git_status_id} ->
        {:error, {:reserved_sidebar_id, @git_status_id}}

      %{source: ^source} = entry ->
        :ets.insert(table, {id, fun.(entry)})
        notify_changed(table)
        :ok

      %{source: other} ->
        {:error, {:owned_by, other}}
    end
  end

  @spec lookup(table(), String.t()) :: entry() | nil
  defp lookup(table, id) do
    if table_ready?(table) do
      case :ets.lookup(table, id) do
        [{^id, entry}] -> entry
        [] -> nil
      end
    end
  end

  @spec sort_entries([entry()]) :: [entry()]
  defp sort_entries(entries), do: Enum.sort_by(entries, &{&1.priority, &1.id})

  @spec notify_changed(table()) :: :ok
  defp notify_changed(table) do
    case table_notify_target(table) do
      false ->
        :ok

      MingaEditor ->
        if Process.whereis(MingaEditor), do: MingaEditor.render()
        :ok

      pid when is_pid(pid) ->
        send(pid, {:sidebar_changed, table})
        :ok

      name when is_atom(name) ->
        if Process.whereis(name), do: GenServer.cast(name, :render)
        :ok
    end
  end

  @spec table_notify_target(table()) :: false | pid() | atom()
  defp table_notify_target(table) do
    case :persistent_term.get({__MODULE__, table, :notify}, :missing) do
      :missing -> @default_notify
      notify -> notify
    end
  end

  @spec report_missing_handler(MingaEditor.State.t(), String.t(), String.t()) ::
          MingaEditor.State.t()
  defp report_missing_handler(state, sidebar_id, action) do
    Minga.Log.warning(
      :editor,
      "Ignored sidebar action #{inspect(action)} for #{inspect(sidebar_id)}: no action handler"
    )

    NoticeWorkflow.publish(state, "Sidebar #{sidebar_id} has no action handler")
  end

  @spec run_action_handler(action_handler(), source(), MingaEditor.State.t(), String.t(), map()) ::
          {:ok, MingaEditor.State.t()} | :unavailable
  defp run_action_handler(fun, source, state, action, context) when is_function(fun, 3) do
    returned = InvocationContext.with_source(source, fn -> fun.(state, action, context) end)
    {:ok, validate_core_action_result(returned)}
  end

  defp run_action_handler({module, function}, source, state, action, context) do
    invoke_action_mfa(source, module, function, [state, action, context], state)
  end

  defp run_action_handler({module, function, extra}, source, state, action, context) do
    invoke_action_mfa(source, module, function, [state, action, context | extra], state)
  end

  @spec invoke_action_mfa(source(), module(), atom(), [term()], MingaEditor.State.t()) ::
          {:ok, MingaEditor.State.t()} | :unavailable
  defp invoke_action_mfa({:extension, _name} = source, module, function, args, original_state) do
    case CallbackInvoker.invoke(source, module, function, args, :sidebar_action) do
      {:ok, %MingaEditor.State{} = updated_state} ->
        {:ok, updated_state}

      {:ok, returned} ->
        _failure = CallbackInvoker.invalid_return(source, module, function, returned)
        {:ok, original_state}

      {:error, {:source_unavailable, _source, _module, _function, _reason}} ->
        :unavailable

      {:error, _failure} ->
        {:ok, original_state}
    end
  end

  defp invoke_action_mfa(source, module, function, args, _original_state) do
    result = InvocationContext.with_source(source, fn -> apply(module, function, args) end)
    {:ok, validate_core_action_result(result)}
  end

  @spec validate_core_action_result(term()) :: MingaEditor.State.t()
  defp validate_core_action_result(%MingaEditor.State{} = updated_state), do: updated_state

  defp validate_core_action_result(returned) do
    raise ArgumentError, "sidebar action returned invalid state: #{inspect(returned)}"
  end

  @spec call_table(table(), term()) :: term()
  defp call_table(nil, _message) do
    raise ArgumentError,
          "No sidebar registry configured. Pass sidebar_registry: table to MingaEditor.State.ExtensionSurfaces.new/1."
  end

  defp call_table(table, message) do
    case Process.whereis(table) do
      nil -> {:error, :table_not_started}
      _pid -> GenServer.call(table, message)
    end
  end

  @spec table_ready?(table()) :: boolean()
  defp table_ready?(table), do: :ets.whereis(table) != :undefined

  @spec create_owned_table(table()) :: :ok
  defp create_owned_table(table) do
    :ets.new(table, [:named_table, :set, :protected, read_concurrency: true])
    :ok
  end
end
