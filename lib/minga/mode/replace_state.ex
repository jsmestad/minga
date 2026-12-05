defmodule Minga.Mode.ReplaceState do
  @moduledoc """
  FSM state for Replace mode.

  Carries receipts for the characters overwritten during one contiguous run.
  The history is anchored to its buffer, content revision, and cursor after
  the most recent edit. Backspace restores bytes only at that target.
  Cursor movement ends the run.

  The most recent receipt is at the head of the stack. Restoration reverses
  one input, even if it became part of a grapheme with earlier text. With no
  history at the current target, Backspace is a no-op.
  """

  defstruct history: nil,
            count: nil,
            leader_node: nil,
            leader_keys: []

  @type target ::
          {pid(), {non_neg_integer(), non_neg_integer(), Minga.Buffer.Document.position()}}

  @type t(receipt) :: %__MODULE__{
          history: {target(), nonempty_list(receipt)} | nil,
          count: non_neg_integer() | nil,
          leader_node: Minga.Keymap.Bindings.node_t() | nil,
          leader_keys: [String.t()]
        }
  @type t :: t(term())

  @doc "Returns the restoration receipts only while their edit target is current."
  @spec receipts_at(t(receipt), target()) :: [receipt] when receipt: var
  def receipts_at(%__MODULE__{history: {target, receipts}}, target), do: receipts
  def receipts_at(%__MODULE__{}, _target), do: []

  @doc "Records the remaining history against the cursor and revision after an edit."
  @spec save_history(t(), target(), [receipt]) :: t(receipt) when receipt: var
  def save_history(%__MODULE__{} = state, _target, []), do: clear_history(state)

  def save_history(%__MODULE__{} = state, target, [_ | _] = receipts),
    do: %{state | history: {target, receipts}}

  @doc "Checks the cursor identity after a movement, independent of edit revision."
  @spec at_cursor?(t(), pid(), Minga.Buffer.Document.position()) :: boolean()
  def at_cursor?(
        %__MODULE__{history: {{buffer, {_revision, _sequence, cursor}}, _}},
        buffer,
        cursor
      ),
      do: true

  def at_cursor?(%__MODULE__{}, _buffer, _cursor), do: false

  @doc "Ends the contiguous replace run without restoring any text."
  @spec clear_history(t()) :: t()
  def clear_history(%__MODULE__{} = state), do: %{state | history: nil}
end
