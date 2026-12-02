defmodule MingaEditor.Shell.Traditional.ClickRegions do
  @moduledoc """
  Pure owner of renderer-installed Traditional click regions.

  The modeline regions come from one correlated render receipt and are installed or reset together, preventing mouse
  hit testing from combining different frames.
  """

  alias MingaEditor.Shell.Traditional.Modeline

  @type t :: %__MODULE__{modeline: [Modeline.click_region()]}

  defstruct modeline: []

  @doc "Installs the modeline regions from one render observation."
  @spec install(t(), [Modeline.click_region()]) :: t()
  def install(%__MODULE__{} = regions, modeline) when is_list(modeline),
    do: %{regions | modeline: modeline}

  @doc "Returns the modeline command under a rendered column."
  @spec modeline_command_at(t(), non_neg_integer()) :: atom() | nil
  def modeline_command_at(%__MODULE__{modeline: regions}, col) do
    case Enum.find(regions, fn {col_start, col_end, _command} ->
           col >= col_start and col < col_end
         end) do
      {_col_start, _col_end, command} -> command
      nil -> nil
    end
  end

  @doc "Clears all regions when their render identity is no longer active."
  @spec reset(t()) :: t()
  def reset(%__MODULE__{} = regions), do: %{regions | modeline: []}
end
