defmodule Minga.Session.ReviewIndexTest do
  use ExUnit.Case, async: true

  alias Minga.Events
  alias Minga.Session.ReviewIndex
  alias Minga.Session.ReviewIndex.ChangedEvent
  alias Minga.Session.Swap

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    id = System.unique_integer([:positive])
    registry = :"review_index_registry_#{id}"
    supervisor = :"review_index_supervisor_#{id}"
    events = :"review_index_events_#{id}"

    start_supervised!({Registry, keys: :unique, name: registry})
    start_supervised!({DynamicSupervisor, name: supervisor, strategy: :one_for_one})
    start_supervised!({Events, name: events}, id: {:events, id})

    project = Path.join(dir, "project")
    swap_dir = Path.join(dir, "swap")
    File.mkdir_p!(project)

    opts = [
      registry: registry,
      supervisor: supervisor,
      events_registry: events,
      swap_opts: [swap_dir: swap_dir, pid_alive?: fn _pid -> false end]
    ]

    %{project: project, swap_dir: swap_dir, opts: opts, events: events}
  end

  test "lists the files whose records hold unreviewed changes, including files nobody opened",
       ctx do
    one = Path.join(ctx.project, "one.ex")
    two = Path.join(ctx.project, "two.ex")
    record(ctx.swap_dir, one, true)
    record(ctx.swap_dir, two, true)
    record(ctx.swap_dir, Path.join(ctx.project, "kept.ex"), false)
    record(ctx.swap_dir, Path.join(Path.dirname(ctx.project), "elsewhere.ex"), true)

    assert {:ok, pid} = ReviewIndex.ensure_started(ctx.project, ctx.opts)
    assert ReviewIndex.ensure_started(ctx.project, ctx.opts) == {:ok, pid}

    assert ReviewIndex.files(ctx.project, ctx.opts) == [one, two]
    assert ReviewIndex.count(ctx.project, ctx.opts) == 2
  end

  test "reads nothing for a project without an index", ctx do
    assert ReviewIndex.files(ctx.project, ctx.opts) == []
    assert ReviewIndex.count(ctx.project, ctx.opts) == 0
  end

  test "follows saves and review decisions, and announces each change", ctx do
    file = Path.join(ctx.project, "edited.ex")
    {:ok, index} = ReviewIndex.ensure_started(ctx.project, ctx.opts)
    :ok = Events.subscribe(:review_index_changed, ctx.events)

    record(ctx.swap_dir, file, true)
    :ok = Events.broadcast(:buffer_saved, buffer_event(file), ctx.events)

    assert_receive {:minga_event, :review_index_changed, %ChangedEvent{count: 1}}
    assert ReviewIndex.files(ctx.project, ctx.opts) == [file]

    record(ctx.swap_dir, file, false)
    :ok = Events.broadcast(:buffer_review_changed, buffer_event(file), ctx.events)

    assert_receive {:minga_event, :review_index_changed, %ChangedEvent{count: 0}}
    assert ReviewIndex.files(ctx.project, ctx.opts) == []

    # A file outside the project, or one whose state did not change, announces nothing.
    outside = Path.join(Path.dirname(ctx.project), "outside.ex")
    record(ctx.swap_dir, outside, true)
    :ok = Events.broadcast(:buffer_saved, buffer_event(outside), ctx.events)
    :ok = Events.broadcast(:buffer_saved, buffer_event(file), ctx.events)
    _ = :sys.get_state(index)

    refute_received {:minga_event, :review_index_changed, _}
    assert ReviewIndex.files(ctx.project, ctx.opts) == []
  end

  defp buffer_event(path), do: %Events.BufferEvent{buffer: self(), path: path}

  defp record(swap_dir, file, unreviewed?) do
    review = %{
      kind: :clean,
      dirty: nil,
      saved: {:crypto.hash(:sha256, "bytes"), "committed review"},
      text: nil,
      unreviewed: unreviewed?,
      pending: nil
    }

    opts = [swap_dir: swap_dir, os_pid: 99_999, incarnation: 1, generation: 1, review: review]
    :ok = Swap.write(file, "", opts)
  end
end
