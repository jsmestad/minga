defmodule MingaEditor.Commands.FormattingSchedulerTest do
  @moduledoc "Integrated scheduler ownership regressions for external formatting."

  # External formatting launches a real shell process and this test sets global formatter options.
  use ExUnit.Case, async: false

  alias Minga.Buffer
  alias Minga.Config.Options
  alias Minga.Editing.Formatter.Failure, as: FormatterFailure
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Commands.Formatting
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Request
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Effects.ExternalFormat
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.OperationFeedback

  @effect_timeout 10_000
  @elixir_fixture Path.expand("../../fixtures/formatter_stream_fixture", __DIR__)
  @shell_fixture Path.expand("../../fixtures/formatter_stream_fixture.sh", __DIR__)

  test "origin creates feedback before scheduling and correlates the running lifecycle" do
    Options.set_for_filetype(:elixir, :formatter, "cat")

    on_exit(fn ->
      Options.reset()
      Options.set(:clipboard, :none)
    end)

    task_supervisor = start_supervised!({Task.Supervisor, []})

    scheduler =
      start_supervised!({EffectScheduler, task_supervisor: task_supervisor, observer: self()})

    :ok = EffectScheduler.attach(scheduler, self())

    state =
      TestHelpers.base_state(
        content: "defmodule Example, do: nil\n",
        effect_scheduler: scheduler,
        rendering: :disabled
      )

    state = Formatting.format_buffer(state)
    operation = OperationFeedback.selected(state.feedback.operation_feedback)

    assert operation.status == :pending
    assert is_integer(operation.id)

    assert_receive {:effect_lifecycle,
                    %Outcome{
                      request: %Request{
                        operation_id: operation_id,
                        effect: %ExternalFormat{}
                      },
                      value: :running
                    } = lifecycle},
                   @effect_timeout

    assert operation_id == operation.id
    {:noreply, state} = MingaEditor.handle_info({:effect_lifecycle, lifecycle}, state)
    assert OperationFeedback.selected(state.feedback.operation_feedback).status == :running
  end

  test "ordinary save stays ready when scheduler rejection fails native quit" do
    Options.set_for_filetype(:elixir, :formatter, "cat")

    on_exit(fn ->
      Options.reset()
      Options.set(:clipboard, :none)
    end)

    task_supervisor = start_supervised!({Task.Supervisor, []})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
    state = TestHelpers.base_state(effect_scheduler: scheduler, rendering: :disabled)
    buffer = state.workspace.buffers.active
    version = Buffer.version(buffer)
    save = {:save_after_format, buffer, version, :save}
    quit = {:save_after_format, buffer, version, {:application_quit, 1, [], "example.ex"}}

    assert {:ready, save_state} = Formatting.format_for_save(state, buffer, save)

    assert {:failed, {:scheduling_rejected, :owner_unavailable}, quit_state} =
             Formatting.format_for_application_quit(state, buffer, quit)

    for result <- [save_state, quit_state] do
      assert %{
               kind: :external_format,
               status: :error,
               message: "Format not scheduled: owner_unavailable"
             } = OperationFeedback.selected(result.feedback.operation_feedback)
    end
  end

  test "superseded mailbox candidate cannot apply an old external format" do
    task_supervisor = start_supervised!({Task.Supervisor, []})

    scheduler =
      start_supervised!(
        {EffectScheduler, task_supervisor: task_supervisor, observer: self(), max_admitted: 2}
      )

    :ok = EffectScheduler.attach(scheduler, self())
    state = TestHelpers.base_state(content: "old content\n", effect_scheduler: scheduler)
    buffer = state.workspace.buffers.active

    {old_feedback, old_operation} =
      OperationFeedback.start(
        state.feedback.operation_feedback,
        :external_format,
        "buffer",
        "Formatting old"
      )

    state = %{state | feedback: Feedback.accept_operation_feedback(state.feedback, old_feedback)}

    old_request =
      ExternalFormat.request(buffer, "tr '[:lower:]' '[:upper:]'", old_operation.id)

    assert {:ok, old_id, :running} = EffectScheduler.schedule(scheduler, old_request)

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{
                      request: %Request{id: ^old_id},
                      value: {:completed, _result}
                    } = old_candidate},
                   @effect_timeout

    {replacement_feedback, replacement_operation} =
      OperationFeedback.start(
        state.feedback.operation_feedback,
        :external_format,
        "buffer",
        "Formatting replacement"
      )

    state = %{
      state
      | feedback: Feedback.accept_operation_feedback(state.feedback, replacement_feedback)
    }

    replacement = ExternalFormat.request(buffer, "cat", replacement_operation.id)
    assert {:ok, _replacement_id, :running} = EffectScheduler.schedule(scheduler, replacement)

    assert_receive {:effect_terminal,
                    %Outcome{
                      request: %Request{id: ^old_id},
                      value: {:canceled, :superseded}
                    }},
                   @effect_timeout

    assert {:noreply, ^state} =
             MingaEditor.handle_info({:effect_result, scheduler, old_candidate}, state)

    assert Buffer.content(buffer) == "old content\n"
    _stats = EffectScheduler.stats(scheduler)
    refute_received {:effect_terminal, %Outcome{request: %Request{id: ^old_id}}}
  end

  test "real format-on-save writes only stdout in both stream orders" do
    for order <- ["stdout-first", "stderr-first"] do
      {state, scheduler, path} = format_on_save_state("original\n", order, "success")
      buffer = state.workspace.buffers.active

      state = BufferManagement.execute(state, :save)
      assert File.read!(path) == "original\n"

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{value: {:completed, result}} = outcome},
                     @effect_timeout

      assert result.content == "formatted:original\n"
      assert result.diagnostics == "formatter warning: optional setting ignored\n"
      {:noreply, state} = MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

      assert Buffer.content(buffer) == "formatted:original\n"
      assert File.read!(path) == "formatted:original\n"
      refute File.read!(path) =~ "formatter warning"

      assert OperationFeedback.selected(state.feedback.operation_feedback).status == :success
    end
  end

  test "real format-on-save rejects formatter output captured before a file reload" do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, packet: :line, active: false, reuseaddr: true])

    on_exit(fn -> :gen_tcp.close(listener) end)
    {:ok, {_address, port}} = :inet.sockname(listener)

    {state, scheduler, path} =
      format_on_save_state(
        "original\n",
        "stdout-first",
        "barrier-success",
        [Integer.to_string(port)]
      )

    buffer = state.workspace.buffers.active
    requested_version = Buffer.version(buffer)
    assert requested_version == 0
    state = BufferManagement.execute(state, :save)

    {:ok, socket} = :gen_tcp.accept(listener, @effect_timeout)
    on_exit(fn -> :gen_tcp.close(socket) end)
    assert {:ok, "ready\n"} = :gen_tcp.recv(socket, 0, @effect_timeout)

    File.write!(path, "reloaded\n")
    assert :ok = Buffer.reload(buffer)
    assert Buffer.version(buffer) > requested_version
    assert Buffer.content(buffer) == "reloaded\n"
    refute Buffer.dirty?(buffer)

    :ok = :gen_tcp.send(socket, "release\n")

    assert_receive {:effect_result, ^scheduler, %Outcome{value: {:completed, result}} = outcome},
                   @effect_timeout

    assert result.content == "formatted:original\n"
    {:noreply, state} = MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

    assert Buffer.content(buffer) == "reloaded\n"
    assert File.read!(path) == "reloaded\n"
    refute Buffer.dirty?(buffer)
    assert OperationFeedback.selected(state.feedback.operation_feedback).status == :stale

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: buffer changed during formatting"
  end

  test "real format-on-save preserves an empty successful stdout" do
    {state, scheduler, path} = format_on_save_state("original\n", "stderr-first", "empty")
    buffer = state.workspace.buffers.active
    state = BufferManagement.execute(state, :save)

    assert_receive {:effect_result, ^scheduler, %Outcome{value: {:completed, result}} = outcome},
                   @effect_timeout

    assert result.content == ""
    assert result.diagnostics == "formatter warning: empty result\n"
    {:noreply, _state} = MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

    assert Buffer.content(buffer) == ""
    assert File.read!(path) == ""
  end

  test "nonzero formatter exit preserves the buffer and blocks format-on-save" do
    {state, scheduler, path} = format_on_save_state("original\n", "stdout-first", "failure")
    buffer = state.workspace.buffers.active
    state = BufferManagement.execute(state, :save)

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{value: {:failed, %FormatterFailure{} = failure}} = outcome},
                   @effect_timeout

    assert failure.exit_code == 7
    assert failure.stdout == "partial formatter output\n"
    assert failure.stderr == "formatter failed: invalid source\n"
    {:noreply, state} = MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

    assert Buffer.content(buffer) == "original\n"
    assert File.read!(path) == "original\n"

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: formatter failed"
  end

  test "explicit save preserves a destination created while formatting is pending" do
    Options.set_for_filetype(:elixir, :formatter, fixture_command("stdout-first", "success"))

    on_exit(fn ->
      Options.reset()
      Options.set(:clipboard, :none)
    end)

    task_supervisor = start_supervised!({Task.Supervisor, []}, id: make_ref())

    scheduler =
      start_supervised!(
        {EffectScheduler, task_supervisor: task_supervisor, observer: self()},
        id: make_ref()
      )

    :ok = EffectScheduler.attach(scheduler, self())

    state =
      TestHelpers.base_state(content: "", effect_scheduler: scheduler, rendering: :disabled)

    buffer = state.workspace.buffers.active
    target = Path.join(System.tmp_dir!(), "#{System.unique_integer([:positive])}-pending-save.ex")
    on_exit(fn -> File.rm(target) end)
    assert {:ok, _previous} = Buffer.set_option(buffer, :format_on_save, true)
    assert :ok = Buffer.insert_text(buffer, "local\n")

    state = BufferManagement.execute(state, {:execute_ex_command, {:save_as, [target]}})

    assert_receive {:effect_result, ^scheduler, %Outcome{value: {:completed, _result}} = outcome},
                   @effect_timeout

    File.write!(target, <<0, 1, 2, 255>>)
    {:noreply, state} = MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

    assert File.read!(target) == <<0, 1, 2, 255>>
    assert Buffer.content(buffer) == "formatted:local\n"
    assert Buffer.file_path(buffer) == nil
    assert Buffer.dirty?(buffer)

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "File exists: #{Path.basename(target)} (use :w! to override)"
  end

  test "explicit current-path save preserves an external change while formatting is pending" do
    {state, scheduler, path} = format_on_save_state("original\n", "stdout-first", "success")
    buffer = state.workspace.buffers.active
    original_path = Buffer.file_path(buffer)
    assert :ok = Buffer.insert_text(buffer, "local ")

    state = BufferManagement.execute(state, {:execute_ex_command, {:save_as, [path]}})

    assert_receive {:effect_result, ^scheduler, %Outcome{value: {:completed, _result}} = outcome},
                   @effect_timeout

    File.write!(path, <<0, 1, 2, 255>>)
    {:noreply, state} = MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

    assert File.read!(path) == <<0, 1, 2, 255>>
    assert Buffer.content(buffer) == "formatted:local original\n"
    assert Buffer.file_path(buffer) == original_path
    assert Buffer.dirty?(buffer)

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "WARNING: File changed on disk. Use :w! to force save."
  end

  @spec format_on_save_state(String.t(), String.t(), String.t()) ::
          {MingaEditor.State.t(), pid(), String.t()}
  defp format_on_save_state(content, order, outcome) do
    format_on_save_state(content, order, outcome, [])
  end

  @spec format_on_save_state(String.t(), String.t(), String.t(), [String.t()]) ::
          {MingaEditor.State.t(), pid(), String.t()}
  defp format_on_save_state(content, order, outcome, fixture_args) do
    Options.set_for_filetype(
      :elixir,
      :formatter,
      fixture_command(order, outcome, fixture_args)
    )

    task_supervisor = start_supervised!({Task.Supervisor, []}, id: make_ref())

    scheduler =
      start_supervised!(
        {EffectScheduler, task_supervisor: task_supervisor, observer: self()},
        id: make_ref()
      )

    :ok = EffectScheduler.attach(scheduler, self())

    state =
      TestHelpers.base_state(
        content: content,
        effect_scheduler: scheduler,
        rendering: :disabled
      )

    buffer = state.workspace.buffers.active
    path = Path.join(System.tmp_dir!(), "#{System.unique_integer([:positive])}-format-save.ex")
    on_exit(fn -> File.rm(path) end)
    :ok = Buffer.save_as(buffer, path)
    assert {:ok, _previous} = Buffer.set_option(buffer, :format_on_save, true)
    {state, scheduler, path}
  end

  @spec fixture_command(String.t(), String.t()) :: String.t()
  defp fixture_command(order, outcome), do: fixture_command(order, outcome, [])

  @spec fixture_command(String.t(), String.t(), [String.t()]) :: String.t()
  defp fixture_command(order, "barrier-success" = outcome, fixture_args) do
    "/usr/bin/env ERL_FLAGS='+S 1:1 +SDio 1 +SDcpu 1' " <>
      System.find_executable("elixir") <>
      " " <>
      Enum.map_join([@elixir_fixture, order, outcome | fixture_args], " ", &shell_escape/1)
  end

  defp fixture_command(order, outcome, []) do
    "/bin/sh " <> Enum.map_join([@shell_fixture, order, outcome], " ", &shell_escape/1)
  end

  @spec shell_escape(String.t()) :: String.t()
  defp shell_escape(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"
end
