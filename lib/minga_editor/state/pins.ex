defmodule MingaEditor.State.Pins do
  @moduledoc """
  The pinned files of one project: an ordered list of up to four files, reached with `SPC 1` to `SPC 4` and listed first in the switcher.

  Pins belong to a project, not to a window or a tab, so the value names its project root. A pin is an absolute path. The file does not have to be open, and it may have been deleted since it was pinned: the pin stays until the user unpins it.

  This module is the only writer of the value. `MingaEditor.Session.Capture` saves it with the project's session snapshot.
  """

  @max 4

  @enforce_keys [:root]
  defstruct root: nil, paths: []

  @typedoc "A pin's position, as in `SPC 1` to `SPC 4`."
  @type slot :: 1..4

  @type t :: %__MODULE__{root: String.t() | nil, paths: [String.t()]}

  @typedoc "What `toggle/2` did: pinned the file at a slot, unpinned it, or refused because every slot is taken."
  @type toggled :: {:pinned, slot(), t()} | {:unpinned, t()} | {:full, t()}

  @doc "The most files a project pins."
  @spec max() :: pos_integer()
  def max, do: @max

  @doc "No pins, for the project at `root` (`nil` outside a project)."
  @spec new(String.t() | nil) :: t()
  def new(root \\ nil), do: %__MODULE__{root: root}

  @doc """
  Pins read back from a saved session.

  Anything that is not a path is dropped, a file listed twice keeps its first position, and paths past the fourth are dropped.
  """
  @spec restore(String.t() | nil, term()) :: t()
  def restore(root, paths) when is_list(paths) do
    paths =
      paths
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
      |> Enum.take(@max)

    %__MODULE__{root: root, paths: paths}
  end

  def restore(root, _not_a_list), do: new(root)

  @doc "The pinned paths, in slot order."
  @spec paths(t()) :: [String.t()]
  def paths(%__MODULE__{paths: paths}), do: paths

  @doc "The path pinned at `slot`, or nil when the slot is empty."
  @spec at(t(), pos_integer()) :: String.t() | nil
  def at(%__MODULE__{paths: paths}, slot) when is_integer(slot) and slot >= 1,
    do: Enum.at(paths, slot - 1)

  @doc "The slot `path` is pinned at, or nil when it is not pinned."
  @spec slot(t(), String.t()) :: slot() | nil
  def slot(%__MODULE__{paths: paths}, path) when is_binary(path) do
    case Enum.find_index(paths, &(&1 == path)) do
      nil -> nil
      index -> index + 1
    end
  end

  @doc "Whether `path` is pinned."
  @spec pinned?(t(), String.t()) :: boolean()
  def pinned?(%__MODULE__{paths: paths}, path) when is_binary(path), do: path in paths

  @doc """
  Pins `path` at the first free slot, or unpins it when it is pinned.

  Unpinning closes the gap: the pins after it move up one slot. A fifth pin is refused, and the pins are returned unchanged.
  """
  @spec toggle(t(), String.t()) :: toggled()
  def toggle(%__MODULE__{paths: paths} = pins, path) when is_binary(path) do
    cond do
      path in paths -> {:unpinned, %{pins | paths: List.delete(paths, path)}}
      length(paths) >= @max -> {:full, pins}
      true -> {:pinned, length(paths) + 1, %{pins | paths: paths ++ [path]}}
    end
  end

  @doc """
  The pins to use for the project at `root`.

  The same project keeps its pins. Another project starts from `saved` (its session snapshot's pins), so one project's pins are never saved into another's session.
  """
  @spec for_project(t(), String.t() | nil, term()) :: t()
  def for_project(%__MODULE__{root: root} = pins, root, _saved), do: pins
  def for_project(%__MODULE__{}, root, saved), do: restore(root, saved)
end
