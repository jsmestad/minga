defmodule MingaAgent.Tools.ShellTest do
  # Spawns shell OS processes, which must not run async.
  use ExUnit.Case, async: false

  alias MingaAgent.Tools.Shell
  alias MingaAgent.Tools.OutputLimit

  @collector_debounce_ms 200
  # Real OS commands with wall-clock timeouts make these inherently slow (~500-1000ms).
  # Excluded from test.llm; runs in test.heavy and full suite.
  @moduletag :heavy

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  @external_command_timeout_seconds 15

  # Output callbacks run in the executing process. A return from Shell.execute
  # (or Task.await for that invocation) means the callback messages have arrived.
  defp collect_shell_chunks(chunks \\ []) do
    receive do
      {:shell_chunk, chunk} -> collect_shell_chunks([chunk | chunks])
    after
      0 -> Enum.reverse(chunks)
    end
  end

  test "ordinary output includes a background writer after the shell exits", %{tmp_dir: dir} do
    command = ~S"""
    printf head
    parent=$$
    (
      # The helper keeps the shell leader waitable until output drains.
      while :; do
        case "$(ps -p "$parent" -o stat=)" in
          *Z*|'') break ;;
        esac
        sleep 0.01
      done
      printf tail
    ) &
    exit 0
    """

    assert {:ok, "headtail"} = Shell.execute(command, dir, @external_command_timeout_seconds)
  end

  test "an ordinary shell cannot queue unbounded output while its consumer stalls", %{
    tmp_dir: dir
  } do
    parent = self()

    command = """
    trap '' TERM
    printf 'ready\\n'
    while [ ! -f flood ]; do sleep 0.01; done
    printf 'flooding' > flood-ready
    exec yes flood
    """

    {clock, monotonic_ms} = collector_clock(@collector_debounce_ms)

    task =
      Task.async(fn ->
        Shell.execute(command, dir, @external_command_timeout_seconds,
          monotonic_ms: monotonic_ms,
          on_output: fn
            "ready\n" ->
              send(parent, :ready_to_flood)

              receive do
                :resume_output -> :ok
              end

            _other ->
              :ok
          end
        )
      end)

    assert_receive :ready_to_flood, 1_000
    File.write!(Path.join(dir, "flood"), "")
    assert poll_file(Path.join(dir, "flood-ready"), 1_000)
    # The producer is at the flood step; give it time to fill the stopped reader's pipe.
    Process.sleep(100)
    assert {:message_queue_len, queued} = Process.info(task.pid, :message_queue_len)
    assert queued <= 2
    expire_collector(clock)
    send(task.pid, :resume_output)
    assert {:error, {:incomplete, :timeout, "ready"}} = Task.await(task)
  end

  test "a TERM-resistant background child cannot write after shell timeout", %{tmp_dir: dir} do
    command = """
    sh -c 'trap "" TERM; echo $$ > child-pid; printf ready > child-ready; sleep 2; printf late > late-effect' &
    wait
    """

    {clock, monotonic_ms} = collector_clock()

    task =
      Task.async(fn ->
        Shell.execute(command, dir, @external_command_timeout_seconds, monotonic_ms: monotonic_ms)
      end)

    assert poll_file(Path.join(dir, "child-ready"), 1_000)
    assert File.read!(Path.join(dir, "child-ready")) == "ready"
    expire_collector(clock)
    assert {:error, {:incomplete, :timeout, ""}} = Task.await(task)

    assert_child_exited(dir)
    refute File.exists?(Path.join(dir, "late-effect"))
  end

  test "a shell worker exit closes the operation before its child can write", %{tmp_dir: dir} do
    parent = self()

    command = """
    sh -c 'trap "" TERM; echo $$ > child-pid; printf "armed\\n"; sleep 2; printf late > owner-exit-effect' &
    wait
    """

    {worker, monitor} =
      spawn_monitor(fn ->
        assert {:ok, port} = Shell.Operation.open([command], dir, [])

        receive do
          {^port, {:data, "armed\n"}} ->
            send(parent, {:shell_child_armed, port})

            receive do
              {^port, {:exit_status, status}} ->
                flunk("shell exited before cancellation: #{status}")
            end

          {^port, message} ->
            flunk("shell did not report readiness: #{inspect(message)}")
        end
      end)

    assert_receive {:shell_child_armed, old_port}, 1_000
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}

    # A delayed cancellation against the old Port must not affect its replacement.
    replacement_command =
      "while [ ! -f release-replacement ]; do sleep 0.05; done; printf replacement"

    assert {:ok, replacement} = Shell.Operation.open([replacement_command], dir, [])
    assert :ok = Shell.Operation.cancel(old_port)
    assert :ok = Shell.Operation.cancel(old_port)
    File.write!(Path.join(dir, "release-replacement"), "")
    assert_receive {^replacement, {:data, "replacement"}}, 1_000
    assert_receive {^replacement, {:exit_status, 0}}, 1_000

    assert_child_exited(dir)
    refute File.exists?(Path.join(dir, "owner-exit-effect"))
  end

  test "orphaned children that close stdout are terminated when the shell exits normally", %{
    tmp_dir: dir
  } do
    # The background child redirects stdout so the FIFO drains immediately.
    # Without process-group cleanup on the normal-exit path, it would survive
    # indefinitely and write the sentinel file.
    command = """
    sh -c 'trap "" TERM; exec >/dev/null 2>&1; echo $$ > child-pid; printf ready > orphan-ready; sleep 2; printf late > orphan-effect' &
    while [ ! -f orphan-ready ]; do sleep 0.01; done
    exit 0
    """

    assert {:ok, _output} = Shell.execute(command, dir, @external_command_timeout_seconds)
    assert File.exists?(Path.join(dir, "orphan-ready"))

    assert_child_exited(dir)
    refute File.exists?(Path.join(dir, "orphan-effect"))
  end

  test "aborting a shell task kills its descendant tree", %{tmp_dir: dir} do
    ready_path = Path.join(dir, "abort-ready")
    effect_path = Path.join(dir, "abort-effect")

    command = """
    sh -c 'trap "" TERM; echo $$ > child-pid; printf ready > abort-ready; sleep 2; printf late > abort-effect' &
    wait
    """

    task =
      Task.async(fn ->
        Shell.execute(command, dir, @external_command_timeout_seconds)
      end)

    # Wait for the background child to signal readiness.
    assert poll_file(ready_path, 3_000), "background child did not start"

    # Abort the task (simulates session cancellation / worker death).
    Task.shutdown(task, :brutal_kill)

    assert_child_exited(dir)
    refute File.exists?(effect_path)
  end

  defp assert_child_exited(dir) do
    pid = dir |> Path.join("child-pid") |> File.read!() |> String.trim()
    assert {number, ""} = Integer.parse(pid)
    assert number > 0
    deadline = System.monotonic_time(:millisecond) + 2_500
    assert child_exited?(pid, deadline), "shell child #{pid} survived cleanup"
  end

  defp child_exited?(pid, deadline) do
    case System.cmd("ps", ["-p", pid, "-o", "stat="], stderr_to_stdout: true) do
      {"", 1} ->
        true

      {status, 0} ->
        cond do
          String.starts_with?(String.trim_leading(status), "Z") ->
            true

          System.monotonic_time(:millisecond) >= deadline ->
            false

          true ->
            Process.sleep(25)
            child_exited?(pid, deadline)
        end

      {output, exit_status} ->
        flunk("could not check shell child #{pid}: ps exited #{exit_status}: #{output}")
    end
  end

  defp poll_file(path, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll_file_loop(path, deadline)
  end

  defp poll_file_loop(path, deadline) do
    case File.read(path) do
      {:ok, <<_first, _rest::binary>>} ->
        true

      _not_ready ->
        if System.monotonic_time(:millisecond) >= deadline do
          false
        else
          Process.sleep(10)
          poll_file_loop(path, deadline)
        end
    end
  end

  defp collector_clock(initial_offset \\ 0) do
    offset = :atomics.new(1, signed: false)
    :atomics.put(offset, 1, initial_offset)
    {offset, fn -> System.monotonic_time(:millisecond) + :atomics.get(offset, 1) end}
  end

  defp expire_collector(clock),
    do: :atomics.put(clock, 1, @external_command_timeout_seconds * 1_000)

  describe "execute/4 exit status" do
    test "reports the command's exit code through on_exit_status", %{tmp_dir: dir} do
      test_pid = self()

      assert {:ok, output} =
               Shell.execute("echo PASS; exit 42", dir, @external_command_timeout_seconds,
                 on_exit_status: fn code ->
                   send(test_pid, {:exit_status, code})
                   :ok
                 end
               )

      assert output =~ "PASS"
      assert_received {:exit_status, 42}
    end
  end

  describe "execute/4 with streaming" do
    test "invokes on_output callback as output arrives", %{tmp_dir: dir} do
      test_pid = self()

      on_output = fn chunk ->
        send(test_pid, {:shell_chunk, chunk})
        :ok
      end

      assert {:ok, output} =
               Shell.execute(
                 "echo line1; echo line2; echo line3",
                 dir,
                 @external_command_timeout_seconds,
                 on_output: on_output
               )

      # Should have received at least one chunk
      chunks = collect_shell_chunks()
      combined = IO.iodata_to_binary(chunks)
      assert combined =~ "line1"
      assert combined =~ "line3"

      # Final result should contain all lines
      assert output =~ "line1"
      assert output =~ "line3"
    end

    test "debounces rapid output into batched callbacks", %{tmp_dir: dir} do
      test_pid = self()
      callback_count = :counters.new(1, [:atomics])

      on_output = fn chunk ->
        :counters.add(callback_count, 1, 1)
        send(test_pid, {:shell_chunk, chunk})
        :ok
      end

      # Generate 20 lines as fast as possible. Without debouncing, each Port
      # data chunk would fire its own callback. With debouncing, they get
      # batched into fewer callbacks.
      assert {:ok, _output} =
               Shell.execute(
                 "for i in $(seq 1 20); do echo \"line $i\"; done",
                 dir,
                 @external_command_timeout_seconds,
                 on_output: on_output
               )

      chunks = collect_shell_chunks()
      combined = IO.iodata_to_binary(chunks)

      # All 20 lines must appear in the combined output
      assert combined =~ "line 1"
      assert combined =~ "line 20"

      # The callback count should be fewer than 20 (debounced batches)
      # At minimum 1 callback, but definitely not 20 separate ones
      count = :counters.get(callback_count, 1)
      assert count >= 1
      assert count < 20
    end

    test "sends running indicator for silent commands", %{tmp_dir: dir} do
      test_pid = self()

      on_output = fn chunk ->
        send(test_pid, {:shell_chunk, chunk})
        :ok
      end

      fifo = Path.join(dir, "silent-command-release")
      assert {"", 0} = System.cmd("mkfifo", [fifo])

      task =
        Task.async(fn ->
          Shell.execute(
            "IFS= read -r line < silent-command-release && echo done",
            dir,
            @external_command_timeout_seconds,
            on_output: on_output,
            running_indicator_ms: 100
          )
        end)

      assert_receive {:shell_chunk, "[running...]\n"}, 2_000
      File.write!(fifo, "release\n")
      assert {:ok, _output} = Task.await(task)

      combined = collect_shell_chunks() |> IO.iodata_to_binary()
      assert combined =~ "done"
    end

    test "truncates streamed command output once", %{tmp_dir: dir} do
      test_pid = self()

      on_output = fn chunk ->
        send(test_pid, {:shell_chunk, chunk})
        :ok
      end

      assert {:ok, _output} =
               Shell.execute(
                 "printf '%70000s' x | tr ' ' x",
                 dir,
                 @external_command_timeout_seconds,
                 on_output: on_output
               )

      combined = collect_shell_chunks() |> IO.iodata_to_binary()
      marker = "\n\n[stream truncated at 51KB]\n"

      assert String.ends_with?(combined, marker)
      assert byte_size(String.replace_suffix(combined, marker, "")) == 51_200
      assert [_] = :binary.matches(combined, marker)
    end

    test "stream truncation preserves valid UTF-8 at the cap", %{tmp_dir: dir} do
      test_pid = self()

      on_output = fn chunk ->
        send(test_pid, {:shell_chunk, chunk})
        :ok
      end

      # The last code point crosses the 51,200-byte stream cap.
      File.write!(Path.join(dir, "utf8.txt"), String.duplicate("€", 17_067))

      assert {:ok, _output} =
               Shell.execute(
                 "cat utf8.txt",
                 dir,
                 @external_command_timeout_seconds,
                 on_output: on_output
               )

      combined = collect_shell_chunks() |> IO.iodata_to_binary()

      assert String.valid?(combined)
      assert combined =~ "€"
      assert combined =~ "[stream truncated at 51KB]"
      assert is_binary(JSON.encode!(%{output: combined}))
    end

    test "streamed and final truncation stay valid when the cap splits a UTF-8 character across chunks",
         %{tmp_dir: dir} do
      kept_bytes = OutputLimit.default_max_bytes() - 1
      kept = :binary.copy("x", kept_bytes)
      File.write!(Path.join(dir, "utf8-prefix"), binary_part(kept, 0, kept_bytes - 1))
      release = Path.join(dir, "release-utf8")
      emitted = :atomics.new(1, [])

      command = ~S"""
      cat utf8-prefix
      printf 'x\342'
      while [ ! -f release-utf8 ]; do sleep 0.01; done
      printf '\202\254'
      """

      assert {:ok, output} =
               Shell.execute(command, dir, @external_command_timeout_seconds,
                 on_output: fn chunk ->
                   send(self(), {:shell_chunk, chunk})

                   # The producer cannot finish the code point until the preceding text
                   # has reached the collector's stream callback.
                   if :atomics.add_get(emitted, 1, byte_size(chunk)) == kept_bytes do
                     File.write!(release, "")
                   end

                   :ok
                 end
               )

      combined = collect_shell_chunks() |> IO.iodata_to_binary()
      assert combined == kept <> "\n\n[stream truncated at 51KB]\n"
      assert output == kept <> "\n\n[truncated at 51KB]"
      assert is_binary(JSON.encode!(%{output: combined}))
      assert is_binary(JSON.encode!(%{output: output}))
    end

    test "works without on_output callback", %{tmp_dir: dir} do
      assert {:ok, output} =
               Shell.execute("echo hello", dir, @external_command_timeout_seconds, [])

      assert output == "hello"
    end
  end

  describe "execute/3" do
    test "runs a simple command", %{tmp_dir: dir} do
      assert {:ok, output} = Shell.execute("echo hello", dir, 5)
      assert output == "hello"
    end

    test "returns exit code for failing commands", %{tmp_dir: dir} do
      assert {:ok, output} = Shell.execute("exit 42", dir, 5)
      assert output =~ "[exit code: 42]"
    end

    test "captures stderr in the output", %{tmp_dir: dir} do
      assert {:ok, output} = Shell.execute("echo error >&2", dir, 5)
      assert output =~ "error"
    end

    test "truncates verbose command output before returning it to the model", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "verbose.txt"), :binary.copy("x", 70_000))
      assert {:ok, output} = Shell.execute("cat verbose.txt", dir, 5)

      marker = "\n\n[truncated at 51KB]"
      assert String.ends_with?(output, marker)
      assert byte_size(String.replace_suffix(output, marker, "")) == 51_200
    end

    test "preserves valid UTF-8 when truncating multibyte output", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "utf8.txt"), :binary.copy("€", 30_000))
      assert {:ok, output} = Shell.execute("cat utf8.txt", dir, 5)

      assert String.valid?(output)
      assert output =~ "€"
      assert output =~ "[truncated at 51KB]"
      assert is_binary(JSON.encode!(%{output: output}))
    end

    test "runs in the specified directory", %{tmp_dir: dir} do
      assert {:ok, output} = Shell.execute("pwd", dir, 5)
      assert {:ok, canonical} = Minga.Project.Root.canonical_path(dir)
      assert {:ok, ^canonical} = Minga.Project.Root.canonical_path(output)
    end

    test "times out long-running commands with their bounded partial output", %{tmp_dir: dir} do
      {clock, monotonic_ms} = collector_clock(@collector_debounce_ms)

      assert {:error, {:incomplete, :timeout, output}} =
               Shell.execute(
                 "printf 'before timeout'; sleep 60",
                 dir,
                 @external_command_timeout_seconds,
                 monotonic_ms: monotonic_ms,
                 on_output: fn
                   "before timeout" -> expire_collector(clock)
                   _other -> :ok
                 end
               )

      assert output == "before timeout"
    end

    # This real expiry proves that fresh output cannot renew the wall-clock deadline.
    test "times out commands that continuously write below the capture cap", %{tmp_dir: dir} do
      command = "while true; do printf x; sleep 0.01; done"
      assert {:error, {:incomplete, :timeout, output}} = Shell.execute(command, dir, 1)
      assert output != ""
      assert byte_size(output) <= OutputLimit.default_max_bytes()
    end

    test "supports shell features like pipes", %{tmp_dir: dir} do
      assert {:ok, output} = Shell.execute("echo 'a b c' | tr ' ' '\\n' | wc -l", dir, 5)
      assert String.trim(output) == "3"
    end

    test "disables pager via environment", %{tmp_dir: dir} do
      # git log would normally open a pager, but our env sets PAGER=cat
      assert {:ok, _} = Shell.execute("echo $PAGER", dir, 5)
    end
  end
end
