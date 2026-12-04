defmodule MingaEditor.ResultListWorkflow do
  @moduledoc "Opens exported picker buffers and applies actions to their captured rows."

  alias Minga.Buffer
  alias Minga.Mode.VisualState
  alias MingaEditor.{BufferActivation, Commands, WindowFocus}
  alias MingaEditor.Commands.{BufferManagement, InlineAsk, Movement}
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.HugeFile
  alias MingaEditor.Quickfix
  alias MingaEditor.ResultList
  alias MingaEditor.UI.Picker.{FilesystemCandidate, ProjectFileCandidate}
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.{ActMenu, ActMenuWorkflow, NoticeWorkflow}
  alias MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.BufferLifecycle
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Session
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.UI.Picker.MatchEffect
  alias MingaEditor.Window

  @type source :: {Window.id(), pid(), non_neg_integer(), non_neg_integer(), non_neg_integer()}
  @type action :: :open | :splits | :ask | :quickfix | :copy
  @type applied :: {State.t(), :ok | {:error, String.t()}}
  @typep placement :: :open | :splits
  @typep anchor :: {Tab.id() | nil, Window.id(), pid() | nil}
  @typep destination ::
           {pid(), {non_neg_integer(), SessionState.position()} | nil, :existing | :started}

  @typep unavailable :: {:unavailable, State.t()}
  @opaque batch :: %{
            id: reference(),
            anchor: anchor(),
            kind: ResultList.kind(),
            placement: placement(),
            entries: [ResultList.entry()],
            last: destination() | nil,
            failures: non_neg_integer(),
            outcome: Outcome.t() | nil
          }

  @doc "Opens a read-only buffer with one document line per source result."
  @spec export(State.t(), ResultList.t(), String.t()) :: applied()
  def export(state, list, content) when is_binary(content) do
    name = ResultList.name(list)

    case DynamicSupervisor.start_child(
           Minga.Buffer.Supervisor,
           {Buffer,
            buffer_name: name,
            buffer_type: :nofile,
            content: content,
            read_only: true,
            options_server: state.interaction.options_server}
         ) do
      {:ok, buffer} ->
        lifecycle =
          BufferLifecycle.retain_result_list(
            state.buffer_lifecycle,
            buffer,
            Buffer.version(buffer),
            list
          )

        next =
          %{state | buffer_lifecycle: lifecycle}
          |> leave_selection()
          |> BufferRegistry.register_buffer(buffer, name)
          |> publish_locations(list, buffer)
          |> NoticeWorkflow.publish(
            "#{ResultList.size(list)} results · #{ResultList.origin(list)}"
          )

        {next, :ok}

      {:error, _reason} ->
        message = "Could not open #{name}"
        {NoticeWorkflow.publish(state, message), {:error, message}}
    end
  end

  @doc "Queues captured destinations for one open per Editor mailbox turn."
  @spec open_all(State.t(), ResultList.t(), Outcome.t()) :: State.t()
  def open_all(state, list, outcome) do
    start_open(state, ResultList.kind(list), ResultList.entries(list), :open, outcome)
  end

  @doc "Processes one captured result without taking focus from a replacement pane or picker."
  @spec continue_open(State.t(), reference()) :: {:waiting | :finished, State.t()}
  def continue_open(state, id) do
    case state.buffer_lifecycle.result_open do
      %{id: ^id} = batch -> continue_owned_open(state, batch)
      _stale -> {:waiting, state}
    end
  end

  @doc "Returns the active result-buffer identity, if the focused window displays one."
  @spec focused(State.t()) :: {Window.id(), pid(), non_neg_integer(), ResultList.t()} | nil
  def focused(%State{buffer_lifecycle: %{result_lists: lists}}) when map_size(lists) == 0, do: nil

  def focused(state) do
    with %Window{id: window, content: {:buffer, buffer}} <-
           SessionState.active_window_struct(state.workspace),
         {version, list} <- BufferLifecycle.result_list(state.buffer_lifecycle, buffer) do
      {window, buffer, version, list}
    else
      _not_a_list -> nil
    end
  end

  @doc "Closes this view without retiring a result buffer still shown in another pane."
  @spec close(State.t()) :: State.t()
  def close(state) do
    case focused(state) do
      {window, buffer, _, _list} ->
        close_result_view(state, window, buffer)

      nil ->
        state
    end
  end

  @spec close_result_view(State.t(), Window.id(), pid()) :: State.t()
  defp close_result_view(state, window, buffer) do
    if Enum.any?(state.workspace.windows.map, fn
         {id, %Window{content: {:buffer, ^buffer}}} -> id != window
         _other -> false
       end) do
      Movement.execute(state, :window_close)
    else
      BufferManagement.execute(state, :kill_buffer)
    end
  end

  @doc "Opens one explicit result row. A stale window or row does not fall back to the cursor."
  @spec visit_row(State.t(), Window.id(), pid(), non_neg_integer()) :: State.t()
  def visit_row(state, window, buffer, row) do
    with {^window, ^buffer, version, list} <- focused(state),
         ^version <- Buffer.version(buffer),
         [entry] <- ResultList.entries(list, row, row) do
      case open_target(state, ResultList.kind(list), entry) do
        {:ok, next} ->
          quickfix = Quickfix.visit(next.interaction.quickfix, {:result_list, buffer}, row)
          put_result_quickfix(next, quickfix)

        {:unavailable, retained} ->
          NoticeWorkflow.publish(retained, "Could not open this result")
      end
    else
      _stale -> state
    end
  end

  @spec put_result_quickfix(State.t(), Quickfix.t()) :: State.t()
  defp put_result_quickfix(state, quickfix) do
    before = state.interaction.quickfix
    state = State.put_quickfix(state, quickfix)

    if quickfix == before do
      state
    else
      %{state | shell_runtime: Runtime.clear_quickfix_selection(state.shell_runtime)}
    end
  end

  @doc "Visits the current result without closing the exported buffer."
  @spec visit_cursor(State.t()) :: State.t()
  def visit_cursor(state) do
    case focused(state) do
      {window, buffer, _version, _list} ->
        visit_row(state, window, buffer, elem(Buffer.cursor(buffer), 0))

      nil ->
        state
    end
  end

  @doc "Visits a captured location in its exact file without falling through to a different row."
  @spec open_location(State.t(), Quickfix.entry()) :: {:ok, State.t()} | unavailable()
  def open_location(state, {_path, _position, {kind, _target}} = location)
      when kind in [:captured_file, :picker_file],
      do: open_target(state, :locations, {location, ""})

  @doc "Presents the act menu on one row or the existing Vim selection."
  @spec open_menu(State.t(), Minga.RenderModel.UI.ActMenu.anchor() | nil, ActMenu.file_source()) ::
          State.t() | :not_a_list
  def open_menu(state, anchor, {window, buffer, version, {row, _byte}}) do
    case focused(state) do
      {^window, ^buffer, ^version, list} ->
        {first, last} = selection_rows(state, row)
        present_menu(state, anchor, {window, buffer, version, first, last}, list)

      _not_a_list ->
        :not_a_list
    end
  end

  @spec present_menu(
          State.t(),
          Minga.RenderModel.UI.ActMenu.anchor() | nil,
          source(),
          ResultList.t()
        ) :: State.t()
  defp present_menu(state, anchor, {_, _, _, first, last} = source, list) do
    if last < ResultList.size(list) do
      count = last - first + 1
      title = "Selection · #{count} of #{ResultList.size(list)} in #{ResultList.name(list)}"
      singular = if ResultList.kind(list) == :files, do: "file", else: "location"
      noun = if count == 1, do: singular, else: singular <> "s"
      lead = [choice("↩", "Open #{count} #{noun}", :open)]

      rows = [
        choice("v", "Open #{count} in splits", :splits),
        choice("a", "Ask Minga about #{count} #{noun}", :ask),
        choice("Q", "Send #{count} to quickfix", :quickfix),
        choice("p", "Copy #{count} paths", :copy)
      ]

      ActMenuWorkflow.replace(
        state,
        ActMenu.new(title, :neutral, anchor, {:result_list, source}, lead, rows)
      )
    else
      state
    end
  end

  @spec choice(String.t(), String.t(), action()) :: ActMenu.choice()
  defp choice(key, label, action),
    do: {"This selection", key, label, "", "", false, {:result_list, action}}

  @spec selection_rows(State.t(), non_neg_integer()) :: {non_neg_integer(), non_neg_integer()}
  defp selection_rows(
         %State{
           workspace: %{
             editing: %{mode: mode, mode_state: %VisualState{visual_anchor: {first, _}}}
           }
         },
         row
       )
       when mode in [:visual, :visual_line, :visual_block],
       do: {min(first, row), max(first, row)}

  defp selection_rows(_state, row), do: {row, row}

  @doc "Applies an action only if the original buffer still owns the offered rows."
  @spec choose(State.t(), source(), action()) :: State.t()
  def choose(state, {window, buffer, version, first, last} = source, action) do
    with {^window, ^buffer, ^version, list} <- focused(state),
         ^version <- Buffer.version(buffer),
         [_ | _] = entries <- ResultList.entries(list, first, last) do
      run_action(state, source, list, entries, action)
    else
      _stale -> NoticeWorkflow.publish(state, "The result list changed. Open the act menu again.")
    end
  end

  @spec run_action(State.t(), source(), ResultList.t(), [ResultList.entry()], action()) ::
          State.t()
  defp run_action(state, _source, list, entries, placement) when placement in [:open, :splits],
    do: start_open(leave_selection(state), ResultList.kind(list), entries, placement, nil)

  defp run_action(state, _source, list, entries, :quickfix) do
    selection =
      ResultList.new(ResultList.kind(list), "#{ResultList.name(list)} selection", entries)

    send_to_quickfix(leave_selection(state), selection)
  end

  defp run_action(state, _source, _list, entries, :copy) do
    Minga.Clipboard.write_async(Enum.map_join(entries, "\n", fn {{path, _, _}, _} -> path end))
    NoticeWorkflow.publish(state, "Copied #{length(entries)} paths")
  end

  defp run_action(state, {_, buffer, _, first, last}, _list, entries, :ask) do
    details = Enum.map_join(entries, "\n", fn {target, _} -> location_text(target) end)

    InlineAsk.open_with_context(
      state,
      buffer,
      last,
      {first, last},
      "The selected results are:\n" <> details
    )
  end

  @spec leave_selection(State.t()) :: State.t()
  defp leave_selection(state) do
    if Minga.Editing.selecting?(state) do
      %{state | workspace: SessionState.transition_mode(state.workspace, :normal)}
    else
      state
    end
  end

  @spec location_text(Quickfix.entry()) :: String.t()
  defp location_text({path, {row, col}, _target}), do: "#{path}:#{row + 1}:#{col + 1}"

  @doc "Replaces the shared quickfix list with the captured rows and shows them in the quickfix drawer."
  @spec send_to_quickfix(State.t(), ResultList.t()) :: State.t()
  def send_to_quickfix(state, list) do
    root = SessionState.project_root(state.workspace)
    rows = ResultList.quickfix_rows(list)

    QuickfixDrawerWorkflow.show(
      state,
      Quickfix.replace(:captured, ResultList.origin(list), rows, root)
    )
  end

  @spec publish_locations(State.t(), ResultList.t(), pid()) :: State.t()
  defp publish_locations(state, list, buffer) do
    case ResultList.kind(list) do
      :locations ->
        State.put_quickfix(
          state,
          Quickfix.replace(
            {:result_list, buffer},
            ResultList.origin(list),
            ResultList.quickfix_rows(list),
            SessionState.project_root(state.workspace)
          )
        )

      :files ->
        state
    end
  end

  @spec start_open(
          State.t(),
          ResultList.kind(),
          [ResultList.entry()],
          placement(),
          Outcome.t() | nil
        ) ::
          State.t()
  defp start_open(state, kind, entries, placement, outcome) do
    case state.buffer_lifecycle.result_open do
      nil -> :ok
      previous -> MatchEffect.finish_open(state, previous.outcome, {:stale, :replaced})
    end

    queue_open(state, %{
      id: make_ref(),
      anchor: open_anchor(state),
      kind: kind,
      entries: entries,
      placement: placement,
      last: nil,
      failures: 0,
      outcome: outcome
    })
  end

  @spec queue_open(State.t(), batch()) :: State.t()
  defp queue_open(state, batch) do
    send(self(), {:result_list_open_next, batch.id})
    %{state | buffer_lifecycle: BufferLifecycle.put_result_open(state.buffer_lifecycle, batch)}
  end

  @spec open_anchor(State.t()) :: anchor()
  defp open_anchor(state) do
    tab = Runtime.active_tab(state.shell_runtime)
    {tab && tab.id, state.workspace.windows.active, state.workspace.buffers.active}
  end

  @spec continue_owned_open(State.t(), batch()) :: {:waiting | :finished, State.t()}
  defp continue_owned_open(state, batch) do
    cond do
      not open_admitted?(state, batch) ->
        {:waiting, clear_open(state)}

      batch.anchor == open_anchor(state) and
        state.shell_runtime.state.modal == :none and ActMenuWorkflow.current(state) == nil ->
        open_batch_entry(state, batch)

      true ->
        {:finished, finish_open(state, batch, {:stale, :origin_changed})}
    end
  end

  @spec open_admitted?(State.t(), batch()) :: boolean()
  defp open_admitted?(_state, %{outcome: nil}), do: true

  defp open_admitted?(state, %{outcome: %Outcome{request: %{id: id}}}),
    do: EffectScheduler.admitted?(state.effect_scheduler, id)

  @spec open_batch_entry(State.t(), batch()) :: {:waiting | :finished, State.t()}
  defp open_batch_entry(state, %{entries: []} = batch) do
    {done, failures} = apply_final_destination(state, batch)

    if failures == 0 do
      {:finished, finish_open(done, batch, {:completed, :opened})}
    else
      message = "Could not open #{failures} results"
      next = NoticeWorkflow.publish(done, message)
      {:finished, finish_open(next, batch, {:failed, message})}
    end
  end

  defp open_batch_entry(state, %{entries: [entry | rest], placement: :open} = batch) do
    case prepare_target(state, batch.kind, entry) do
      {:ok, destination} ->
        stage_destination(state, %{batch | entries: rest}, destination)

      {:unavailable, retained} ->
        next_entry(retained, %{batch | entries: rest, failures: batch.failures + 1})
    end
  end

  defp open_batch_entry(state, %{entries: [entry | rest], placement: :splits} = batch) do
    pane = state.workspace.windows.next_id

    with {:ok, focused} <-
           WindowFocus.focus_result(Movement.execute(state, :split_vertical), pane),
         {:ok, destination} <- prepare_target(state, batch.kind, entry),
         {:ok, opened} <- present_destination(focused, destination, :pane, state) do
      next_entry(opened, %{batch | entries: rest, anchor: open_anchor(opened)})
    else
      {:unavailable, retained} ->
        next_entry(retained, %{batch | entries: rest, failures: batch.failures + 1})

      {:error, _reason} ->
        message = "Could not create a split for this result"

        {:finished,
         finish_open(NoticeWorkflow.publish(state, message), batch, {:failed, message})}
    end
  end

  @spec stage_destination(State.t(), batch(), destination()) :: {:waiting | :finished, State.t()}
  defp stage_destination(state, batch, {buffer, _point, _origin} = destination) do
    if file_pane?(state) do
      next_entry(BufferRegistry.retain_open_file(state, buffer), %{batch | last: destination})
    else
      # Establish the file tab before adopting other files. A home or agent view cannot own them.
      case present_destination(state, destination, :default) do
        {:ok, next} -> next_entry(next, %{batch | anchor: open_anchor(next), last: destination})
        {:unavailable, retained} -> next_entry(retained, %{batch | failures: batch.failures + 1})
      end
    end
  end

  @spec file_pane?(State.t()) :: boolean()
  defp file_pane?(state) do
    case SessionState.active_window_struct(state.workspace) do
      %Window{content: {:buffer, _}} ->
        # A preview can show a real buffer on the home without creating a file tab.
        case Runtime.traditional_tab_bar(state.shell_runtime) do
          %TabBar{active_id: nil} -> false
          _ -> true
        end

      _not_a_file ->
        false
    end
  end

  @spec next_entry(State.t(), batch()) :: {:waiting | :finished, State.t()}
  defp next_entry(state, %{entries: []} = batch), do: open_batch_entry(state, batch)
  defp next_entry(state, batch), do: {:waiting, queue_open(state, batch)}

  @spec apply_final_destination(State.t(), batch()) :: {State.t(), non_neg_integer()}
  defp apply_final_destination(state, %{last: nil, failures: failures}), do: {state, failures}

  defp apply_final_destination(state, %{last: destination, failures: failures}) do
    case present_destination(state, destination, :default) do
      {:ok, next} -> {next, failures}
      {:unavailable, retained} -> {retained, failures + 1}
    end
  end

  @spec finish_open(State.t(), batch(), Outcome.value()) :: State.t()
  defp finish_open(state, batch, value) do
    next = clear_open(state)
    MatchEffect.finish_open(next, batch.outcome, value)
    next
  end

  @spec clear_open(State.t()) :: State.t()
  defp clear_open(state),
    do: %{state | buffer_lifecycle: BufferLifecycle.put_result_open(state.buffer_lifecycle, nil)}

  @spec start_file_buffer(State.t(), String.t()) :: {:ok, pid()} | {:error, term()}
  defp start_file_buffer(state, path) do
    Commands.start_buffer(path, state.interaction.options_server,
      events_registry: state.extension_surfaces.events_registry,
      history_attribution: :caller_managed
    )
  end

  @spec open_target(State.t(), ResultList.kind(), ResultList.entry()) ::
          {:ok, State.t()} | unavailable()
  defp open_target(state, kind, entry) do
    with {:ok, destination} <- prepare_target(state, kind, entry) do
      present_destination(state, destination, :default)
    end
  end

  @spec prepare_target(State.t(), ResultList.kind(), ResultList.entry()) ::
          {:ok, destination()} | unavailable()
  defp prepare_target(state, kind, {{path, position, target}, _description}) do
    with {:ok, ^path} <- current_path(path, target),
         {:ok, buffer, origin} <- acquire_target(state, kind, path) do
      case resolve_point(buffer, kind, position, target) do
        {:ok, point} -> {:ok, {buffer, point, origin}}
        {:error, _reason} -> reject_destination(state, buffer, origin)
      end
    else
      _missing_or_changed -> {:unavailable, state}
    end
  catch
    :exit, _closed -> {:unavailable, state}
  end

  @spec acquire_target(State.t(), ResultList.kind(), String.t()) ::
          {:ok, pid(), :existing | :started} | {:error, term()}
  defp acquire_target(state, :files, path) do
    with {:ok, buffer} <- start_file_buffer(state, path), do: {:ok, buffer, :existing}
  end

  defp acquire_target(state, :locations, path) do
    options = state.interaction.options_server

    case HugeFile.oversize(path, HugeFile.limit(options)) do
      :ok ->
        opts =
          [options_server: options, history_attribution: :caller_managed] ++
            Session.swap_opts(state.session)

        Buffer.acquire_file(path, state.extension_surfaces.events_registry, opts)

      {:refuse, _, _} ->
        {:error, :file_too_large}
    end
  end

  @spec resolve_point(pid(), ResultList.kind(), SessionState.position(), Quickfix.destination()) ::
          {:ok, {non_neg_integer(), SessionState.position()} | nil} | {:error, term()}
  defp resolve_point(_buffer, :files, _position, {:picker_file, _candidate}), do: {:ok, nil}

  defp resolve_point(buffer, :locations, position, target) do
    with {:ok, version} <- target_version(buffer, target),
         {:ok, ^position} <- Buffer.resolve_position_if_version(buffer, version, position) do
      {:ok, {version, position}}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  @spec target_version(pid(), Quickfix.destination()) ::
          {:ok, non_neg_integer()} | {:error, :stale}
  defp target_version(buffer, {:picker_file, _candidate}), do: {:ok, Buffer.version(buffer)}

  defp target_version(buffer, {:captured_file, {fingerprint, observed}}) do
    case observed do
      {^buffer, version} -> Buffer.version_for_content(buffer, fingerprint, version)
      _different_buffer -> Buffer.version_for_content(buffer, fingerprint, nil)
    end
  end

  @spec present_destination(State.t(), destination(), :default | :pane) ::
          {:ok, State.t()} | unavailable()
  defp present_destination(state, destination, placement),
    do: present_destination(state, destination, placement, state)

  @spec present_destination(State.t(), destination(), :default | :pane, State.t()) ::
          {:ok, State.t()} | unavailable()
  defp present_destination(state, {buffer, point, origin}, placement, rejected) do
    case move_to_point(buffer, point) do
      :ok ->
        opened =
          if placement == :pane or file_pane?(state) do
            next = BufferRegistry.retain_open_file(state, buffer)
            buffers = Buffers.switch_to_pid(next.workspace.buffers, buffer)
            BufferActivation.activate(next, buffers, replace_window_content?: true)
          else
            BufferRegistry.add_buffer(state, buffer, context: :open)
          end

        case SessionState.active_window_struct(opened.workspace) do
          %Window{content: {:buffer, ^buffer}} -> {:ok, opened}
          _unshown -> reject_destination(rejected, buffer, origin)
        end

      {:error, _reason} ->
        reject_destination(rejected, buffer, origin)
    end
  catch
    :exit, _closed -> reject_destination(rejected, buffer, origin)
  end

  @spec reject_destination(State.t(), pid(), :existing | :started) :: unavailable()
  defp reject_destination(state, _buffer, :existing), do: {:unavailable, state}

  defp reject_destination(state, buffer, :started) do
    if BufferRegistry.buffer_tracked?(state, buffer) do
      {:unavailable, state}
    else
      case Buffer.close_if_clean(buffer) do
        {:error, :unsaved_changes} ->
          {:unavailable, BufferRegistry.retain_unplaced_file(state, buffer)}

        {:error, reason} ->
          Minga.Log.warning(
            :editor,
            "Could not release rejected result buffer: #{inspect(reason)}"
          )

          {:unavailable, BufferRegistry.retain_unplaced_file(state, buffer)}

        _closed ->
          {:unavailable, state}
      end
    end
  end

  @spec move_to_point(pid(), {non_neg_integer(), SessionState.position()} | nil) ::
          :ok | {:error, term()}
  defp move_to_point(_buffer, nil), do: :ok

  defp move_to_point(buffer, {version, position}) do
    with {:ok, ^position} <- Buffer.move_to_if_version(buffer, version, position), do: :ok
  end

  @spec current_path(String.t(), Quickfix.destination()) :: {:ok, String.t()} | {:error, term()}
  defp current_path(path, {:captured_file, _observation}), do: {:ok, path}

  defp current_path(_path, {:picker_file, %ProjectFileCandidate{} = candidate}),
    do: ProjectFileCandidate.resolve(candidate)

  defp current_path(_path, {:picker_file, %FilesystemCandidate{} = candidate}),
    do: FilesystemCandidate.resolve_file(candidate)
end
