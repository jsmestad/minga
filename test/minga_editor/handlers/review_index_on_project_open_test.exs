defmodule MingaEditor.Handlers.ReviewIndexOnProjectOpenTest do
  # Starts indexes under the shared supervisor for this test's own project roots, on this test's own event bus.
  use ExUnit.Case, async: true

  import MingaEditor.RenderPipeline.TestHelpers

  alias Minga.Session.ReviewIndex
  alias Minga.Session.Swap
  alias MingaEditor.FileTree.Freshness
  alias MingaEditor.Handlers.SessionHandler
  alias MingaEditor.State.Session, as: SessionState

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    events = :"review_index_open_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events})
    swap_dir = Path.join(dir, "swap")
    later = Path.join(dir, "opened_later")
    File.mkdir_p!(later)
    unopened = Path.join(later, "unopened.ex")
    unreviewed_record(swap_dir, unopened)
    on_exit(fn -> stop_index(later) end)

    state = base_state(backend: :tui, session: SessionState.new(swap_dir: swap_dir))
    state = %{state | extension_surfaces: %{state.extension_surfaces | events_registry: events}}
    %{state: state, root: later, unopened: unopened, events: events}
  end

  test "a project opened during the run lists its unopened files with unreviewed changes at once",
       ctx do
    assert ReviewIndex.count(ctx.root) == 0
    :ok = Minga.Events.subscribe(:review_index_changed, ctx.events)

    _state = Freshness.update_project_root(ctx.state, ctx.root)

    assert_receive {:minga_event, :review_index_changed, %{count: 1}}
    assert ReviewIndex.files(ctx.root) == [ctx.unopened]
  end

  test "an editor without a session store starts no index", ctx do
    headless = %{ctx.state | frontend: %{ctx.state.frontend | backend: :headless}}

    assert SessionHandler.ensure_review_index(headless, ctx.root) == headless
    assert Registry.lookup(Minga.Session.ReviewIndex.Registry, ctx.root) == []
  end

  defp unreviewed_record(swap_dir, file) do
    review = %{
      kind: :clean,
      dirty: nil,
      saved: {:crypto.hash(:sha256, "bytes"), "committed review"},
      text: nil,
      unreviewed: true,
      pending: nil
    }

    opts = [
      swap_dir: swap_dir,
      os_pid: Swap.os_pid(),
      incarnation: 1,
      generation: 1,
      review: review
    ]

    :ok = Swap.write(file, "", opts)
  end

  defp stop_index(root) do
    case Registry.lookup(Minga.Session.ReviewIndex.Registry, root) do
      [{index, _table}] ->
        DynamicSupervisor.terminate_child(Minga.Session.ReviewIndex.Supervisor, index)

      [] ->
        :ok
    end
  end
end
