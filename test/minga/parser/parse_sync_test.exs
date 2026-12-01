defmodule Minga.Parser.ParseSyncTest do
  # Opens a real cat Port; keep it serialized with other OS-process tests.
  use ExUnit.Case, async: false

  @moduletag timeout: 10_000

  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.SyncSnapshot
  alias Minga.Parser.Budgets
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.BufferRegistration
  alias Minga.Parser.BufferRegistry
  alias Minga.Parser.InFlight
  alias Minga.Parser.ParseScheduler
  alias Minga.Parser.PortLifecycle
  alias Minga.Parser.ParseSync
  alias Minga.Parser.Protocol
  alias Minga.Parser.RequestHandler
  alias Minga.Parser.RequestState

  test "a completion flushes fenced requests before repumping a dirty registration" do
    port = open_port()
    buffer = self()
    {id, work} = register_buffer(buffer)

    work = ParseSync.pump(work, port, buffer)
    assert_receive {:request_sync_snapshot, :full, ^buffer, token}

    work = ParseSync.handle_snapshot(work, port, full_snapshot(buffer, token))
    work = ParseSync.mark_dirty(work, port, buffer, 2)
    refute_received {:request_sync_snapshot, _, ^buffer, _}

    from = {buffer, make_ref()}
    builder = &Protocol.encode_request_indent(&1, &2, 0)

    assert {:noreply, requests} =
             RequestHandler.enqueue(
               port,
               work.buffers,
               work.requests,
               buffer,
               from,
               10_000,
               builder
             )

    assert_receive {:request_sync_snapshot, 0, ^buffer, request_token}

    work =
      work
      |> ParseSync.put_requests(requests)
      |> ParseSync.handle_snapshot(port, full_snapshot(buffer, request_token))

    # The written parse is watched by the stall timer of its unit, not by an admission timeout.
    assert work.scheduler.timeout_token == nil
    assert {_barrier, {:parse, ^buffer, _generation, 1, 1}} = InFlight.head(work.in_flight)
    assert ParseSync.handle_timeout(work, buffer, {:snapshot, token}) == :ok
    assert ParseSync.complete_parse(work, port, buffer, 2) == :stale
    refute_received {:request_sync_snapshot, _, ^buffer, _}

    assert {:ok, work, %BufferRegistration{id: ^id, phase: :idle, last_completed_version: 1}} =
             ParseSync.complete_parse(work, port, buffer, 1)

    assert {%{from: ^from, token: ^request_token}, _requests} =
             RequestState.pop_in_flight(work.requests, 1)

    assert_receive {:request_sync_snapshot, 1, ^buffer, next_token}

    assert {:ok, %BufferRegistration{phase: {:awaiting_snapshot, ^next_token}}} =
             BufferRegistry.fetch(work.buffers, buffer)

    assert ParseSync.complete_parse(work, port, buffer, 1) == :stale
    ParseSync.port_lost(work)
    Port.close(port)
  end

  test "a failed write returns the updated registration and admission for restart" do
    port = open_port()
    buffer = self()
    {id, work} = register_buffer(buffer)
    work = ParseSync.pump(work, port, buffer)
    assert_receive {:request_sync_snapshot, :full, ^buffer, token}
    timer = ParseScheduler.timeout_ref(work.scheduler)
    Port.close(port)

    assert ParseSync.handle_snapshot(work, port, full_snapshot(buffer, make_ref())) == work

    assert {:port_write_failed, work} =
             ParseSync.handle_snapshot(work, port, full_snapshot(buffer, token))

    assert {:ok, %BufferRegistration{id: ^id, phase: :idle, force_full?: true}} =
             BufferRegistry.fetch(work.buffers, buffer)

    assert {2, _buffers} = BufferRegistry.next_parse_version(work.buffers)
    assert ParseScheduler.activate_next(work.scheduler) == :empty
    assert Process.read_timer(timer) == false
    assert ParseSync.handle_timeout(work, buffer, {:snapshot, token}) == :ok

    port = open_port()
    work = ParseSync.restart_pumps(work, port)
    assert_receive {:request_sync_snapshot, :full, ^buffer, retry_token}
    refute retry_token == token
    assert BufferRegistry.buffer_id(work.buffers, buffer) == id
    ParseSync.reset_admission(work)
    Port.close(port)
  end

  test "a restarted parser admits a shown buffer before buffers no window shows" do
    port = open_port()
    hidden = Enum.map(1..3, fn _ -> start_forwarder() end)
    # The newest pid sorts last among the registrations, so it is not admitted first by accident.
    shown = start_forwarder()

    work =
      Enum.reduce([shown | hidden], %ParseSync{}, fn buffer, work ->
        work |> register_buffer(buffer) |> elem(1)
      end)

    work = work |> ParseSync.set_visible([shown]) |> ParseSync.restart_pumps(port)

    # Only the admitted buffer is asked for its text.
    assert ParseScheduler.active?(work.scheduler, shown)
    assert_receive {:forwarded, {:request_sync_snapshot, :full, _reply_to, _token}}
    refute_receive {:forwarded, {:request_sync_snapshot, _, _, _}}, 50
    ParseSync.reset_admission(work)
    Port.close(port)
  end

  test "a request on an unedited buffer waits for its first parse while another buffer holds admission" do
    port = open_port()
    first = self()
    second = start_forwarder()
    {_first_id, work} = register_buffer(first)
    {second_id, work} = register_buffer(work, second)

    work = ParseSync.pump(work, port, first)
    assert_receive {:request_sync_snapshot, :full, ^first, first_token}
    work = ParseSync.pump(work, port, second)
    refute_received {:forwarded, {:request_sync_snapshot, _, _, _}}

    from = {first, make_ref()}

    assert {:noreply, requests} =
             RequestHandler.enqueue(
               port,
               work.buffers,
               work.requests,
               second,
               from,
               10_000,
               &Protocol.encode_request_indent(&1, &2, 0)
             )

    assert_receive {:forwarded, {:request_sync_snapshot, 0, ^first, request_token}}

    unedited = %SyncSnapshot{
      buffer: second,
      token: request_token,
      version: 1,
      sequence: 0,
      changes: :unchanged
    }

    work =
      work
      |> ParseSync.put_requests(requests)
      |> ParseSync.handle_snapshot(port, unedited)

    # The parser has no tree for the second buffer yet, so the request is not written.
    assert {nil, _requests} = RequestState.pop_in_flight(work.requests, 1)

    work = ParseSync.handle_snapshot(work, port, full_snapshot(first, first_token))
    {:ok, work, _completed} = ParseSync.complete_parse(work, port, first, 1)
    assert {nil, _requests} = RequestState.pop_in_flight(work.requests, 1)

    assert_receive {:forwarded, {:request_sync_snapshot, :full, ^first, second_token}}
    second_full = %{full_snapshot(second, second_token) | sequence: 0}
    work = ParseSync.handle_snapshot(work, port, second_full)
    assert {nil, _requests} = RequestState.pop_in_flight(work.requests, 1)

    {:ok, work, _completed} = ParseSync.complete_parse(work, port, second, 2)

    assert {%{from: ^from, token: ^request_token}, _requests} =
             RequestState.pop_in_flight(work.requests, 1)

    request_frame =
      Protocol.encode_set_budget(work.budgets.request_ms) <>
        Protocol.encode_request_indent(second_id, 1, 0)

    assert_receive {^port, {:data, ^request_frame}}

    ParseSync.port_lost(work)
    Port.close(port)
  end

  test "a failed request write replies once and leaves its wire ID available" do
    buffer = self()
    {id, work} = register_parsed_buffer(buffer)
    failed_token = make_ref()
    failed_tag = make_ref()
    requests = fenced_request(work.requests, buffer, failed_token, failed_tag)

    closed_port = open_port()
    Port.close(closed_port)

    {requests, in_flight} =
      RequestHandler.flush_buffer(closed_port, requests, work.in_flight, work.buffers, buffer, 0)

    assert_receive {^failed_tag, nil}
    refute InFlight.busy?(in_flight)
    requests = RequestHandler.timeout(requests, failed_token)
    refute_received {^failed_tag, _}

    port = open_port()
    tag = make_ref()
    requests = fenced_request(requests, buffer, make_ref(), tag)

    {requests, in_flight} =
      RequestHandler.flush_buffer(port, requests, in_flight, work.buffers, buffer, 0)

    expected = Protocol.encode_request_indent(id, 1, 0)
    assert_receive {^port, {:data, ^expected}}
    assert {_barrier, {:request, ^buffer, _generation, 0}} = InFlight.head(in_flight)
    PortLifecycle.reset_units(in_flight)

    assert {:noreply, _} = RequestHandler.reply(requests, 1, :answer)
    assert_receive {^tag, :answer}
    Port.close(port)
  end

  test "a parse, an edit and a request are each written with the set_budget right before the command it covers" do
    port = open_port()
    buffer = self()
    {id, work} = register_buffer(buffer)
    budgets = Budgets.new([], [])

    work = ParseSync.pump(work, port, buffer)
    assert_receive {:request_sync_snapshot, :full, ^buffer, token}
    work = ParseSync.handle_snapshot(work, port, full_snapshot(buffer, token))

    # The language setup comes first, outside the budget.
    budgeted_parse =
      Protocol.encode_set_budget(budgets.parse_ms) <>
        Protocol.encode_parse_buffer(id, 1, "content")

    assert_receive {^port, {:data, parse_frame}}
    assert String.ends_with?(parse_frame, budgeted_parse)
    refute parse_frame == budgeted_parse
    assert_receive {^port, {:data, _barrier}}
    {:ok, work, _completed} = ParseSync.complete_parse(work, port, buffer, 1)

    work = ParseSync.mark_dirty(work, port, buffer, 2)
    assert_receive {:request_sync_snapshot, 1, ^buffer, token}
    delta = EditDelta.insertion(0, {0, 0}, "x", {0, 1})

    snapshot = %{
      full_snapshot(buffer, token)
      | version: 2,
        sequence: 2,
        changes: {:edits, [delta]}
    }

    work = ParseSync.handle_snapshot(work, port, snapshot)

    edit = Protocol.encode_edit_buffer(id, 2, [Map.from_struct(delta)])
    assert_receive {^port, {:data, edit_frame}}
    assert edit_frame == Protocol.encode_set_budget(budgets.parse_ms) <> edit
    assert_receive {^port, {:data, _barrier}}
    {:ok, work, _completed} = ParseSync.complete_parse(work, port, buffer, 2)

    requests = fenced_request(work.requests, buffer, make_ref(), make_ref())

    {_requests, in_flight} =
      RequestHandler.flush_buffer(port, requests, work.in_flight, work.buffers, buffer, 750)

    request_frame = Protocol.encode_set_budget(750) <> Protocol.encode_request_indent(id, 1, 0)
    assert_receive {^port, {:data, ^request_frame}}
    PortLifecycle.reset_units(in_flight)
    Port.close(port)
  end

  defp fenced_request(requests, buffer, token, tag) do
    requests =
      RequestState.defer(requests, token, %{
        from: {buffer, tag},
        buffer: buffer,
        command_builder: &Protocol.encode_request_indent(&1, &2, 0),
        required_sequence: nil
      })

    {:ok, requests} = RequestState.satisfy_fence(requests, token, buffer, 0)
    requests
  end

  defp register_buffer(work \\ %ParseSync{}, buffer) do
    config = %BufferConfig{language: "elixir"}
    {id, :new, buffers} = BufferRegistry.register(work.buffers, buffer, config, 0)
    {id, ParseSync.put_buffers(work, buffers)}
  end

  # A registration whose first full parse has completed, so the parser has its tree and its requests can be written.
  defp register_parsed_buffer(buffer) do
    {id, work} = register_buffer(buffer)
    {:ok, registration} = BufferRegistry.fetch(work.buffers, buffer)

    {:ok, parsed} =
      registration
      |> BufferRegistration.await_snapshot(make_ref())
      |> BufferRegistration.begin_parse(1, 0, true)
      |> BufferRegistration.complete_parse(1)

    {id, ParseSync.put_buffers(work, BufferRegistry.put(work.buffers, buffer, parsed))}
  end

  # Stands in for a second buffer process. It forwards what the parser sync sends it to the test, which replies.
  defp start_forwarder do
    test = self()
    spawn_link(fn -> forward(test) end)
  end

  defp forward(test) do
    receive do
      message ->
        send(test, {:forwarded, message})
        forward(test)
    end
  end

  defp full_snapshot(buffer, token) do
    %SyncSnapshot{
      buffer: buffer,
      token: token,
      version: 1,
      sequence: 1,
      changes: {:full, "content"}
    }
  end

  defp open_port do
    # The state transitions only need a writable Port; highlighting is tested against Zig.
    Port.open({:spawn_executable, System.find_executable("cat")}, [:binary, {:packet, 4}])
  end
end
