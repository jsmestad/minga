defmodule MingaEditor.PinWorkflow do
  @moduledoc """
  Pinning files and jumping to them: `⌃T` in a picker, and `SPC 1` to `SPC 4`.

  `MingaEditor.State.Pins` owns the list. This module does the work around it: it reads a project's saved pins from the project's session snapshot, installs a changed list on editor state, asks for a session save, and tells the user what happened.

  Pins are read lazily, the first time they are needed for a project root (`ensure_loaded/1`). Session saves call it too, so a save that runs before anything else asked for the pins writes back the pins the file already had.

  An editor started on one file (`minga lib/foo.ex`) reads its project's pins but never writes the project's session, so a pin changed there lasts until that editor quits.
  """

  alias Minga.Session
  alias Minga.Session.Snapshot
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Handlers.SessionHandler
  alias MingaEditor.Session.State, as: WorkspaceState
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Pins
  alias MingaEditor.State.Session, as: SessionState

  @doc "Makes sure editor state holds the pins of the project it works in, reading the project's session snapshot when it does not."
  @spec ensure_loaded(EditorState.t()) :: EditorState.t()
  def ensure_loaded(%EditorState{pins: %Pins{root: loaded_root}} = state) do
    case WorkspaceState.project_root(state.workspace) do
      ^loaded_root -> state
      root -> EditorState.put_pins(state, Pins.restore(root, saved_pins(state, root)))
    end
  end

  @doc """
  Pins the file at `path`, or unpins it when it is pinned, and says which in the echo area.

  A fifth pin is refused: the message names the limit, and nothing changes.
  """
  @spec toggle(EditorState.t(), String.t()) :: EditorState.t()
  def toggle(%EditorState{} = state, path) when is_binary(path) do
    state = ensure_loaded(state)
    path = canonical(path)
    name = Path.basename(path)

    case Pins.toggle(state.pins, path) do
      {:pinned, slot, pins} ->
        state |> install(pins) |> NoticeWorkflow.publish("Pinned #{name}: SPC #{slot}")

      {:unpinned, pins} ->
        state |> install(pins) |> NoticeWorkflow.publish("Unpinned #{name}")

      {:full, _pins} ->
        NoticeWorkflow.publish(
          state,
          "#{Pins.max()} files are pinned already. Unpin one to pin #{name}"
        )
    end
  end

  @doc """
  Opens the file pinned at `slot` (`SPC 1` to `SPC 4`).

  An empty slot and a pinned file that no longer exists each say so in the echo area and change nothing else.
  """
  @spec goto(EditorState.t(), pos_integer()) :: EditorState.t()
  def goto(%EditorState{} = state, slot) when is_integer(slot) and slot >= 1 do
    state = ensure_loaded(state)

    case Pins.at(state.pins, slot) do
      nil ->
        NoticeWorkflow.publish(state, "No file is pinned at SPC #{slot}. ⌃T in SPC , pins one")

      path ->
        open_pinned(state, path, slot)
    end
  end

  @spec open_pinned(EditorState.t(), String.t(), pos_integer()) :: EditorState.t()
  defp open_pinned(state, path, slot) do
    case open_existing(state, path) do
      {:ok, state} ->
        state

      {:error, _missing_or_unreadable} ->
        NoticeWorkflow.publish(
          state,
          "The file pinned at SPC #{slot} is gone: #{display_path(state, path)}"
        )
    end
  end

  # A missing file is reported as gone rather than handed to the buffer registry, whose error would not name the slot.
  @spec open_existing(EditorState.t(), String.t()) :: {:ok, EditorState.t()} | {:error, term()}
  defp open_existing(state, path) do
    if File.regular?(path),
      do: BufferRegistry.open_file_by_path_result(state, path),
      else: {:error, :enoent}
  end

  @spec install(EditorState.t(), Pins.t()) :: EditorState.t()
  defp install(state, pins) do
    state = EditorState.put_pins(state, pins)
    if SessionHandler.persists_project?(state), do: send(self(), :save_session)
    state
  end

  @spec saved_pins(EditorState.t(), String.t() | nil) :: [String.t()]
  defp saved_pins(_state, nil), do: []

  defp saved_pins(state, _root) do
    if SessionState.enabled?(state.session) do
      case Session.load(SessionHandler.project_session_opts(state)) do
        {:ok, %Snapshot{pins: pins}} -> pins
        {:error, _no_saved_session} -> []
      end
    else
      []
    end
  end

  @spec display_path(EditorState.t(), String.t()) :: String.t()
  defp display_path(state, path) do
    case WorkspaceState.project_root(state.workspace) do
      root when is_binary(root) -> Path.relative_to(path, root)
      nil -> path
    end
  end

  # One spelling per file, as the switcher lists it, so a pin made through a symlinked path unpins from its row.
  @spec canonical(String.t()) :: String.t()
  defp canonical(path) do
    case Minga.Project.Root.canonical_path(path) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> Path.expand(path)
    end
  end
end
