# Buffer-Aware Agents

Minga reads the file you have open, including your unsaved text. When you approve a file edit, it writes the real project file. If that buffer contains unsaved work, Minga waits for you to save it; it never saves your text on your behalf. Git, tests and other editors see Minga's write as soon as it succeeds.

## Work in the same file

Suppose a task is updating the retry rules in `lib/retry.ex` while you change the timeout in that file. Minga can read both lines in your open buffer. After you approve its edit, Tasks says **Waiting for you to save lib/retry.ex**. There is nothing to approve again. Save with `:w` or let auto-save run if it is enabled. Then Minga can write its change without losing yours. If the edit no longer fits the saved text, it asks the model to read the file again instead of forcing the write. Stopping the task cancels a write that is still waiting for your save.

The margin marks Minga's changes after the write. Use `]h` to move to the next one, or `SPC a r` to open the [task review](AGENTIC-KEYMAP.md#in-the-task-review). Keep records your decision without writing the file again. Reject removes Minga's changes while preserving your text, and asks before saving any unsaved edits you have made since. Your ordinary undo (`u` or `⌘Z`) undoes your work, not Minga's.

Review marks survive a restart, even for files you have not opened yet. When the project file changed outside Minga, unrelated text still keeps its author wherever the saved record can be reconciled. Quitting does not discard Minga's written changes. If an older version left staged drafts, Minga names their existing directory in `*Messages*` without importing, applying or deleting them.

## What a file tool can see

Commands, builds and tests run in the project and read what is on disk. A file tool can read an unsaved buffer, but a shell command cannot see those edits until you save. Shell commands are ordinary programs: the wait for a safe save applies to Minga's file tools, not to a program you let the agent run. Tasks in the same project also share its files and build directories; one task's checks can see a write from another before you review it.

## How a write stays safe

`MingaAgent.ToolRouter` routes file tools to the live project view. A read returns the complete source revision with the text. For example, an agent can correct a function and its comment as one edit:

```json
{
  "path": "lib/math.ex",
  "expected_revision": "<token from the complete read_file result>",
  "edits": [
    {"old_text": "def add(a, b), do: a - b", "new_text": "def add(a, b), do: a + b"},
    {"old_text": "# subtract two numbers", "new_text": "# add two numbers"}
  ]
}
```

An exact replacement must match once. If any replacement fails, that file is unchanged. Use `write_file` with `mode: "create"` and `expected_revision: "absent"` to create a file. Whole-file replacements and deletions require the current full read revision. For a write that waited on a save, an exact replacement can still apply if its old text matches uniquely; a whole-file operation requires unchanged text.

One buffer owns the revision check, write and authorship record for the file, even when no window shows it. The write is atomic per file, not per tool call. A rename or code action that edits several files writes them in order, and if stopped reports which files it wrote and which it did not. The buffer checks for outside file changes before writing, but a filesystem does not offer an atomic comparison against an arbitrary external writer racing the rename.

[ADR-0012](adr/0012-live-edits.md) records the storage decision and the rejected alternatives. [Approving tools and reviewing edits](AGENTIC-KEYMAP.md#after-approving-a-file-edit) shows the user flow.
