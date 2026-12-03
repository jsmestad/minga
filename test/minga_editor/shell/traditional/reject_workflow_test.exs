defmodule MingaEditor.Shell.Traditional.RejectWorkflowTest do
  @moduledoc """
  `SPC a d` and `SPC a u` restore the file on disk, asking to save unsaved edits first, and `SPC a u` covers every file the task edited (ADR-0012, decision 6).
  """

  use ExUnit.Case, async: true

  import MingaEditor.CommandStateHelpers

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaEditor.Commands.Editing
  alias MingaEditor.PromptUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State.Buffers

  @moduletag :tmp_dir
  @moduletag capture_log: true

  setup %{tmp_dir: dir} do
    %{dir: dir, swap_dir: Path.join(dir, "swap")}
  end

  describe "SPC a d" do
    test "in a clean buffer rejects at once and restores the file", ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "one\ntwo\n")
      minga_edit(buffer, path, {:edit, [{"two", "TWO"}]}, "task")
      Buffer.move_to(buffer, {1, 0})

      state = Editing.execute(command_state(buffer), :reject_minga_change)

      refute PromptUI.open?(state)
      assert File.read!(path) == "one\ntwo\n"
      assert NoticeWorkflow.message(state) == "Rejected 1 Minga change"
    end

    test "with unsaved edits asks to save, then saves and rejects, so the file holds both", ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "one\ntwo\n")
      minga_edit(buffer, path, {:edit, [{"two", "TWO"}]}, "task")
      user_edit(buffer, {0, 0}, "> ")
      Buffer.move_to(buffer, {1, 0})

      prompt = Editing.execute(command_state(buffer), :reject_minga_change)
      assert label(prompt) == "Save one.txt and reject the change? (y/n)"

      {canceled, nil} = PromptUI.handle_key(prompt, ?n, 0)
      assert File.read!(path) == "one\nTWO\n"
      assert Buffer.dirty?(buffer)

      state = canceled |> then(&Editing.execute(&1, :reject_minga_change)) |> confirm()
      assert File.read!(path) == "> one\ntwo\n"
      refute Buffer.dirty?(buffer)
      assert NoticeWorkflow.message(state) == "Rejected 1 Minga change"
    end

    test "drops the task's edit waiting on the buffer, so the save does not let it land", ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "one\ntwo\n")
      minga_edit(buffer, path, {:edit, [{"two", "TWO"}]}, "task")
      user_edit(buffer, {0, 0}, "> ")

      waiting = Task.async(fn -> mutate(buffer, path, {:edit, [{"one", "ONE"}]}, "task") end)
      await_parked(buffer)
      Buffer.move_to(buffer, {1, 0})

      Editing.execute(command_state(buffer), :reject_minga_change) |> confirm()

      assert {:error, :stopped_while_waiting} = Task.await(waiting)
      assert File.read!(path) == "> one\ntwo\n"
    end

    test "a save that stops at its own prompt stops the reject", ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "one\ntwo\n")
      minga_edit(buffer, path, {:edit, [{"two", "TWO"}]}, "task")
      user_edit(buffer, {0, 0}, "> ")
      File.write!(path, "changed outside\n")
      Buffer.move_to(buffer, {1, 0})

      state = Editing.execute(command_state(buffer), :reject_minga_change) |> confirm()

      assert File.read!(path) == "changed outside\n"
      assert NoticeWorkflow.message(state) =~ "File changed on disk"

      assert messages(state) =~
               "Nothing rejected: one.txt was not saved: the file changed on disk."

      assert {:ok, _target, {:minga, "task"}, 1} = Buffer.prepare_review(buffer, :latest)
    end
  end

  describe "SPC a u" do
    test "rejects the task in every open file it edited and leaves other tasks alone", ctx do
      {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
      {second_path, second} = file_buffer(ctx, "second.txt", "b\n")
      {third_path, third} = file_buffer(ctx, "third.txt", "c\n")
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, "task")
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, "task")
      minga_edit(third, third_path, {:edit, [{"c", "C"}]}, "other")

      prompt = Editing.execute(state_with([first, second, third]), :undo_agent_session)
      assert label(prompt) == "Reject 1 change from task task? Your edits stay."
      state = confirm(prompt)

      assert File.read!(first_path) == "a\n"
      assert File.read!(second_path) == "b\n"
      assert File.read!(third_path) == "C\n"
      assert NoticeWorkflow.message(state) == "Rejected task task in 2 files"
    end

    test "with unsaved files asks to save them, saves, then rejects", ctx do
      {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
      {second_path, second} = file_buffer(ctx, "second.txt", "b\n")
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, "task")
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, "task")
      user_edit(first, {0, 0}, "1 ")
      user_edit(second, {0, 0}, "2 ")

      prompt = Editing.execute(state_with([first, second]), :undo_agent_session)
      assert label(prompt) == "Save 2 files and reject the task? (y/n)"
      state = confirm(prompt)

      assert File.read!(first_path) == "1 a\n"
      assert File.read!(second_path) == "2 b\n"
      refute Buffer.dirty?(first)
      refute Buffer.dirty?(second)
      assert NoticeWorkflow.message(state) == "Rejected task task in 2 files"
    end

    test "a file that fails is named in *Messages*, the rest stay rejected, and pressing it again finishes",
         ctx do
      {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
      {second_path, second} = file_buffer(ctx, "second.txt", "b\n")
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, "task")
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, "task")
      user_edit(second, {0, 0}, "2 ")
      File.write!(second_path, "changed outside\n")

      state = Editing.execute(state_with([first, second]), :undo_agent_session) |> confirm()

      # The second file's save stopped at its prompt, so the first file, where SPC a u was pressed, keeps the task.
      assert File.read!(first_path) == "A\n"
      assert File.read!(second_path) == "changed outside\n"
      assert NoticeWorkflow.message(state) == "Nothing rejected. See *Messages*."

      assert messages(state) =~
               "Did not reject task task in first.txt (kept until the other files are rejected; " <>
                 "run SPC a u here again), second.txt (was not saved: the file changed on disk)."

      # Once the outside change is taken in, pressing it again finishes the task.
      :ok = Buffer.reload(second)
      minga_edit(second, second_path, {:edit, [{"changed", "CHANGED"}]}, "task")
      state = Editing.execute(state, :undo_agent_session) |> confirm()
      assert File.read!(first_path) == "a\n"
      assert File.read!(second_path) == "changed outside\n"
      assert NoticeWorkflow.message(state) == "Rejected task task in 2 files"
    end
  end

  defp file_buffer(ctx, name, content) do
    path = Path.join(ctx.dir, name)
    File.write!(path, content)

    buffer =
      start_supervised!(
        {BufferProcess, file_path: path, swap_dir: ctx.swap_dir},
        id: {:buffer, name}
      )

    {:ok, 0} = BufferProcess.set_option(buffer, :auto_save_delay_ms, 0)
    {path, buffer}
  end

  defp state_with([active | _rest] = buffers) do
    state = command_state(active)
    list = Enum.reduce(buffers, %Buffers{}, &Buffers.add(&2, &1))
    list = %{list | active: active}
    put_in(state.workspace.buffers, list)
  end

  defp minga_edit(buffer, path, operation, task) do
    assert {:ok, _receipt} = mutate(buffer, path, operation, task)
  end

  defp mutate(buffer, path, operation, task) do
    {content, version} = Buffer.content_with_version(buffer)
    expected = FileMutation.revision(content, version, {:buffer, path})
    source = EditSource.minga(task, "step-#{System.unique_integer([:positive])}")
    BufferProcess.conditional_mutate(buffer, expected, operation, {:buffer, path}, source)
  end

  defp user_edit(buffer, position, text) do
    {:ok, _version} =
      BufferProcess.replace_byte_range_if_version(
        buffer,
        BufferProcess.version(buffer),
        position,
        0,
        text,
        EditSource.user()
      )
  end

  # The parked request is the buffer's own state; polling it is the barrier for the caller's asynchronous call.
  defp await_parked(buffer) do
    if Minga.Buffer.State.MingaWaits.empty?(:sys.get_state(buffer).minga_waits),
      do: await_parked(buffer),
      else: :ok
  end

  defp label(%{shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: %{label: label}}}}}}),
    do: label

  defp confirm(state) do
    {state, nil} = PromptUI.handle_key(state, ?y, 0)
    state
  end

  defp messages(state),
    do: state.render.message_store.rows |> :gb_trees.values() |> Enum.map_join("\n", & &1.text)
end
