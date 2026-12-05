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
  alias Minga.Events
  alias Minga.Session.{ReviewIndex, Swap}
  alias MingaEditor.Commands.Editing
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.PromptUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.RejectWorkflow
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{FileTree, Interaction, Session}
  alias MingaEditor.UI.Prompt.RejectTask

  @moduletag :tmp_dir
  @moduletag capture_log: true

  setup %{tmp_dir: dir} do
    events = :"reject_workflow_events_#{System.unique_integer([:positive])}"
    start_supervised!({Events, name: events})
    %{dir: dir, swap_dir: Path.join(dir, "swap"), events: events}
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

      prompt = open_offer(state_with([first, second, third]))
      assert label(prompt) =~ "Reject all 2 changes in 2 files"
      state = confirm_task(prompt)

      assert File.read!(first_path) == "a\n"
      assert File.read!(second_path) == "b\n"
      assert File.read!(third_path) == "C\n"
      assert NoticeWorkflow.message(state) == "Rejected task task in 2 files"
    end

    for scope <- [:complete, :incomplete] do
      test "the #{scope} project prompt releases its observation-only closed-file lease", ctx do
        {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
        {closed_path, closed} = file_buffer(ctx, "closed.txt", "b\n")
        minga_edit(first, first_path, {:edit, [{"a", "A"}]}, "task")
        minga_edit(closed, closed_path, {:edit, [{"b", "B"}]}, "task")
        assert :ok = GenServer.stop(closed)
        start_index(ctx)
        assert closed_path in ReviewIndex.files(ctx.dir)

        if unquote(scope) == :incomplete do
          File.rm!(Swap.swap_path(closed_path, swap_dir: ctx.swap_dir))
        end

        :ok = Events.subscribe(:buffer_opened, ctx.events)

        state = state_with([first])
        tree = FileTree.set_project_root(state.workspace.file_tree, ctx.dir)
        state = put_in(state.workspace.file_tree, tree)
        state = put_in(state.extension_surfaces.events_registry, ctx.events)
        state = %{state | session: Session.new(swap_dir: ctx.swap_dir)}
        prompt = open_offer(state)

        assert_receive {:minga_event, :buffer_opened,
                        %Events.BufferEvent{buffer: leased, path: ^closed_path, author: :minga}},
                       2_000

        watch = Process.monitor(leased)
        assert_receive {:DOWN, ^watch, :process, ^leased, _reason}, 2_000
        assert Buffer.pid_for_file(closed_path) == :not_found
        assert File.read!(first_path) == "A\n"
        assert File.read!(closed_path) == "B\n"

        if unquote(scope) == :complete do
          assert label(prompt) =~ "Reject all 2 changes in 2 files"
          confirm_task(prompt)
          assert File.read!(first_path) == "a\n"
          assert File.read!(closed_path) == "b\n"
        else
          assert label(prompt) =~ "Scope incomplete"
          refute label(prompt) =~ "1 change"
        end
      end
    end

    test "a delayed scope cannot open after moving, Escape, or a newer prompt", ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "a\n")
      {_, other} = file_buffer(ctx, "two.txt", "b\n")
      minga_edit(buffer, path, {:edit, [{"a", "A"}]}, "task")
      state = state_with([buffer, other]) |> start_offer()
      outcome = claim_offer(state)

      moved = update_in(state.workspace.buffers, &Buffers.switch_to_pid(&1, other))
      assert {after_move, %Outcome{value: {:stale, _}}} = RejectWorkflow.apply(moved, outcome)
      refute PromptUI.open?(after_move)

      returned =
        moved
        |> update_in(
          [Access.key!(:workspace), Access.key!(:buffers)],
          &Buffers.switch_to_pid(&1, buffer)
        )
        |> update_in([Access.key!(:interaction)], &Interaction.admit/1)

      assert {after_return, %Outcome{value: {:stale, _}}} =
               RejectWorkflow.apply(returned, outcome)

      refute PromptUI.open?(after_return)

      dismissed = update_in(state.interaction, &Interaction.admit/1)

      assert {after_escape, %Outcome{value: {:stale, _}}} =
               RejectWorkflow.apply(dismissed, outcome)

      refute PromptUI.open?(after_escape)

      replacement = PromptUI.open(state, RejectTask, kind: :confirm, label: "Another question?")
      {kept, applied} = RejectWorkflow.apply(replacement, outcome)
      :ok = EffectScheduler.finalize(state.effect_scheduler, applied)

      assert label(kept) == "Another question?"
      assert File.read!(path) == "A\n"
    end

    test "the exact originating offer must still be current when observation completes", ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "a\nb\n")
      minga_edit(buffer, path, {:edit, [{"a", "A"}]}, "task")
      state = state_with([buffer]) |> start_offer()
      outcome = claim_offer(state)

      minga_edit(buffer, path, {:edit, [{"b", "B"}]}, "later")
      assert {next, %Outcome{value: {:stale, _}} = stale} = RejectWorkflow.apply(state, outcome)
      :ok = EffectScheduler.finalize(state.effect_scheduler, stale)
      refute PromptUI.open?(next)
      assert File.read!(path) == "A\nB\n"
    end

    test "confirmation cannot reject a new unit or a newly indexed file", ctx do
      {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
      {other_path, other} = file_buffer(ctx, "other.txt", "b\nc\n")
      {late_path, late} = file_buffer(ctx, "late.txt", "z\n")
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, "task")
      minga_edit(other, other_path, {:edit, [{"b", "B"}]}, "task")
      options = [events_registry: ctx.events, swap_opts: [swap_dir: ctx.swap_dir]]
      start_index(ctx)

      state = state_with([first, other])
      state = update_in(state.workspace.file_tree, &FileTree.set_project_root(&1, ctx.dir))
      state = put_in(state.extension_surfaces.events_registry, ctx.events)
      prompt = open_offer(%{state | session: Session.new(swap_dir: ctx.swap_dir)})
      assert label(prompt) =~ "Reject all 2 changes in 2 files"

      minga_edit(other, other_path, {:edit, [{"c", "C"}]}, "task")
      minga_edit(late, late_path, {:edit, [{"z", "Z"}]}, "task")
      :ok = GenServer.stop(late)
      assert :ok = ReviewIndex.rebuild(ctx.dir, options)
      assert late_path in ReviewIndex.files(ctx.dir)

      next = confirm_task(prompt)
      assert File.read!(first_path) == "A\n"
      assert File.read!(other_path) == "B\nC\n"
      assert File.read!(late_path) == "Z\n"
      assert messages(next) =~ "other.txt (the changes moved; run SPC a u again)"
    end

    test "save-first does not write edits made after the offer", ctx do
      {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
      {second_path, second} = file_buffer(ctx, "second.txt", "b\n")
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, "task")
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, "task")
      user_edit(second, {0, 0}, "offered ")
      prompt = open_offer(state_with([first, second]))
      assert label(prompt) == "Save 1 file, then reject 2 changes in 2 files?"

      user_edit(second, {0, 0}, "new ")
      confirm_task(prompt)
      assert File.read!(first_path) == "A\n"
      assert File.read!(second_path) == "B\n"
      assert Buffer.content(second) == "new offered B\n"
    end

    test "with unsaved files asks to save them, saves, then rejects", ctx do
      {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
      {second_path, second} = file_buffer(ctx, "second.txt", "b\n")
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, "task")
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, "task")
      user_edit(first, {0, 0}, "1 ")
      user_edit(second, {0, 0}, "2 ")

      prompt = open_offer(state_with([first, second]))
      assert label(prompt) == "Save 2 files, then reject 2 changes in 2 files?"
      assert File.read!(first_path) == "A\n"
      assert File.read!(second_path) == "B\n"
      state = confirm_task(prompt)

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

      state = state_with([first, second]) |> open_offer() |> confirm_task()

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
      state = state |> open_offer() |> confirm_task()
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
        {BufferProcess, file_path: path, swap_dir: ctx.swap_dir, events_registry: ctx.events},
        id: {:buffer, name},
        restart: :temporary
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

  defp start_index(ctx) do
    assert {:ok, index} =
             ReviewIndex.ensure_started(ctx.dir,
               events_registry: ctx.events,
               swap_opts: [swap_dir: ctx.swap_dir]
             )

    :sys.get_state(index)

    on_exit(fn ->
      DynamicSupervisor.terminate_child(Minga.Session.ReviewIndex.Supervisor, index)
    end)
  end

  defp start_offer(%{effect_scheduler: nil} = state) do
    tasks = start_supervised!({Task.Supervisor, []})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())
    start_offer(%{state | effect_scheduler: scheduler})
  end

  defp start_offer(state), do: Editing.execute(state, :undo_agent_session)

  defp claim_offer(%{effect_scheduler: scheduler}) do
    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{handler: RejectWorkflow}, value: {:completed, _}} =
                      outcome},
                   2_000

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    outcome
  end

  defp open_offer(state) do
    state = start_offer(state)
    {prompt, applied} = RejectWorkflow.apply(state, claim_offer(state))
    :ok = EffectScheduler.finalize(state.effect_scheduler, applied)
    prompt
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

  defp confirm(
         %{
           shell_runtime: %{
             state: %{
               modal: {:prompt, %{prompt_ui: %{kind: :review_confirm, generation: generation}}}
             }
           }
         } = state
       ),
       do: PromptUI.activate(state, generation, "Yes")

  defp confirm(state) do
    {state, nil} = PromptUI.handle_key(state, ?y, 0)
    state
  end

  defp confirm_task(%{shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: ui}}}}} = state),
    do: PromptUI.activate(state, ui.generation, "Yes")

  defp messages(state),
    do: state.render.message_store.rows |> :gb_trees.values() |> Enum.map_join("\n", & &1.text)
end
