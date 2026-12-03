defmodule Minga.Parser.PoolTest do
  @moduledoc """
  A pool of two parser programs behind `Minga.Parser.Manager` (#4560).

  `config/test.exs` runs one program per pool, so the paths that only exist with several programs are proved here with `size: 2`.
  """

  # async: false: the tests open real minga-parser Ports and kill one parser OS process by pid.
  use ExUnit.Case, async: false

  alias Minga.Buffer.Syntax
  alias Minga.Events
  alias Minga.Events.BufferSyntaxEvent
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.Manager
  alias Minga.Parser.Pool
  alias Minga.Parser.PortLifecycle
  alias Minga.Parser.Protocol
  alias Minga.Parser.Worker

  @moduletag :parser_binary
  @moduletag timeout: 30_000

  @parser_path Path.join(:code.priv_dir(:minga), "minga-parser")
  @source "defmodule Foo do\n  def foo do\n    :ok\n  end\nend\n"

  @markdown_source "# Notes\n\nSome *emphasis* here.\n\n```elixir\ndefmodule Foo do\nend\n```\n"

  setup do
    events = :"parser_pool_events_#{System.unique_integer([:positive])}"
    start_supervised!({Events, name: events})
    :ok = Events.subscribe(:buffer_syntax_changed, registry: events)
    %{events: events}
  end

  describe "routing" do
    test "a buffer reaches the same worker across registrations, and no other worker knows it",
         ctx do
      pool = start_pool(ctx, parser_path: "/missing/minga-parser")
      [first, second] = buffers_on_each_worker(ctx, pool)

      for buffer <- [first, second] do
        owner = Manager.worker_for(buffer, pool)
        other = other_worker(pool, owner)

        id = Manager.register_buffer(buffer, %BufferConfig{language: "elixir"}, server: pool)
        assert Worker.buffer_id(buffer, owner) == id
        assert Worker.buffer_id(buffer, other) == nil

        :ok = Manager.unregister_buffer(buffer, pool)
        assert Manager.buffer_id(buffer, pool) == nil

        again = Manager.register_buffer(buffer, %BufferConfig{language: "elixir"}, server: pool)
        assert Manager.worker_for(buffer, pool) == owner
        assert Manager.buffer_id(buffer, pool) == again
        assert Worker.buffer_id(buffer, other) == nil
      end
    end

    test "a request for a buffer is answered by the worker that parsed it", ctx do
      pool = start_pool(ctx)
      :ok = Manager.subscribe(pool)

      for buffer <- buffers_on_each_worker(ctx, pool) do
        register_and_await_parse(pool, buffer)
        assert {:module, "Foo"} in symbols(buffer, pool)
      end
    end

    test "evict_inactive evicts the stale buffers of every worker", ctx do
      pool = start_pool(ctx, parser_path: "/missing/minga-parser")
      [first, second] = buffers_on_each_worker(ctx, pool)
      protected = start_buffer(ctx)

      for buffer <- [first, second, protected],
          do: Manager.register_buffer(buffer, %BufferConfig{language: "elixir"}, server: pool)

      # Eviction compares millisecond timestamps, so the registrations must be at least a millisecond old.
      receive do
      after
        2 -> :ok
      end

      assert {:ok, evicted} = Manager.evict_inactive([protected], 0, pool)
      assert Enum.sort(evicted) == Enum.sort([first, second])
      assert Manager.buffer_id(first, pool) == nil
      assert Manager.buffer_id(second, pool) == nil
      assert is_integer(Manager.buffer_id(protected, pool))
    end
  end

  describe "pool-wide events" do
    test "a grammar load is announced once, though every worker loads it", ctx do
      pool = start_pool(ctx)
      :ok = Manager.subscribe(pool)

      :ok = Manager.load_grammar("nosuchgrammar", "/missing/libnosuchgrammar.so", pool)

      # A parser answers in order, so a buffer parsed on each worker after the load proves both answered it.
      for buffer <- buffers_on_each_worker(ctx, pool), do: register_and_await_parse(pool, buffer)

      assert_received {:minga_highlight, {:grammar_loaded, false, "nosuchgrammar"}}
      refute_received {:minga_highlight, {:grammar_loaded, _loaded?, "nosuchgrammar"}}

      for worker <- Tuple.to_list(Pool.workers(pool)),
          do:
            assert(List.keymember?(:sys.get_state(worker).setup, {:grammar, "nosuchgrammar"}, 0))
    end

    test "a missing parser binary is logged once, though every worker reports it", ctx do
      path = "/missing/minga-parser-#{System.unique_integer([:positive])}"

      log =
        ExUnit.CaptureLog.capture_log([level: :warning], fn ->
          pool = start_pool(ctx, parser_path: path)
          :ok = Manager.subscribe(pool)
          assert_received {:minga_highlight, {:parser_unavailable, 0}}
          assert_received {:minga_highlight, {:parser_unavailable, 1}}

          # :parser-restart looks for the binary again on every worker, and says so once more.
          assert Manager.restart(pool) == {:error, :binary_not_found}
        end)

      assert length(String.split(log, "Parser binary not found at #{path}")) - 1 == 2
    end

    test "every worker that cannot start reports its own index", ctx do
      pool = start_pool(ctx, parser_path: "/missing/minga-parser")
      :ok = Manager.subscribe(pool)

      assert_received {:minga_highlight, {:parser_unavailable, 0}}
      assert_received {:minga_highlight, {:parser_unavailable, 1}}
      refute Manager.available?(pool)
      assert Manager.restart(pool) == {:error, :binary_not_found}
    end
  end

  describe "starting under a taken name" do
    test "a second pool leaves the running pool's routing alone", ctx do
      pool = start_pool(ctx, parser_path: "/missing/minga-parser")
      routing = Pool.workers(pool)
      running = Process.whereis(pool)

      assert {:error, {:already_started, ^running}} =
               Pool.start_link(name: pool, size: 3, parser_path: "/missing/minga-parser")

      assert Pool.workers(pool) == routing
    end

    test "a lone worker leaves the running pool's routing alone", ctx do
      pool = start_pool(ctx, parser_path: "/missing/minga-parser")
      routing = Pool.workers(pool)
      running = Process.whereis(pool)

      assert {:error, {:already_started, ^running}} =
               Worker.start_link(name: pool, parser_path: "/missing/minga-parser")

      assert Pool.workers(pool) == routing
    end
  end

  describe "a parser program that dies" do
    @tag :tmp_dir
    test "after the binary went missing is reported by its own worker, which logs why", ctx do
      path = Path.join(ctx.tmp_dir, "minga-parser")

      # A link, not a copy: the running programs keep the real binary, and removing the link makes it missing.
      File.ln_s!(@parser_path, path)
      pool = start_pool(ctx, parser_path: path)
      :ok = Manager.subscribe(pool)

      # A Port starts its program asynchronously; a parse on each worker proves both run before the link goes.
      [first, second] = buffers_on_each_worker(ctx, pool)
      for buffer <- [first, second], do: register_and_await_parse(pool, buffer)
      File.rm!(path)
      %{port: %{os_pid: os_pid}} = :sys.get_state(worker(pool, 1))

      log =
        ExUnit.CaptureLog.capture_log([level: :warning], fn ->
          {_output, 0} = System.cmd("kill", ["-KILL", Integer.to_string(os_pid)])
          assert_receive {:minga_highlight, {:parser_crashed, 1, [^second]}}, 5_000
          assert_receive {:minga_highlight, {:parser_unavailable, 1}}, 5_000

          # A worker announces the missing binary before it logs why. A call each worker answers after that turn
          # ends, so every line a worker logged before it is in the capture.
          for index <- [0, 1], do: :sys.get_state(worker(pool, index))
        end)

      # Worker 0 kept its program and found nothing missing, so worker 1 is the one that says why.
      assert length(String.split(log, "Parser binary not found at #{path}")) - 1 == 1
      refute_received {:minga_highlight, {:parser_unavailable, 0}}
    end

    test "costs only the buffers on its own program", ctx do
      pool = start_pool(ctx)
      :ok = Manager.subscribe(pool)
      [first, second] = buffers_on_each_worker(ctx, pool)

      for buffer <- [first, second], do: register_and_await_parse(pool, buffer)
      flush_buffer_events()

      dead = Manager.worker_for(first, pool)
      survivor = other_worker(pool, dead)
      %{port: %{os_pid: dead_os_pid}, index: dead_index} = :sys.get_state(dead)
      %{port: %{os_pid: survivor_os_pid}} = :sys.get_state(survivor)

      {_output, 0} = System.cmd("kill", ["-KILL", Integer.to_string(dead_os_pid)])

      assert_receive {:minga_highlight, {:parser_crashed, ^dead_index, [^first]}}, 5_000
      assert_receive {:minga_highlight, {:parser_restarted, ^dead_index, [^first]}}, 5_000
      await_parse(first)

      # The other program kept running, and nothing parsed its buffer again or named it in a restart.
      assert %{port: %{os_pid: ^survivor_os_pid}} = :sys.get_state(survivor)
      refute_received {:minga_event, :buffer_syntax_changed, %BufferSyntaxEvent{buffer: ^second}}
      refute_received {:minga_highlight, {:parser_crashed, _index, _buffers}}
      refute_received {:minga_highlight, {:parser_restarted, _index, _buffers}}
      assert {:module, "Foo"} in symbols(second, pool)
    end
  end

  describe "preparing a language" do
    test "a buffer's language is compiled ahead on the worker it did not reach, once", ctx do
      pool = start_pool(ctx)
      [first, second] = buffers_on_each_worker(ctx, pool)
      owner = Manager.worker_for(first, pool) |> Process.whereis()
      other = Manager.worker_for(second, pool) |> Process.whereis()
      trace_port_writes([owner, other])

      register_and_await_parse(pool, first)
      register_and_await_parse(pool, second)
      register_and_await_parse(pool, first)

      prepare = Protocol.encode_prepare_language("elixir")

      # Each worker's port writes are traced in order; the barrier makes every write of the casts above happen first.
      _ = :sys.get_state(owner)
      _ = :sys.get_state(other)

      assert_receive {:trace, ^other, :call, {PortLifecycle, :write, [_port, [^prepare]]}}, 1_000
      refute_receive {:trace, _worker, :call, {PortLifecycle, :write, [_port, [^prepare]]}}, 200
    end

    test "a language a buffer's parse injects is compiled ahead on the other workers, once",
         ctx do
      pool = start_pool(ctx)

      buffer =
        start_supervised!(
          {Minga.Buffer,
           content: @markdown_source, filetype: :markdown, events_registry: ctx.events},
          id: {:pool_test_buffer, System.unique_integer([:positive])}
        )

      owner_name = Manager.worker_for(buffer, pool)
      owner = Process.whereis(owner_name)
      other = pool |> other_worker(owner_name) |> Process.whereis()
      trace_port_writes([owner, other])

      register = fn ->
        _id = Manager.register_buffer(buffer, %BufferConfig{language: "markdown"}, server: pool)
        await_parse(buffer)
      end

      register.()
      register.()

      # The owner shares a language before it routes the result that names it, so its casts precede the parse event.
      _ = :sys.get_state(owner)
      _ = :sys.get_state(other)

      for worker <- [owner, other] do
        ref = :erlang.trace_delivered(worker)
        assert_receive {:trace_delivered, ^worker, ^ref}, 1_000
      end

      for language <- ["elixir", "markdown_inline"] do
        prepare = Protocol.encode_prepare_language(language)

        assert_received {:trace, ^other, :call, {PortLifecycle, :write, [_port, [^prepare]]}}
        refute_received {:trace, _worker, :call, {PortLifecycle, :write, [_port, [^prepare]]}}
      end
    end
  end

  defp start_pool(ctx, opts \\ []) do
    name = Module.concat(__MODULE__, "Pool#{System.unique_integer([:positive])}")

    opts =
      Keyword.merge(
        [name: name, size: 2, parser_path: @parser_path, events_registry: ctx.events],
        opts
      )

    start_supervised!({Pool, opts}, id: name)
    name
  end

  defp start_buffer(ctx) do
    start_supervised!(
      {Minga.Buffer, content: @source, filetype: :elixir, events_registry: ctx.events},
      id: {:pool_test_buffer, System.unique_integer([:positive])}
    )
  end

  # Buffers are assigned by a hash of their pid, so start buffers until each of the two workers serves one.
  defp buffers_on_each_worker(ctx, pool, found \\ %{}) do
    if map_size(found) == 2 do
      [Map.fetch!(found, worker(pool, 0)), Map.fetch!(found, worker(pool, 1))]
    else
      buffer = start_buffer(ctx)

      buffers_on_each_worker(
        ctx,
        pool,
        Map.put_new(found, Manager.worker_for(buffer, pool), buffer)
      )
    end
  end

  # Traces the parser Port writes of `workers`, which the tests read back as trace messages.
  defp trace_port_writes(workers) do
    for worker <- workers, do: :erlang.trace(worker, true, [:call, {:tracer, self()}])
    1 = :erlang.trace_pattern({PortLifecycle, :write, 2}, true, [:local])

    on_exit(fn ->
      :erlang.trace_pattern({PortLifecycle, :write, 2}, false, [:local])
    end)
  end

  defp worker(pool, index), do: elem(Pool.workers(pool), index)

  defp other_worker(pool, worker) do
    [other] = pool |> Pool.workers() |> Tuple.to_list() |> List.delete(worker)
    other
  end

  defp register_and_await_parse(pool, buffer) do
    _id = Manager.register_buffer(buffer, %BufferConfig{language: "elixir"}, server: pool)
    await_parse(buffer)
  end

  # The buffer's publication of a completed parse.
  defp await_parse(buffer) do
    assert_receive {:minga_event, :buffer_syntax_changed,
                    %BufferSyntaxEvent{buffer: ^buffer, syntax: syntax}},
                   5_000

    unless Syntax.parse_settled?(syntax), do: await_parse(buffer)
  end

  defp flush_buffer_events do
    receive do
      {:minga_event, :buffer_syntax_changed, %BufferSyntaxEvent{}} -> flush_buffer_events()
    after
      0 -> :ok
    end
  end

  defp symbols(buffer, pool),
    do: buffer |> Manager.request_document_symbols(pool) |> Enum.map(&{&1.kind, &1.name})
end
