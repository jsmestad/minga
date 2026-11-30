# Runs inside a live editor VM; started by bench/run_buffer_live.exs. Do not run it directly.
#
# A appends, B adds an unfolded middle writer, D uses decoration folds, and E adds one middle eviction to D.
# Bindings: scenario, hz, seconds, mid (for B). The measured viewport stays on the run buffer despite writes elsewhere.
#
# Reported times:
#   pipeline_us              the [:minga, :render, :pipeline] span: the BEAM builds and writes the frame.
#   frame_us                 from pipeline start to frame_applied for the same emitted frame sequence.
#   emit_to_acknowledged_us  from preparation of the bytes to the real frontend acknowledgement, not display pixels.
#   edit_to_acknowledged_us  from a buffer write returning to the acknowledgement of the first frame whose
#                            pipeline started after it. Includes the debounce wait; an upper bound.
alias Minga.Buffer.EditSource
alias Minga.Buffer.Process, as: BP
alias Minga.Core.Decorations

editor = Process.whereis(MingaEditor)

%{workspace: %{buffers: %{active: buffer}, windows: %{active: run_window}}} =
  :sys.get_state(editor)

line_count0 = BP.line_count(buffer)
folded? = scenario in ["D", "E"]
evict_rows = min(10_000, div(line_count0 - 1, 5))

{mid, evict} =
  if folded? do
    other_rows = line_count0 - 1 - evict_rows
    per_block = div(other_rows, 21)
    remainder = rem(other_rows, 21)

    {blocks, _} =
      Enum.map_reduce(1..22, 0, fn id, start ->
        count =
          case id do
            10 -> evict_rows
            22 -> per_block + remainder
            _other -> per_block
          end

        {{id, start, count}, start + count}
      end)

    {5, growing_at, growing_rows} = Enum.at(blocks, 4)
    {10, evict_at, ^evict_rows} = Enum.at(blocks, 9)

    :ok =
      BP.batch_decorations(buffer, fn decorations ->
        folded =
          Enum.reduce(blocks, decorations, fn
            {id, _start, _count}, decs when id in [5, 22] ->
              decs

            {_id, start, count}, decs ->
              {_id, next} =
                Decorations.add_fold_region(decs, start, start + count - 1,
                  closed: true,
                  group: :benchmark
                )

              next
          end)

        {_id, marked} =
          Decorations.add_virtual_text(folded, {growing_at, 0},
            segments: [{"Dropped output marker", Minga.Core.Face.new()}],
            placement: :above,
            group: :benchmark
          )

        marked
      end)

    bytes =
      buffer
      |> BP.lines(evict_at, evict_rows)
      |> Enum.reduce(0, fn line, sum -> sum + byte_size(line) + 1 end)

    {growing_at + growing_rows - 1, %{row: evict_at, rows: evict_rows, bytes: bytes}}
  else
    {mid, nil}
  end

for {key, seq} <- Enum.with_index(if(folded?, do: ~c"#{mid + 1}G", else: ~c"gg"), 1) do
  send(editor, {:minga_input, {:key_press, key, 0, seq}})
end

command = fn name -> :ok = GenServer.call(editor, {:api_execute_command, name}) end
active = fn -> :sys.get_state(editor).workspace.windows.active end
command.(:split_vertical)
if active.() == run_window, do: command.(:window_right)
if active.() == run_window, do: command.(:window_left)
if active.() == run_window, do: raise("could not hold the run viewport in an unfocused split")
command.(:new_buffer)

top = fn ->
  window = :sys.get_state(editor).workspace.windows.map[run_window]
  {:buffer, ^buffer} = window.content
  window.viewport.top
end

table = :ets.new(:live_bench, [:public, :duplicate_bag])
now = fn -> System.monotonic_time(:microsecond) end

collector =
  spawn(fn ->
    MingaEditor.Frontend.Manager.subscribe()

    loop = fn loop ->
      receive do
        {:minga_input, {:frame_applied, _generation, seq}} ->
          :ets.insert(table, {:ack, seq, System.monotonic_time(:microsecond)})
          loop.(loop)

        :stop ->
          :ok

        _other ->
          loop.(loop)
      end
    end

    loop.(loop)
  end)

handler = {:live_bench, make_ref()}

:telemetry.attach_many(
  handler,
  [
    [:minga, :render, :pipeline, :start],
    [:minga, :render, :pipeline, :stop],
    [:minga, :render, :pipeline, :exception],
    [:minga, :render, :emit_prepare, :start],
    [:minga, :render, :full_hydration],
    [:minga, :render, :line_fetch]
  ],
  fn event, measurements, metadata, t ->
    at = System.monotonic_time(:microsecond)

    case event do
      [:minga, :render, :pipeline, :start] ->
        :ets.insert(t, {:start, metadata[:frame_seq], at})

      [:minga, :render, :pipeline, :stop] ->
        :ets.insert(
          t,
          {:stop, metadata[:frame_seq], at,
           System.convert_time_unit(measurements.duration, :native, :microsecond)}
        )

      [:minga, :render, :pipeline, :exception] ->
        :ets.insert(t, {:exception, metadata[:frame_seq], at})

      [:minga, :render, :emit_prepare, :start] ->
        :ets.insert(t, {:emit, metadata[:frame_seq], at, metadata[:byte_count]})

      [:minga, :render, :full_hydration] ->
        :ets.insert(t, {:hydration, metadata[:reason], at})

      [:minga, :render, :line_fetch] when metadata.buffer == buffer ->
        :ets.insert(t, {:fetch, measurements.lines_fetched, at, metadata.full_residence?})

      [:minga, :render, :line_fetch] ->
        :ok
    end
  end,
  table
)

sampler =
  spawn(fn ->
    loop = fn loop ->
      {:message_queue_len, n} = Process.info(editor, :message_queue_len)
      :ets.insert(table, {:queue, n, System.monotonic_time(:microsecond)})
      Process.sleep(10)
      loop.(loop)
    end

    loop.(loop)
  end)

Process.sleep(500)
period = div(1_000_000, hz)
iterations = hz * seconds
viewport_before = top.()
started = now.()

wait = fn deadline ->
  ms = div(deadline - now.(), 1000)
  if ms > 0, do: Process.sleep(ms)
end

initial = {BP.version(buffer), 0, 0}

{_version, _grown, removed} =
  Enum.reduce(0..(iterations - 1), initial, fn n, {version, grown, removed} ->
    {version, grown} =
      if scenario != "A" do
        wait.(started + n * period)
        text = "mid #{n} a\nmid #{n} b\nmid #{n} c\n"

        {:ok, v} =
          BP.replace_byte_range_if_version(
            buffer,
            version,
            {mid + grown, 0},
            0,
            text,
            EditSource.unknown()
          )

        :ets.insert(table, {:edit, :mid, now.()})
        {v, grown + 3}
      else
        {version, grown}
      end

    {version, removed} =
      if scenario == "E" and n == div(iterations, 2) do
        {:ok, v} =
          BP.replace_byte_range_if_version(
            buffer,
            version,
            {evict.row + grown, 0},
            evict.bytes,
            "",
            EditSource.unknown()
          )

        :ets.insert(table, {:edit, :evict, now.()})
        {v, evict.rows}
      else
        {version, removed}
      end

    wait.(started + n * period + div(period, 2))
    text = "end #{n} a\nend #{n} b\nend #{n} c\n"
    last = line_count0 + grown + n * 3 - removed - 1

    {:ok, v} =
      BP.replace_byte_range_if_version(buffer, version, {last, 0}, 0, text, EditSource.unknown())

    :ets.insert(table, {:edit, :end, now.()})
    {v, grown, removed}
  end)

last_write = now.()
Process.sleep(4_000)
Process.exit(sampler, :kill)
send(collector, :stop)
:telemetry.detach(handler)
rows = :ets.tab2list(table)

pct = fn list, p ->
  case Enum.sort(list) do
    [] -> nil
    sorted -> Enum.at(sorted, min(length(sorted) - 1, trunc(p * length(sorted))))
  end
end

stats = fn list ->
  %{
    n: length(list),
    p50: pct.(list, 0.5),
    p95: pct.(list, 0.95),
    max: Enum.max(list, fn -> nil end)
  }
end

stops = for {:stop, seq, at, duration} <- rows, at >= started, do: {seq, at, duration}
starts = for {:start, seq, at} <- rows, at >= started, into: %{}, do: {seq, at}
acks = for {:ack, seq, at} <- rows, into: %{}, do: {seq, at}
emissions = for {:emit, seq, at, bytes} <- rows, into: %{}, do: {seq, {at, bytes}}
edits = for {:edit, _writer, at} <- rows, do: at

frames =
  for {seq, _stop_at, duration} <- stops,
      {emit_at, bytes} <- [emissions[seq]],
      ack_at = acks[seq],
      is_integer(ack_at),
      started_at = starts[seq],
      is_integer(started_at),
      ack_at >= emit_at do
    %{
      seq: seq,
      start: started_at,
      ack: ack_at,
      pipeline: duration,
      frame: ack_at - started_at,
      emit_to_ack: ack_at - emit_at,
      bytes: bytes
    }
  end
  |> Enum.sort_by(& &1.start)

{during_writes, after_writes} = Enum.split_while(frames, &(&1.start <= last_write))
frames = during_writes ++ Enum.take(after_writes, 1)
fetches = for {:fetch, n, at, resident?} <- rows, at >= started, do: {n, resident?}

# Measure until the next frame acknowledgement, not when a particular edit is drawn.
edit_latency =
  for edit_at <- edits,
      frame = Enum.find(frames, &(&1.start >= edit_at)),
      frame != nil,
      do: frame.ack - edit_at

%{
  scenario: scenario,
  hz: hz,
  seconds: seconds,
  writes: length(edits),
  achieved_ms: div(last_write - started, 1000),
  line_count_before: line_count0,
  line_count_after: BP.line_count(buffer),
  evicted_rows: removed,
  decoration_folds: if(folded?, do: 20, else: 0),
  viewport_held: viewport_before == top.(),
  pipeline_frames: length(stops),
  frames_acknowledged: length(frames),
  pipeline_exceptions: Enum.count(rows, &match?({:exception, _, _}, &1)),
  full_hydrations:
    Enum.count(rows, fn row -> match?({:hydration, _, at} when at >= started, row) end),
  pipeline_us: stats.(Enum.map(frames, & &1.pipeline)),
  frame_us: stats.(Enum.map(frames, & &1.frame)),
  emit_to_acknowledged_us: stats.(Enum.map(frames, & &1.emit_to_ack)),
  bytes_per_acknowledged_frame: stats.(Enum.map(frames, & &1.bytes)),
  acknowledged_bytes_per_flush: div(Enum.sum_by(frames, & &1.bytes), length(edits)),
  edit_to_acknowledged_us: stats.(edit_latency),
  edits_matched: length(edit_latency),
  lines_fetched: stats.(Enum.map(fetches, &elem(&1, 0))),
  windowed_fetches: Enum.count(fetches, &match?({_, false}, &1)),
  editor_queue: stats.(for {:queue, n, at} <- rows, at >= started, do: n),
  last_ack_after_last_write_ms:
    frames |> List.last() |> then(&if(&1, do: div(&1.ack - last_write, 1000)))
}
