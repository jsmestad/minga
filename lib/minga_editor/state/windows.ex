defmodule MingaEditor.State.Windows do
  @moduledoc """
  Groups window-related fields from EditorState.

  Tracks the window tree layout, the map of window structs, the active
  window id, and the next available window id for splits.
  """

  alias Minga.Buffer.CursorShift
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  @type t(window) :: %__MODULE__{
          tree: WindowTree.t() | nil,
          map: %{Window.id() => window},
          active: Window.id(),
          next_id: Window.id()
        }

  @type t :: t(Window.t())

  defstruct tree: nil,
            map: %{},
            active: 1,
            next_id: 2

  @doc "Builds an exact window container from explicit owner fields."
  @spec new(WindowTree.t() | nil, Window.id(), Window.id(), %{Window.id() => window}) :: t(window)
        when window: term()
  def new(tree, active, next_id, map) when is_map(map) do
    %__MODULE__{tree: tree, active: active, next_id: next_id, map: map}
  end

  @doc "Returns the active window struct, or nil if no windows are initialized."
  @spec active_struct(t(window)) :: window | nil when window: term()
  def active_struct(%__MODULE__{map: windows, active: id}) do
    Map.get(windows, id)
  end

  @doc "Returns true if the window tree contains a split."
  @spec split?(t(window)) :: boolean() when window: term()
  def split?(%__MODULE__{tree: nil}), do: false
  def split?(%__MODULE__{tree: {:leaf, _}}), do: false
  def split?(%__MODULE__{tree: {:split, _, _, _, _}}), do: true

  @doc "Replaces the window layout tree."
  @spec set_tree(t(window), WindowTree.t() | nil) :: t(window) when window: term()
  def set_tree(%__MODULE__{} = windows, tree) do
    %{windows | tree: tree}
  end

  @doc "Sets the active window id."
  @spec set_active(t(window), Window.id()) :: t(window) when window: term()
  def set_active(%__MODULE__{} = windows, id), do: %{windows | active: id}

  @doc "Replaces the window map."
  @spec set_map(t(window), %{Window.id() => window}) :: t(window) when window: term()
  def set_map(%__MODULE__{} = windows, map) when is_map(map), do: %{windows | map: map}

  @doc "Sets the next available window id."
  @spec set_next_id(t(window), Window.id()) :: t(window) when window: term()
  def set_next_id(%__MODULE__{} = windows, id), do: %{windows | next_id: id}

  @doc "Allocates the next window id and advances the allocator."
  @spec allocate_id(t(window)) :: {Window.id(), t(window)} when window: term()
  def allocate_id(%__MODULE__{next_id: id} = windows) do
    {id, set_next_id(windows, id + 1)}
  end

  @doc "Adds a window to the container using the window's id."
  @spec add_window(t(), Window.t()) :: t()
  def add_window(%__MODULE__{map: map} = windows, %Window{id: id} = window) do
    set_map(windows, Map.put(map, id, window))
  end

  @doc "Removes a tree-managed window from the container."
  @spec remove_window(t(window), Window.id()) :: {:ok, t(window)} | :error when window: term()
  def remove_window(%__MODULE__{tree: nil}, _id), do: :error

  def remove_window(%__MODULE__{tree: tree} = windows, id) do
    case WindowTree.close(tree, id) do
      {:ok, new_tree} ->
        {:ok,
         windows
         |> set_tree(new_tree)
         |> delete_window(id)}

      :error ->
        :error
    end
  end

  @doc """
  Removes the active window and identifies the surviving pane to focus.

  The caller commits focus only after restoring the survivor's cursor.
  """
  @spec remove_active_window(t(window)) :: {:ok, t(window), Window.id()} | :error
        when window: term()
  def remove_active_window(%__MODULE__{tree: nil}), do: :error

  def remove_active_window(%__MODULE__{tree: tree, active: id} = windows) do
    case WindowTree.close_with_survivor(tree, id) do
      {:ok, new_tree, survivor} ->
        {:ok, windows |> set_tree(new_tree) |> delete_window(id), survivor}

      :error ->
        :error
    end
  end

  @doc "Deletes a window from the map without touching the window tree."
  @spec delete_window(t(window), Window.id()) :: t(window) when window: term()
  def delete_window(%__MODULE__{map: map} = windows, id) do
    set_map(windows, Map.delete(map, id))
  end

  @doc "Fetches a window by id."
  @spec fetch(t(window), Window.id()) :: {:ok, window} | :error when window: term()
  def fetch(%__MODULE__{map: map}, id), do: Map.fetch(map, id)

  @doc "Replaces one window with a concrete owner-produced value."
  @spec replace_window(t(), Window.id(), Window.t()) :: t()
  def replace_window(%__MODULE__{map: windows} = state, id, %Window{} = window) do
    if Map.has_key?(windows, id) do
      set_map(state, Map.put(windows, id, window))
    else
      state
    end
  end

  @doc "Replaces every window showing a buffer with concrete owner-produced values."
  @spec replace_buffer_windows(t(), pid(), %{Window.id() => Window.t()}) :: t()
  def replace_buffer_windows(%__MODULE__{map: windows} = state, buffer, replacements)
      when is_pid(buffer) and is_map(replacements) do
    map =
      Enum.reduce(windows, windows, fn
        {id, %Window{content: {:buffer, ^buffer}}}, acc ->
          case Map.fetch(replacements, id) do
            {:ok, %Window{} = window} -> Map.put(acc, id, window)
            :error -> acc
          end

        _entry, acc ->
          acc
      end)

    set_map(state, map)
  end

  @doc "Retargets each pane showing a retired buffer without touching unrelated panes."
  @spec retire_buffer(t(), pid(), pid() | nil) :: t()
  def retire_buffer(%__MODULE__{map: windows} = state, buffer, replacement) when is_pid(buffer) do
    map =
      Enum.reduce(windows, windows, fn
        {id, %Window{content: {:buffer, ^buffer}} = window}, acc ->
          next =
            if is_pid(replacement),
              do: Window.show_buffer(window, replacement),
              else: Window.show_empty_state(window)

          Map.put(acc, id, next)

        _entry, acc ->
          acc
      end)

    set_map(state, map)
  end

  @doc "Sets a window's pinned state."
  @spec set_pinned(t(), Window.id(), boolean()) :: t()
  def set_pinned(%__MODULE__{} = state, id, pinned?) when is_boolean(pinned?) do
    case fetch(state, id) do
      {:ok, window} -> replace_window(state, id, Window.set_pinned(window, pinned?))
      :error -> state
    end
  end

  @doc "Resizes one window."
  @spec resize(t(), Window.id(), non_neg_integer(), non_neg_integer()) :: t()
  def resize(%__MODULE__{} = state, id, rows, cols) do
    case fetch(state, id) do
      {:ok, window} -> replace_window(state, id, Window.resize(window, rows, cols))
      :error -> state
    end
  end

  @doc "Sets one window's viewport."
  @spec set_viewport(t(), Window.id(), MingaEditor.Viewport.t()) :: t()
  def set_viewport(%__MODULE__{} = state, id, viewport) do
    case fetch(state, id) do
      {:ok, window} -> replace_window(state, id, Window.set_viewport(window, viewport))
      :error -> state
    end
  end

  @doc "Sets one window's cursor."
  @spec set_cursor(t(), Window.id(), {non_neg_integer(), non_neg_integer()}) :: t()
  def set_cursor(%__MODULE__{} = state, id, cursor) do
    case fetch(state, id) do
      {:ok, window} -> replace_window(state, id, Window.set_cursor(window, cursor))
      :error -> state
    end
  end

  @doc "Replaces the extension fold ranges of one window; `parser_ranges` are the parser's ranges for the buffer it shows (`MingaEditor.Window.set_extension_fold_ranges/3`)."
  @spec set_extension_fold_ranges(t(), Window.id(), [FoldRange.t()], [FoldRange.t()]) :: t()
  def set_extension_fold_ranges(%__MODULE__{} = state, id, ranges, parser_ranges)
      when is_list(ranges) do
    case fetch(state, id) do
      {:ok, window} ->
        replace_window(state, id, Window.set_extension_fold_ranges(window, ranges, parser_ranges))

      :error ->
        state
    end
  end

  @doc """
  Fits the closed folds of every window showing `buffer` to its fold ranges, after the parser's ranges for the buffer changed to `parser_ranges` (`MingaEditor.Window.reconcile_folds/3`).
  """
  @spec reconcile_folds(t(), pid(), [FoldRange.t()], boolean()) :: t()
  def reconcile_folds(%__MODULE__{map: windows} = state, buffer, parser_ranges, settled?)
      when is_pid(buffer) and is_boolean(settled?) do
    map =
      for {id, %Window{content: {:buffer, ^buffer}} = window} <- windows,
          next = Window.reconcile_folds(window, parser_ranges, settled?),
          next != window,
          reduce: windows,
          do: (map -> Map.put(map, id, next))

    set_map(state, map)
  end

  @doc """
  Records one change to a buffer in every window showing it, carrying folds and inactive cursors through it.

  Returns whether a fold, fold range, or inactive cursor moved, so the caller knows a frame is due.

  Only the user's own edit, and only in the active window, opens a fold whose hidden lines it adds to or removes from: that is the one window whose cursor follows the edit. Other windows and other writers leave every fold closed.
  """
  @spec apply_buffer_change(t(), Minga.Events.BufferChangedEvent.t()) :: {t(), boolean()}
  def apply_buffer_change(
        %__MODULE__{active: active, map: windows} = state,
        %Minga.Events.BufferChangedEvent{buffer: buffer} = event
      )
      when is_pid(buffer) do
    shift = event.cursor_shift || CursorShift.from_delta(event.delta)

    {map, moved?} =
      for {id, %Window{content: {:buffer, ^buffer}} = window} <- windows,
          mode = if(id == active and event.source == :user, do: :reveal, else: :move),
          next = Window.apply_edit(window, event.delta, mode),
          next =
            if(id == active,
              do: next,
              else: Window.follow_cursor_edit(next, shift, event.sequence)
            ),
          next != window,
          reduce: {windows, false} do
        {map, moved?} -> {Map.put(map, id, next), moved? or anchors_moved?(window, next)}
      end

    {set_map(state, map), moved?}
  end

  @spec anchors_moved?(Window.t(), Window.t()) :: boolean()
  defp anchors_moved?(%Window{} = before, %Window{} = next) do
    before.cursor != next.cursor or
      before.fold_map != next.fold_map or
      before.extension_fold_ranges != next.extension_fold_ranges
  end

  @doc "Updates one window's fold state."
  @spec toggle_fold(t(), Window.id(), non_neg_integer(), [FoldRange.t()]) :: t()
  def toggle_fold(%__MODULE__{} = state, id, line, parser_ranges) do
    case fetch(state, id) do
      {:ok, window} -> replace_window(state, id, Window.toggle_fold(window, line, parser_ranges))
      :error -> state
    end
  end

  @spec fold_at(t(), Window.id(), non_neg_integer(), [FoldRange.t()]) :: t()
  def fold_at(%__MODULE__{} = state, id, line, parser_ranges) do
    case fetch(state, id) do
      {:ok, window} -> replace_window(state, id, Window.fold_at(window, line, parser_ranges))
      :error -> state
    end
  end

  @spec unfold_at(t(), Window.id(), non_neg_integer()) :: t()
  def unfold_at(%__MODULE__{} = state, id, line) do
    case fetch(state, id) do
      {:ok, window} -> replace_window(state, id, Window.unfold_at(window, line))
      :error -> state
    end
  end

  @spec fold_recursive_at(t(), Window.id(), non_neg_integer(), [FoldRange.t()]) :: t()
  def fold_recursive_at(%__MODULE__{} = state, id, line, parser_ranges) do
    case fetch(state, id) do
      {:ok, window} ->
        replace_window(state, id, Window.fold_recursive_at(window, line, parser_ranges))

      :error ->
        state
    end
  end

  @spec unfold_recursive_at(t(), Window.id(), non_neg_integer(), [FoldRange.t()]) :: t()
  def unfold_recursive_at(%__MODULE__{} = state, id, line, parser_ranges) do
    case fetch(state, id) do
      {:ok, window} ->
        replace_window(state, id, Window.unfold_recursive_at(window, line, parser_ranges))

      :error ->
        state
    end
  end

  @spec fold_all(t(), Window.id(), [FoldRange.t()]) :: t()
  def fold_all(%__MODULE__{} = state, id, parser_ranges) do
    case fetch(state, id) do
      {:ok, window} -> replace_window(state, id, Window.fold_all(window, parser_ranges))
      :error -> state
    end
  end

  @spec unfold_all(t(), Window.id()) :: t()
  def unfold_all(%__MODULE__{} = state, id) do
    case fetch(state, id) do
      {:ok, window} -> replace_window(state, id, Window.unfold_all(window))
      :error -> state
    end
  end

  @spec unfold_containing(t(), Window.id(), [non_neg_integer()]) :: t()
  def unfold_containing(%__MODULE__{} = state, id, lines) do
    case fetch(state, id) do
      {:ok, window} -> replace_window(state, id, Window.unfold_containing(window, lines))
      :error -> state
    end
  end

  @doc "Finds the first window showing a buffer."
  @spec find_by_buffer(t(), pid()) :: {Window.id(), Window.t()} | nil
  def find_by_buffer(%__MODULE__{map: map}, buffer) when is_pid(buffer) do
    Enum.find(map, fn
      {_id, %Window{content: {:buffer, ^buffer}}} -> true
      _entry -> false
    end)
  end

  @doc "Finds the window showing this conversation, not an arbitrary chat."
  @spec find_conversation(t(), String.t()) :: {Window.id(), Window.t()} | nil
  def find_conversation(%__MODULE__{map: map}, conversation_id) when is_binary(conversation_id) do
    Enum.find(map, fn
      {_id, %Window{content: {:agent_chat, ^conversation_id}}} -> true
      _entry -> false
    end)
  end

  @doc "Finds the first ordinary editor pane in window tree order."
  @spec first_ordinary(t()) :: Window.id() | nil
  def first_ordinary(%__MODULE__{tree: nil}), do: nil

  def first_ordinary(%__MODULE__{tree: tree, map: map}) do
    Enum.find(MingaEditor.WindowTree.leaves(tree), fn id ->
      ordinary?(Map.fetch!(map, id))
    end)
  end

  @spec ordinary?(Window.t()) :: boolean()
  def ordinary?(%Window{content: {:buffer, _buffer}, popup_meta: nil}), do: true
  def ordinary?(%Window{content: {:empty, :semantic}}), do: true
  def ordinary?(%Window{}), do: false

  @doc "Finds the first buffer window."
  @spec find_buffer_window(t()) :: {Window.id(), Window.t()} | nil
  def find_buffer_window(%__MODULE__{map: map}) do
    Enum.find(map, fn
      {_id, %Window{content: {:buffer, _}}} -> true
      _entry -> false
    end)
  end

  @doc """
  Returns all popup windows as a list of `{window_id, window}` tuples.

  Popup windows are those with a non-nil `popup_meta` field.
  """
  @spec popup_windows(t()) :: [{Window.id(), Window.t()}]
  def popup_windows(%__MODULE__{map: windows}) do
    Enum.filter(windows, fn {_id, window} -> Window.popup?(window) end)
  end
end
