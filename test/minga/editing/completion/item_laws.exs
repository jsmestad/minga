defmodule Minga.Editing.Completion.ItemLaws do
  # Lynx runs Lake in an external process for each group of laws.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Minga.Editing.Completion.Item

  @moduletag timeout: 120_000

  laws "cursor movement alone cannot shift a completion range" do
    law(unchanged_line_is_stale(line, start_col, end_col, request_col, cursor_col),
      requires:
        is_binary(line) and is_integer(start_col) and is_integer(end_col) and
          is_integer(request_col) and is_integer(cursor_col) and start_col <= end_col and
          request_col !== cursor_col,
      expects:
        Item.follow_cursor({start_col, end_col}, {request_col, line}, {cursor_col, line}) ===
          {:error, :stale_edit},
      proof: ~LEAN"""
      simp only [«unchanged_line_is_stale:requires/5», Lynx.Term.true,
        Lynx.Except.andAlso_eq_true] at requires
      obtain ⟨⟨_, ordered⟩, moved⟩ := requires
      simp [«unchanged_line_is_stale:ensures/5»,
        Elixir.Minga.Editing.Completion.Item.«follow_cursor/3», ordered, moved,
        Erlang.erlang.«and/2», Lynx.Term.true]
      """
    )
  end
end
