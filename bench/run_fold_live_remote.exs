# Runs inside a live editor VM; started by bench/run_fold_live.exs. Do not run it directly.
#
# Closes `folds` folds of `hidden` hidden lines each, spread over the active buffer, then times `toggles` fold
# changes on the fold nearest the middle of the file: open, close, open, and so on. With no folds it times
# one-character edits on a middle line instead.
#
# Reported times, per action:
#   pipeline_us           the [:minga, :render, :pipeline] span of the first frame that started after the action.
#   frontend_apply_us     from the end of that span to the frontend's frame_applied for the same frame number.
#   action_to_applied_us  from sending the action to that acknowledgement. It includes the render debounce.
alias Minga.Buffer.Process, as: BP

editor = Process.whereis(MingaEditor)
buffer = :sys.get_state(editor).workspace.buffers.active
BP.set_option(buffer, :wrap, false)
table = :ets.new(:fold_bench, [:public, :duplicate_bag])
now = fn -> System.monotonic_time(:microsecond) end

collector =
  spawn(fn ->
    MingaEditor.Frontend.Manager.subscribe()

    loop = fn loop ->
      receive do
        {:minga_input, {:frame_applied, _generation, seq}} ->
          :ets.insert(table, {:ack, seq, System.monotonic_time(:microsecond)})
          loop.(loop)

        {:minga_input, rejected} when elem(rejected, 0) == :frame_rejected ->
          :ets.insert(table, {:rejected, rejected, System.monotonic_time(:microsecond)})
          loop.(loop)

        :stop ->
          :ok

        _other ->
          loop.(loop)
      end
    end

    loop.(loop)
  end)

handler = {:fold_bench, make_ref()}

:telemetry.attach_many(
  handler,
  [
    [:minga, :render, :pipeline, :start],
    [:minga, :render, :pipeline, :stop],
    [:minga, :render, :pipeline, :exception],
    [:minga, :render, :full_hydration],
    [:minga, :render, :line_fetch],
    [:minga, :render, :resident_work]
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

      [:minga, :render, :full_hydration] ->
        :ets.insert(t, {:hydration, metadata[:reason], at})

      [:minga, :render, :line_fetch] ->
        :ets.insert(t, {:fetch, measurements[:lines_fetched], at})

      [:minga, :render, :resident_work] ->
        :ets.insert(t, {:work, measurements[:rows_emitted], at})
    end
  end,
  table
)

active_window = fn ->
  windows = :sys.get_state(editor).workspace.windows
  Map.fetch!(windows.map, windows.active)
end

act = fn action ->
  window = active_window.()

  send(
    editor,
    {:minga_input, {:gui_action, put_elem(action, 2, window.accessibility_generation)}}
  )
end

# Waits for the frontend to acknowledge the first frame whose pipeline started after `since`.
await_frame = fn since ->
  deadline = since + 3_000_000

  wait = fn wait ->
    starts = for {:start, seq, at} <- :ets.lookup(table, :start), at >= since, do: {at, seq}
    acks = for {:ack, seq, at} <- :ets.lookup(table, :ack), into: %{}, do: {seq, at}

    case Enum.find(Enum.sort(starts), fn {_at, seq} -> Map.has_key?(acks, seq) end) do
      {_at, seq} ->
        {:ok, seq, acks[seq]}

      nil ->
        if now.() > deadline do
          :timeout
        else
          Process.sleep(1)
          wait.(wait)
        end
    end
  end

  wait.(wait)
end

line_count = BP.line_count(buffer)
window_id = active_window.().id
step = if folds > 0, do: div(line_count, folds), else: line_count
ranges = for index <- 0..(folds - 1)//1, do: {index * step + 10, index * step + 10 + hidden}

# The ranges are given as an extension gives them. Dropping every range first opens every fold, so a second run in
# the same editor starts from no folds.
Minga.API.set_fold_ranges([], editor)
Process.sleep(300)

Minga.API.set_fold_ranges(
  Enum.map(ranges, fn {first, last} -> Minga.Editing.Fold.Range.new!(first, last) end),
  editor
)

Process.sleep(300)

for {first, _last} <- ranges do
  since = now.()
  act.({:fold_toggle_at_line, window_id, 0, first})
  await_frame.(since)
end

closed = length(MingaEditor.FoldMap.folds(active_window.().fold_map))
{target, _last} = Enum.at(ranges, div(folds, 2), {div(line_count, 2), 0})

# Show the target near the top of the pane, so the change is on screen.
since = now.()
act.({:scroll_to_line, window_id, 0, max(target - 5, 0)})
await_frame.(since)
Process.sleep(500)
started = now.()

samples =
  for n <- 1..toggles do
    kind = if folds == 0, do: :edit, else: if(rem(n, 2) == 1, do: :open, else: :close)
    since = now.()

    case kind do
      :edit -> BP.apply_edit(buffer, target, 0, target, 0, "x")
      _toggle -> act.({:fold_toggle_at_line, window_id, 0, target})
    end

    result = await_frame.(since)
    Process.sleep(60)
    {kind, since, result}
  end

Process.sleep(500)

# A wheel scroll from the top of the file to its end, five rows every 4 ms. The frontend holds every row, so the
# BEAM should send none and read none while this runs. A wheel scroll moves through visible rows: the store holds a
# row for every line (wire version 66), and the rows closed folds hide are skipped.
since = now.()
act.({:scroll_to_line, window_id, 0, 0})
await_frame.(since)
Process.sleep(300)
scroll_started = now.()
visible_rows = MingaEditor.FoldMap.visible_line_count(active_window.().fold_map, line_count)

for _step <- 1..div(visible_rows, 5) do
  send(editor, {:minga_input, {:scroll_batch, window_id, 5, :down}})
  Process.sleep(4)
end

Process.sleep(800)
scroll_ended = now.()
scrolled_top = active_window.().viewport.top
send(collector, :stop)
:telemetry.detach(handler)
rows = :ets.tab2list(table)
during_scroll = fn at -> at >= scroll_started and at <= scroll_ended end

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

stops = for {:stop, seq, at, duration} <- rows, into: %{}, do: {seq, {at, duration}}

measured =
  for {kind, since, {:ok, seq, ack_at}} <- samples, {stop_at, duration} = stops[seq] do
    %{kind: kind, pipeline: duration, frontend: ack_at - stop_at, total: ack_at - since}
  end

by_kind = fn field ->
  measured
  |> Enum.group_by(& &1.kind, &Map.fetch!(&1, field))
  |> Map.new(fn {kind, values} -> {kind, stats.(values)} end)
end

%{
  line_count: line_count,
  folds_requested: folds,
  folds_closed: closed,
  hidden_per_fold: hidden,
  actions: toggles,
  timeouts: Enum.count(samples, &match?({_kind, _since, :timeout}, &1)),
  pipeline_us: by_kind.(:pipeline),
  frontend_apply_us: by_kind.(:frontend),
  action_to_applied_us: by_kind.(:total),
  rows_emitted: stats.(for {:work, n, at} <- rows, at >= started, is_integer(n), do: n),
  lines_fetched: stats.(for {:fetch, n, at} <- rows, at >= started, is_integer(n), do: n),
  full_hydrations_while_measuring:
    Enum.count(rows, &match?({:hydration, _reason, at} when at >= started, &1)),
  full_hydrations_total: Enum.count(rows, &match?({:hydration, _reason, _at}, &1)),
  hydration_reasons:
    rows
    |> Enum.filter(&match?({:hydration, _, _}, &1))
    |> Enum.map(&elem(&1, 1))
    |> Enum.frequencies(),
  frames_rejected: Enum.count(rows, &match?({:rejected, _, _}, &1)),
  rejections:
    rows
    |> Enum.filter(&match?({:rejected, _, _}, &1))
    |> Enum.take(5)
    |> Enum.map(&inspect(elem(&1, 1))),
  pipeline_exceptions: Enum.count(rows, &match?({:exception, _, _}, &1)),
  scroll: %{
    # The file has no virtual lines, so the store holds one row per line, hidden or not.
    rows_in_store: line_count,
    visible_rows: visible_rows,
    top_after_scroll: scrolled_top,
    frames:
      Enum.count(
        rows,
        &match?({:stop, _seq, at, _duration} when at >= scroll_started and at <= scroll_ended, &1)
      ),
    frames_acknowledged:
      Enum.count(
        rows,
        &match?({:ack, _seq, at} when at >= scroll_started and at <= scroll_ended, &1)
      ),
    pipeline_us:
      stats.(for {:stop, _seq, at, duration} <- rows, during_scroll.(at), do: duration),
    rows_sent: Enum.sum(for {:work, n, at} <- rows, during_scroll.(at), is_integer(n), do: n),
    lines_read: Enum.sum(for {:fetch, n, at} <- rows, during_scroll.(at), is_integer(n), do: n),
    full_hydrations:
      Enum.count(
        rows,
        &match?({:hydration, _reason, at} when at >= scroll_started and at <= scroll_ended, &1)
      ),
    frames_rejected:
      Enum.count(
        rows,
        &match?({:rejected, _, at} when at >= scroll_started and at <= scroll_ended, &1)
      )
  }
}
