defmodule MingaEditor.Shell.Traditional.DrawersLaws do
  # Lynx invokes Lake in an external process.
  use ExUnit.Case, async: false
  use Lynx.Case
  @moduletag timeout: 120_000

  alias MingaEditor.Shell.Traditional.Drawers

  laws "a pending key belongs to uninterrupted drawer focus" do
    law(next_drawer_cannot_finish_the_old_chord(),
      expects: focus_transitions() === {nil, nil, nil, {:command, :quickfix_next}},
      proof: ~LEAN"rfl"
    )

    law(closing_tasks_abandons_its_change_motion(),
      expects: close_tasks() === {{:command, :tasks_next_change}, nil},
      proof: ~LEAN"rfl"
    )
  end

  defp focus_transitions do
    trie = Minga.Keymap.Scope.Quickfix.keymap(:normal, %{})
    {:prefix, prefix} = Minga.Keymap.Bindings.lookup(trie, {?], 0})
    {tasks, nil} = Drawers.open(%Drawers{}, :tasks)
    {quickfix, :tasks} = Drawers.open(tasks, :quickfix)
    pending = Drawers.await_key(quickfix, prefix)
    {covered, :quickfix} = Drawers.open(pending, :tasks)
    {revealed, :tasks} = Drawers.close(pending, :quickfix)
    refocused = pending |> Drawers.blur() |> Drawers.focus()
    {still_focused, nil} = Drawers.open(pending, :quickfix)
    uninterrupted = Minga.Keymap.Bindings.lookup(still_focused.prefix, {?q, 0})
    {covered.prefix, revealed.prefix, refocused.prefix, uninterrupted}
  end

  defp close_tasks do
    trie = Minga.Keymap.Scope.Tasks.keymap(:normal, %{})
    {:prefix, prefix} = Minga.Keymap.Bindings.lookup(trie, {?], 0})
    {tasks, nil} = Drawers.open(%Drawers{}, :tasks)
    pending = Drawers.await_key(tasks, prefix)
    command = Minga.Keymap.Bindings.lookup(pending.prefix, {?h, 0})
    {closed, nil} = Drawers.close(pending, :tasks)
    {command, closed.prefix}
  end
end
