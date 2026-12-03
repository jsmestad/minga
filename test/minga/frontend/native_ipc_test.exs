defmodule Minga.Frontend.NativeIPCTest do
  # Not async: FIFO coverage invokes the OS mkfifo utility.
  use ExUnit.Case, async: false

  import Bitwise

  alias MingaEditor.NativeIPC.Endpoint
  alias MingaEditor.NativeIPC.Identity
  alias MingaEditor.NativeIPC.Server
  alias MingaEditor.NativeIPC.Supervisor, as: IPCSupervisor
  alias Minga.Frontend.WaitRequests

  setup do
    suffix = System.unique_integer([:positive])
    # AF_UNIX socket paths are capped near 100 bytes, so keep the test runtime parent short.
    runtime_parent = Path.join("/tmp", "minga-ipc-#{suffix}")
    runtime_dir = Path.join(runtime_parent, "com.minga.editor")
    rejected_target = runtime_parent <> "-target"
    registry = Module.concat(__MODULE__, "Events#{suffix}")
    tasks = Module.concat(__MODULE__, "Tasks#{suffix}")
    File.rm_rf!(runtime_parent)
    File.rm_rf!(rejected_target)
    File.mkdir!(runtime_parent)
    File.chmod!(runtime_parent, 0o700)
    start_supervised!({Registry, keys: :duplicate, name: registry})
    tracker = start_supervised!({WaitRequests, name: nil, events_registry: registry})

    buffer =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    owner = self()
    opens = :atomics.new(2, [])

    open_wait = fn path, editor_mode?, request_id, waiter, _editor, wait_tracker ->
      :atomics.add(opens, 2, 1)
      send(owner, {:opened, path, editor_mode?, request_id})
      WaitRequests.register(buffer, path, request_id, waiter, wait_tracker)
    end

    open_request = fn path, editor_mode?, _editor ->
      :atomics.add(opens, 1, 1)
      send(owner, {:open_request, path, editor_mode?})
      :ok
    end

    open_receipt = fn path, editor_mode?, receipt, receipt_server, _editor ->
      {:ok, _applied} = Server.operation_applied(receipt_server, receipt.operation_id, 3, 7)
      send(owner, {:receipt_opened, path, editor_mode?, receipt, receipt_server})
      :ok
    end

    inspect_request = fn identity, continuation, choice_limit, _editor ->
      send(owner, {:inspect_request, continuation, choice_limit})

      {:ok,
       %{
         "version" => 1,
         "type" => "inspection",
         "app_instance_id" => identity.app_instance_id,
         "core_instance_id" => identity.core_instance_id,
         "revision" => "7",
         "authoritative" => %{"tabs" => []},
         "presented" => %{"status" => "committed_not_native_observed"}
       }}
    end

    navigation_request = fn identity, command, receipt, receipt_server, _editor ->
      send(owner, {:navigation_request, identity, command, receipt})

      case command do
        %{tab_id: 99} ->
          :ok =
            Server.finish_operation(
              receipt_server,
              receipt.operation_id,
              :rejected,
              nil,
              nil,
              "tab_not_found"
            )

        _command ->
          {:ok, _applied} = Server.operation_applied(receipt_server, receipt.operation_id, 1, 8)
          :ok = Server.finish_operation(receipt_server, receipt.operation_id, :applied)
      end
    end

    euid = File.stat!(File.cwd!()).uid
    app_pid = System.pid() |> String.to_integer()

    supervisor =
      start_supervised!(
        {IPCSupervisor,
         name: nil,
         server_name: nil,
         task_supervisor_name: tasks,
         runtime_parent: runtime_parent,
         runtime_dir: runtime_dir,
         app_instance_id: "app-instance-1234567890",
         app_pid: app_pid,
         euid: euid,
         launch_nonce: "launch-nonce-123456",
         wait_tracker: tracker,
         open_wait: open_wait,
         open_request: open_request,
         open_receipt: open_receipt,
         inspect_request: inspect_request,
         navigation_request: navigation_request,
         kill_checker: fn ^app_pid -> true end}
      )

    on_exit(fn ->
      send(buffer, :stop)
      File.rm_rf!(runtime_parent)
      File.rm_rf!(rejected_target)
    end)

    descriptor = runtime_dir |> Path.join("current.json") |> File.read!() |> JSON.decode!()

    %{
      app_pid: app_pid,
      buffer: buffer,
      descriptor: descriptor,
      opens: opens,
      runtime_dir: runtime_dir,
      runtime_parent: runtime_parent,
      supervisor: supervisor,
      tracker: tracker
    }
  end

  test "publishes private descriptor and socket entries", ctx do
    directory = File.lstat!(ctx.runtime_dir)
    descriptor = File.lstat!(Path.join(ctx.runtime_dir, "current.json"))
    socket = File.lstat!(ctx.descriptor["socket_path"])

    assert directory.type == :directory
    assert (directory.mode &&& 0o777) == 0o700
    assert descriptor.type == :regular
    assert (descriptor.mode &&& 0o777) == 0o600
    assert socket.type == :other
    assert (socket.mode &&& 0o777) == 0o600
    assert ctx.descriptor["version"] == 1
    assert byte_size(Base.url_decode64!(ctx.descriptor["token"], padding: false)) == 32
  end

  test "development and production publish independent endpoints under one runtime parent", ctx do
    suffix = System.unique_integer([:positive])
    production_descriptor = Path.join(ctx.runtime_dir, "current.json")

    {IPCSupervisor,
     name: nil,
     server_name: nil,
     task_supervisor_name: Module.concat(__MODULE__, "DevelopmentTasks#{suffix}"),
     runtime_parent: ctx.runtime_parent,
     development: true,
     app_instance_id: "development-instance-123456",
     app_pid: ctx.app_pid,
     euid: File.stat!(ctx.runtime_parent).uid,
     kill_checker: fn _pid -> true end}
    |> Supervisor.child_spec(id: :development_ipc)
    |> start_supervised!()

    development_dir = Path.join(ctx.runtime_parent, "com.minga.dev")
    development = development_dir |> Path.join("current.json") |> File.read!() |> JSON.decode!()

    assert Path.dirname(development["socket_path"]) == development_dir
    assert development["app_instance_id"] != ctx.descriptor["app_instance_id"]
    assert production_descriptor |> File.read!() |> JSON.decode!() == ctx.descriptor
  end

  test "refuses a symlinked runtime directory", ctx do
    suffix = System.unique_integer([:positive])
    rejected_parent = Path.join(System.tmp_dir!(), "minga-native-ipc-rejected-#{suffix}")
    symlink_runtime = Path.join(rejected_parent, "com.minga.editor")
    target = rejected_parent <> "-target"
    File.rm_rf!(rejected_parent)
    File.rm_rf!(target)
    File.mkdir!(rejected_parent)
    File.chmod!(rejected_parent, 0o700)
    File.mkdir!(target)
    File.chmod!(target, 0o700)
    File.ln_s!(target, symlink_runtime)

    on_exit(fn ->
      File.rm_rf!(rejected_parent)
      File.rm_rf!(target)
    end)

    previous_trap = Process.flag(:trap_exit, true)

    result =
      IPCSupervisor.start_link(
        name: nil,
        server_name: nil,
        task_supervisor_name: Module.concat(__MODULE__, "RejectedTasks#{suffix}"),
        runtime_parent: rejected_parent,
        runtime_dir: symlink_runtime,
        app_instance_id: "app-instance-1234567890",
        app_pid: ctx.app_pid,
        euid: File.stat!(File.cwd!()).uid,
        kill_checker: fn _pid -> true end
      )

    receive do
      {:EXIT, _pid, _reason} -> :ok
    after
      0 -> :ok
    end

    Process.flag(:trap_exit, previous_trap)
    assert {:error, {:shutdown, {:failed_to_start_child, _, reason}}} = result
    assert inspect(reason) =~ "insecure_runtime_entry"
  end

  test "endpoint rolls back listener socket and temp descriptor when descriptor publication fails",
       ctx do
    suffix = System.unique_integer([:positive])
    parent = Path.join("/tmp", "minga-native-ipc-rollback-#{suffix}")
    runtime_dir = Path.join(parent, "com.minga.editor")
    blocker = Path.join(runtime_dir, "current.json")
    File.rm_rf!(parent)
    File.mkdir!(parent)
    File.chmod!(parent, 0o700)
    File.mkdir!(runtime_dir)
    File.chmod!(runtime_dir, 0o700)
    File.mkdir!(blocker)

    on_exit(fn -> File.rm_rf!(parent) end)

    assert {:error, :eisdir} =
             Endpoint.open(runtime_dir: runtime_dir, identity_base: endpoint_base(ctx))

    assert File.dir?(blocker)
    entries = File.ls!(runtime_dir)
    refute Enum.any?(entries, &String.starts_with?(&1, "control-"))
    refute Enum.any?(entries, &String.starts_with?(&1, "current.json.tmp-"))
    assert entries == ["current.json"]
  end

  test "endpoint close is idempotent and removes only the current generation", ctx do
    suffix = System.unique_integer([:positive])
    runtime_dir = Path.join("/tmp", "minga-native-ipc-close-#{suffix}")
    File.rm_rf!(runtime_dir)
    File.mkdir!(runtime_dir)
    File.chmod!(runtime_dir, 0o700)

    on_exit(fn -> File.rm_rf!(runtime_dir) end)

    assert {:ok, endpoint} =
             Endpoint.open(runtime_dir: runtime_dir, identity_base: endpoint_base(ctx))

    descriptor_path = Path.join(runtime_dir, "current.json")
    descriptor = JSON.decode!(File.read!(descriptor_path))
    socket = File.lstat!(endpoint.identity.socket_path)
    descriptor_stat = File.lstat!(descriptor_path)
    assert socket.type == :other
    assert (socket.mode &&& 0o777) == 0o600
    assert descriptor_stat.type == :regular
    assert (descriptor_stat.mode &&& 0o777) == 0o600
    assert descriptor["core_instance_id"] == endpoint.identity.core_instance_id

    assert :ok = Endpoint.close(endpoint)
    assert :ok = Endpoint.close(endpoint)
    refute File.exists?(endpoint.identity.socket_path)
    refute File.exists?(descriptor_path)

    assert {:ok, replacement} =
             Endpoint.open(runtime_dir: runtime_dir, identity_base: endpoint_base(ctx))

    stale_descriptor =
      replacement.identity
      |> Identity.descriptor(1)
      |> Map.put(:core_instance_id, "replacement-core")

    File.write!(descriptor_path, JSON.encode!(stale_descriptor) <> "\n")
    File.chmod!(descriptor_path, 0o600)

    assert :ok = Endpoint.close(replacement)
    assert JSON.decode!(File.read!(descriptor_path))["core_instance_id"] == "replacement-core"
  end

  test "authenticates a real AF_UNIX probe and rejects a substituted token", ctx do
    socket = connect(ctx.descriptor)
    send_json(socket, hello(ctx.descriptor))
    send_json(socket, %{"version" => 1, "type" => "probe"})
    assert %{"type" => "ready", "app_pid" => app_pid} = recv_json(socket)
    assert app_pid == ctx.app_pid
    :gen_tcp.close(socket)

    bad_socket = connect(ctx.descriptor)
    send_json(bad_socket, %{hello(ctx.descriptor) | "token" => String.duplicate("x", 43)})
    assert %{"type" => "error", "message" => "authentication failed"} = recv_json(bad_socket)
    assert {:error, :closed} = :gen_tcp.recv(bad_socket, 0, 1_000)
  end

  test "reports finite semantic capabilities and bounded inspection", ctx do
    capabilities_socket = connect(ctx.descriptor)
    send_json(capabilities_socket, hello(ctx.descriptor))
    send_json(capabilities_socket, %{"version" => 1, "type" => "capabilities"})

    assert %{
             "type" => "capabilities",
             "commands" => commands,
             "limits" => %{"maximum_frame_bytes" => 65_536}
           } = recv_json(capabilities_socket)

    assert "goto_location" in commands
    assert "activate_picker_choice" in commands
    :gen_tcp.close(capabilities_socket)

    inspect_socket = connect(ctx.descriptor)
    send_json(inspect_socket, hello(ctx.descriptor))

    send_json(inspect_socket, %{
      "version" => 1,
      "type" => "inspect",
      "continuation" => "page-token",
      "choice_limit" => 9
    })

    assert %{
             "type" => "inspection",
             "app_instance_id" => "app-instance-1234567890",
             "core_instance_id" => core_id,
             "revision" => "7"
           } = recv_json(inspect_socket)

    assert core_id == ctx.descriptor["core_instance_id"]
    assert_receive {:inspect_request, "page-token", 9}
    :gen_tcp.close(inspect_socket)
  end

  test "rejects malformed inspect fields before calling the Editor", ctx do
    for invalid <- [
          %{"continuation" => 7},
          %{"choice_limit" => 0},
          %{"choice_limit" => 26},
          %{"choice_limit" => "9"},
          %{"unexpected" => true}
        ] do
      socket = connect(ctx.descriptor)
      send_json(socket, hello(ctx.descriptor))
      send_json(socket, Map.merge(%{"version" => 1, "type" => "inspect"}, invalid))

      assert %{
               "type" => "error",
               "code" => "invalid_inspect_request",
               "stale_target" => false
             } = recv_json(socket)

      assert {:error, :closed} = :gen_tcp.recv(socket, 0, 1_000)
    end

    refute_receive {:inspect_request, _, _}
  end

  test "rejects malformed navigation fields before admission", ctx do
    before_counts = Server.operation_counts(server(ctx.supervisor))

    invalid_commands = [
      %{
        "type" => "goto_location",
        "tab_id" => 1,
        "pane_id" => 1,
        "target_token" => "1",
        "buffer_id" => "2",
        "buffer_revision" => 0,
        "line" => 0,
        "column" => 0
      },
      %{
        "type" => "goto_location",
        "tab_id" => 1,
        "pane_id" => 1,
        "target_token" => "1",
        "buffer_id" => "2",
        "buffer_revision" => 0,
        "line" => 1,
        "column" => -1
      },
      %{
        "type" => "focus_pane",
        "tab_id" => "one",
        "pane_id" => 1,
        "target_token" => "1"
      },
      %{
        "type" => "select_tab",
        "tab_id" => 1,
        "target_token" => "1",
        "deadline_ms" => "soon"
      },
      %{
        "type" => "select_tab",
        "tab_id" => 1,
        "target_token" => "1",
        "deadline_ms" => 30_001
      },
      %{
        "type" => "select_tab",
        "tab_id" => 1,
        "target_token" => "1",
        "unexpected" => true
      }
    ]

    for invalid <- invalid_commands do
      socket = connect(ctx.descriptor)
      send_json(socket, hello(ctx.descriptor))

      send_json(
        socket,
        Map.merge(
          %{
            "version" => 1,
            "app_instance_id" => ctx.descriptor["app_instance_id"],
            "core_instance_id" => ctx.descriptor["core_instance_id"]
          },
          invalid
        )
      )

      assert %{
               "type" => "error",
               "code" => "invalid_navigation_request",
               "stale_target" => false
             } = recv_json(socket)
    end

    assert Server.operation_counts(server(ctx.supervisor)) == before_counts
    refute_receive {:navigation_request, _, _, _}
  end

  test "admits one typed semantic operation and returns its non-replayed receipt", ctx do
    socket = connect(ctx.descriptor)
    send_json(socket, hello(ctx.descriptor))

    send_json(socket, %{
      "version" => 1,
      "type" => "select_tab",
      "app_instance_id" => ctx.descriptor["app_instance_id"],
      "core_instance_id" => ctx.descriptor["core_instance_id"],
      "tab_id" => 4,
      "target_token" => "9223372036854775811",
      "deadline_ms" => 1_000
    })

    assert %{"type" => "accepted", "receipt" => accepted} = recv_json(socket)
    assert accepted["kind"] == "select_tab"
    assert accepted["target"]["token"] == "9223372036854775811"

    assert_receive {:navigation_request, identity, command, receipt}
    assert identity.core_instance_id == ctx.descriptor["core_instance_id"]
    assert command.kind == :select_tab
    assert command.tab_id == 4
    assert receipt.operation_id |> Integer.to_string() == accepted["operation_id"]

    assert %{"type" => "progress", "receipt" => %{"outcome" => "applied"}} =
             recv_json(socket)

    assert %{"type" => "completed", "receipt" => completed} = recv_json(socket)
    assert completed["operation_id"] == accepted["operation_id"]
    :gen_tcp.close(socket)

    lookup = connect(ctx.descriptor)
    send_json(lookup, hello(ctx.descriptor))

    send_json(lookup, %{
      "version" => 1,
      "type" => "operation_lookup",
      "app_instance_id" => ctx.descriptor["app_instance_id"],
      "core_instance_id" => ctx.descriptor["core_instance_id"],
      "operation_id" => accepted["operation_id"]
    })

    assert %{"type" => "receipt", "receipt" => ^completed} = recv_json(lookup)
    refute_receive {:navigation_request, _, _, _}
  end

  test "concurrent semantic clients keep exact targets and independent receipts", ctx do
    results =
      1..8
      |> Task.async_stream(
        fn tab_id ->
          socket = connect(ctx.descriptor)
          send_json(socket, hello(ctx.descriptor))

          send_json(socket, %{
            "version" => 1,
            "type" => "select_tab",
            "app_instance_id" => ctx.descriptor["app_instance_id"],
            "core_instance_id" => ctx.descriptor["core_instance_id"],
            "tab_id" => tab_id,
            "target_token" => Integer.to_string(10_000 + tab_id),
            "deadline_ms" => 1_000
          })

          %{"type" => "accepted", "receipt" => accepted} = recv_json(socket)
          %{"type" => "progress", "receipt" => %{"outcome" => "applied"}} = recv_json(socket)
          %{"type" => "completed", "receipt" => completed} = recv_json(socket)
          :gen_tcp.close(socket)
          {tab_id, accepted, completed}
        end,
        max_concurrency: 8,
        ordered: false,
        timeout: 5_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.map(results, &elem(&1, 0)) |> Enum.sort() == Enum.to_list(1..8)

    operation_ids =
      Enum.map(results, fn {tab_id, accepted, completed} ->
        assert accepted["target"]["tab_id"] == tab_id
        assert accepted["target"]["token"] == Integer.to_string(10_000 + tab_id)
        assert completed["operation_id"] == accepted["operation_id"]
        accepted["operation_id"]
      end)

    assert operation_ids |> Enum.uniq() |> length() == 8

    commands =
      Enum.map(1..8, fn _index ->
        assert_receive {:navigation_request, _identity, command, receipt}
        {command.tab_id, command.target_token, receipt.operation_id}
      end)

    assert Enum.map(commands, &elem(&1, 0)) |> Enum.sort() == Enum.to_list(1..8)
    assert Enum.map(commands, &elem(&1, 1)) |> Enum.sort() == Enum.to_list(10_001..10_008)
    assert Enum.map(commands, &elem(&1, 2)) |> Enum.uniq() |> length() == 8
  end

  test "rejects stale command identity before admission", ctx do
    before_counts = Server.operation_counts(server(ctx.supervisor))
    socket = connect(ctx.descriptor)
    send_json(socket, hello(ctx.descriptor))

    send_json(socket, %{
      "version" => 1,
      "type" => "focus_pane",
      "app_instance_id" => ctx.descriptor["app_instance_id"],
      "core_instance_id" => "old-core",
      "tab_id" => 1,
      "pane_id" => 1,
      "target_token" => "1"
    })

    assert %{
             "type" => "error",
             "code" => "core_replaced",
             "stale_target" => true,
             "message" => message
           } = recv_json(socket)

    assert message =~ "core_replaced"
    assert Server.operation_counts(server(ctx.supervisor)) == before_counts
    refute_receive {:navigation_request, _, _, _}
  end

  test "returns a stable structured stale-target rejection after admission", ctx do
    socket = connect(ctx.descriptor)
    send_json(socket, hello(ctx.descriptor))

    send_json(socket, %{
      "version" => 1,
      "type" => "select_tab",
      "app_instance_id" => ctx.descriptor["app_instance_id"],
      "core_instance_id" => ctx.descriptor["core_instance_id"],
      "tab_id" => 99,
      "target_token" => "100"
    })

    assert %{"type" => "accepted", "receipt" => accepted} = recv_json(socket)
    assert_receive {:navigation_request, _, %{tab_id: 99}, _}

    assert %{
             "type" => "progress",
             "receipt" => %{
               "phase" => "terminal",
               "outcome" => "rejected",
               "result_code" => "tab_not_found",
               "rejection" => %{"code" => "tab_not_found", "stale_target" => true}
             }
           } = recv_json(socket)

    assert %{
             "type" => "completed",
             "receipt" => %{
               "operation_id" => operation_id,
               "result_code" => "tab_not_found"
             }
           } = recv_json(socket)

    assert operation_id == accepted["operation_id"]
  end

  test "native opens allow files and directories while wait remains file-only", ctx do
    regular = Path.join(ctx.runtime_parent, "regular.txt")
    symlink = Path.join(ctx.runtime_parent, "regular-link.txt")
    missing = Path.join(ctx.runtime_parent, "new.txt")
    fifo = Path.join(ctx.runtime_parent, "named-pipe")
    directory = Path.join(ctx.runtime_parent, "directory")
    File.write!(regular, "ok\n")
    File.ln_s!(regular, symlink)
    File.mkdir!(directory)
    assert {"", 0} = System.cmd("mkfifo", [fifo])

    socket = connect(ctx.descriptor)
    send_json(socket, hello(ctx.descriptor))

    send_json(socket, %{
      "version" => 1,
      "type" => "open",
      "paths" => [missing, regular, symlink, directory],
      "editor" => true
    })

    assert %{"type" => "completed", "exit_code" => 0} = recv_json(socket)
    assert_receive {:open_request, ^missing, true}
    assert_receive {:open_request, ^regular, true}
    assert_receive {:open_request, ^symlink, true}
    assert_receive {:open_request, ^directory, true}
    :gen_tcp.close(socket)

    for target <- [fifo, "/dev/null"] do
      socket = connect(ctx.descriptor)
      send_json(socket, hello(ctx.descriptor))
      send_json(socket, %{"version" => 1, "type" => "open", "paths" => [target]})

      assert %{
               "type" => "completed",
               "exit_code" => 1,
               "message" => message
             } = recv_json(socket)

      assert message =~ "unsupported_native_ipc_target"
      assert :atomics.get(ctx.opens, 1) == 4
      :gen_tcp.close(socket)
    end

    for target <- [directory, fifo] do
      wait_socket = connect(ctx.descriptor)
      send_json(wait_socket, hello(ctx.descriptor))
      send_json(wait_socket, %{"version" => 1, "type" => "open_wait", "path" => target})

      assert %{
               "type" => "completed",
               "request_id" => request_id,
               "exit_code" => 1,
               "message" => wait_message
             } = recv_json(wait_socket)

      assert wait_message =~ "unsupported_native_ipc_target"
      assert :atomics.get(ctx.opens, 2) == 0

      send_json(wait_socket, %{
        "version" => 1,
        "type" => "completion_ack",
        "request_id" => request_id
      })

      :gen_tcp.close(wait_socket)
    end
  end

  test "wait acceptance is synchronous and target-aware", ctx do
    target = Path.expand("native-ipc-target.txt")
    socket = connect(ctx.descriptor)
    send_json(socket, hello(ctx.descriptor))
    send_json(socket, %{"version" => 1, "type" => "open_wait", "path" => target})

    assert_receive {:opened, ^target, false, request_id}, 1_000

    assert %{
             "type" => "accepted",
             "request_id" => ^request_id,
             "app_pid" => app_pid
           } = recv_json(socket)

    assert app_pid == ctx.app_pid
    assert :ok = WaitRequests.accept(ctx.buffer, Path.expand("different.txt"), ctx.tracker)
    assert {:error, :timeout} = :gen_tcp.recv(socket, 0, 50)
    assert :ok = WaitRequests.accept(ctx.buffer, target, ctx.tracker)

    assert %{"type" => "completed", "request_id" => ^request_id, "exit_code" => 0} =
             recv_json(socket)

    send_json(socket, %{"version" => 1, "type" => "completion_ack", "request_id" => request_id})
    assert :ok = WaitRequests.await_acknowledgements(1_000, ctx.tracker)
  end

  test "an accepted request terminates when the wait tracker exits", ctx do
    target = Path.expand("tracker-exit-target.txt")
    socket = connect(ctx.descriptor)
    send_json(socket, hello(ctx.descriptor))
    send_json(socket, %{"version" => 1, "type" => "open_wait", "path" => target})
    assert %{"type" => "accepted", "request_id" => request_id} = recv_json(socket)

    GenServer.stop(ctx.tracker, :shutdown)

    assert %{
             "type" => "completed",
             "request_id" => ^request_id,
             "exit_code" => 1,
             "message" => "wait tracker exited before completion"
           } = recv_json(socket)

    send_json(socket, %{"version" => 1, "type" => "completion_ack", "request_id" => request_id})
  end

  test "endpoint restart disconnects an accepted request", ctx do
    target = Path.expand("restart-target.txt")
    socket = connect(ctx.descriptor)
    send_json(socket, hello(ctx.descriptor))
    send_json(socket, %{"version" => 1, "type" => "open_wait", "path" => target})
    assert %{"type" => "accepted"} = recv_json(socket)

    assert :ok = Supervisor.stop(ctx.supervisor)
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, 1_000)
  end

  test "cancelling an operation wait reports cancellation and preserves the applied action",
       ctx do
    target = Path.join(ctx.runtime_parent, "cancelled-operation-wait.txt")
    socket = connect(ctx.descriptor)
    send_json(socket, hello(ctx.descriptor))

    send_json(socket, %{
      "version" => 1,
      "type" => "open_ready",
      "path" => target,
      "deadline_ms" => 5_000
    })

    assert %{"type" => "accepted", "receipt" => accepted} = recv_json(socket)
    assert_receive {:receipt_opened, ^target, false, receipt, server}, 1_000
    assert accepted["operation_id"] == Integer.to_string(receipt.operation_id)
    assert %{"type" => "progress", "receipt" => %{"phase" => "applied"}} = recv_json(socket)

    send_json(socket, %{
      "version" => 1,
      "type" => "cancel_wait",
      "operation_id" => Integer.to_string(receipt.operation_id)
    })

    assert %{
             "type" => "operation_result",
             "observation" => "wait",
             "result" => "cancelled"
           } = recv_json(socket)

    assert {:ok, persisted} =
             Server.lookup_operation(
               server,
               receipt.app_instance_id,
               receipt.core_instance_id,
               receipt.operation_id
             )

    assert persisted.phase == :applied
    assert Server.operation_counts(server).waiters == 0
  end

  defp endpoint_base(ctx) do
    %{
      app_instance_id: "app-instance-1234567890",
      core_instance_id: unique_secret(16),
      app_pid: ctx.app_pid,
      euid: File.stat!(File.cwd!()).uid,
      launch_nonce: "launch-nonce-123456",
      token: unique_secret(32)
    }
  end

  defp server(supervisor) do
    supervisor
    |> Supervisor.which_children()
    |> Enum.find_value(fn
      {MingaEditor.NativeIPC.Server, pid, :worker, _modules} -> pid
      _child -> nil
    end)
  end

  defp unique_secret(bytes),
    do: bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  defp connect(descriptor) do
    {:ok, socket} =
      :gen_tcp.connect({:local, descriptor["socket_path"]}, 0, [
        :binary,
        {:active, false},
        {:packet, 4}
      ])

    socket
  end

  defp hello(descriptor) do
    %{
      "version" => 1,
      "type" => "hello",
      "app_instance_id" => descriptor["app_instance_id"],
      "core_instance_id" => descriptor["core_instance_id"],
      "token" => descriptor["token"],
      "expected_launch_nonce" => descriptor["launch_nonce"]
    }
  end

  defp send_json(socket, value), do: :ok = :gen_tcp.send(socket, JSON.encode!(value))

  defp recv_json(socket) do
    {:ok, payload} = :gen_tcp.recv(socket, 0, 1_000)
    JSON.decode!(payload)
  end
end
