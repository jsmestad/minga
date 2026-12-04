defmodule MingaEditor.Shell.Traditional.QuickfixDrawer do
  @moduledoc """
  The quickfix drawer's own presentation state: the row it highlights.

  The rows are the editor's shared quickfix list (`MingaEditor.Quickfix`), never a copy, so a producer that replaces the list or `]q` that moves its current entry shows up in the drawer without telling it. The drawer highlights the list's current entry until you move the highlight with `j` / `k`. That choice remembers which list it was made in and which entry was current then, so replacing the list or stepping it with `]q` / `[q` hands the highlight back to the current entry.
  """

  alias MingaEditor.Quickfix

  @opaque t :: %__MODULE__{
            choice: {Quickfix.id(), non_neg_integer() | nil, non_neg_integer()} | nil
          }

  defstruct choice: nil

  @doc "A drawer that highlights the list's current entry."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "The highlighted row index in `list`, or nil when the list is empty."
  @spec selected(t(), Quickfix.t()) :: non_neg_integer() | nil
  def selected(%__MODULE__{} = drawer, %Quickfix{} = list) do
    case Quickfix.size(list) do
      0 -> nil
      size -> drawer |> chosen(list) |> min(size - 1)
    end
  end

  @spec chosen(t(), Quickfix.t()) :: non_neg_integer()
  defp chosen(%__MODULE__{choice: {id, current, index}}, %Quickfix{id: id, current: current}),
    do: index

  defp chosen(%__MODULE__{}, %Quickfix{current: current}), do: current || 0
  @doc "Forgets a manual highlight so the shared list's current entry is selected."
  @spec clear_choice(t()) :: t()
  def clear_choice(%__MODULE__{} = drawer), do: %{drawer | choice: nil}

  @doc "Moves the highlight one row in `list`, stopping at the first and last rows."
  @spec move(t(), Quickfix.t(), :next | :previous) :: t()
  def move(%__MODULE__{} = drawer, %Quickfix{} = list, direction) do
    case selected(drawer, list) do
      nil ->
        drawer

      index ->
        index =
          case direction do
            :next -> min(index + 1, Quickfix.size(list) - 1)
            :previous -> max(index - 1, 0)
          end

        %__MODULE__{choice: {list.id, list.current, index}}
    end
  end
end
