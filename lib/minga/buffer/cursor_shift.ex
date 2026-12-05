defmodule Minga.Buffer.CursorShift do
  @moduledoc "Line edit geometry for carrying a parked cursor without retaining the edited text."

  alias Minga.Buffer.{EditDelta, Position}

  @enforce_keys [:first_line, :lines, :first_column_offset]
  defstruct [:first_line, :lines, :first_column_offset]

  @type t :: %__MODULE__{
          first_line: non_neg_integer(),
          lines: integer(),
          first_column_offset: non_neg_integer()
        }

  @doc "Returns how a described edit moves parked cursors after the affected line range."
  @spec from_delta(EditDelta.t() | nil) :: t() | nil
  def from_delta(nil), do: nil

  def from_delta(%EditDelta{} = delta) do
    {start_line, _} = delta.start_position
    {old_line, old_col} = delta.old_end_position
    {new_line, new_col} = delta.new_end_position

    cond do
      old_line == new_line ->
        nil

      delta.whole_line_splice? ->
        %__MODULE__{first_line: old_line, lines: new_line - old_line, first_column_offset: 0}

      old_col == 0 and start_line < old_line ->
        %__MODULE__{
          first_line: old_line,
          lines: new_line - old_line,
          first_column_offset: new_col
        }

      true ->
        %__MODULE__{first_line: old_line + 1, lines: new_line - old_line, first_column_offset: 0}
    end
  end

  @doc "Describes an insertion or removal of complete lines without the text of those lines."
  @spec whole_lines(Position.t(), Position.t(), Position.t()) :: t() | nil
  def whole_lines({start, 0}, {old_line, 0}, {new_line, 0})
      when old_line != new_line and (start == old_line or start == new_line),
      do: %__MODULE__{first_line: old_line, lines: new_line - old_line, first_column_offset: 0}

  def whole_lines(_, _, _), do: nil

  @doc "Keeps a parked cursor on its text through a preceding line edit."
  @spec move(t() | nil, Position.t()) :: Position.t()
  def move(%__MODULE__{first_line: line} = shift, {line, col}),
    do: {line + shift.lines, col + shift.first_column_offset}

  def move(%__MODULE__{first_line: first, lines: lines}, {line, col}) when line > first,
    do: {line + lines, col}

  def move(_shift, position), do: position
end
