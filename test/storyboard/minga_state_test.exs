defmodule Minga.Storyboard.MingaStateTest do
  @moduledoc """
  The modeline speaks Minga's state in the real editor: a session that starts with Minga working shows it in words, in the state's colour role, and keeps it there while which-key is open.
  """

  use ExUnit.Case, async: true

  import Minga.Test.Storyboard.Assertions

  alias Minga.Buffer.EditSource
  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session
  alias MingaEditor.State.Windows
  alias MingaEditor.Shell.Traditional.NoticeWorkflow

  @moduletag :storyboard

  test "Minga working reads as working in the minga role, at rest and under which-key" do
    session = Session.start(minga: :thinking) |> Session.open_file()

    session |> Session.model() |> assert_state(:modeline, :working)

    session
    |> Session.press("SPC a (pause)")
    |> Session.model()
    |> assert_which_key("SPC a")
    |> assert_state(:modeline, :working)
  end

  test "a status that needs you shows needs-you and Minga's state from the same value" do
    model = Session.start(minga: :approval_waiting) |> Session.open_file() |> Session.model()

    model
    |> assert_state(:modeline, :needs_you)
    |> assert_spoken_once(:modeline, :needs_you)
    |> assert_modeline_order([:mode, :needs_you, :file, :minga, :filetype, :position])

    minga = model |> Model.modeline_segments() |> Enum.find(&(&1.id == :minga))
    assert {minga.text, minga.state} == {"Minga", :needs_you}
  end

  test "Reject all names the task and choices through both reach paths" do
    entry = Registry.fetch!("minga.reject_all.confirm")
    keyboard = Registry.drive(entry)
    model = Session.model(keyboard)

    for check <- entry.checks do
      assert Check.run(check, model) == :ok, check.name
    end

    refute :minibuffer in (keyboard |> Session.press("esc") |> Session.model()).surfaces
    Session.stop(keyboard)

    click = Session.start(entry.start)
    buffer = EditorCase.active_buffer(click.ctx)
    before = Minga.Buffer.content(buffer)
    click = Enum.reduce(entry.click_reach, click, &Session.click(&2, &1))
    model = Session.model(click)
    assert Registry.classify(model) == entry.id

    for check <- entry.checks do
      assert Check.run(check, model) == :ok, check.name
    end

    assert Minga.Buffer.content(buffer) == before
    refute :minibuffer in (click |> Session.press("esc") |> Session.model()).surfaces
    assert Minga.Buffer.content(buffer) == before
    Session.stop(click)
  end

  test "counted Keep all and Save then reject reach their distinct confirmation scenarios" do
    for {from, key, expected, prompt} <- [
          {"minga.review.buffer", "Y", "minga.review.keep_all.confirm",
           "Keep all 2 changes in 2 files? Kept changes stay marked until your next commit."},
          {"minga.whichkey", "u", "minga.reject_all.confirm",
           "Save 1 file, then reject 3 changes in 2 files?"}
        ] do
      session = Registry.drive(from)

      try do
        model = session |> Session.press(key) |> Session.model()
        assert model.minibuffer_prompt == prompt
        assert model.ui.minibuffer.mode == :review_confirm
        assert Registry.classify(model) == expected
      after
        Session.stop(session)
      end
    end
  end

  test "the blocked tool shortcut selects a step and Escape closes the folder question" do
    session = Registry.drive("minga.conversation.folder_recovery")
    picker = Session.press(session, "SPC a S f")
    assert :picker in Session.model(picker).surfaces

    question = Session.press(picker, "↩")
    assert :minibuffer in Session.model(question).surfaces

    after_cancel = question |> Session.press("esc") |> Session.model()
    refute :minibuffer in after_cancel.surfaces
    assert Registry.fetch!("minga.conversation.folder_recovery").recognize.(after_cancel)
  end

  test "blocked undo offers exact review keys in the shared modeline" do
    blocked =
      Session.start(
        content: "base\n",
        review_edits: [
          {{0, 0}, 4, "local", EditSource.user()},
          {{0, 0}, 5, "proof", EditSource.minga("fixture-task", "blocking-step")}
        ]
      )
      |> Session.press("u")

    model = Session.model(blocked)
    assert model.echo == "Undo blocked: Minga …task/…step"
    actions = model.ui.status_bar.data.message_actions
    assert Enum.map(actions, &{&1.key, &1.label}) == [{"SPC a d", "Reject"}, {"SPC a y", "Keep"}]

    kept = Session.press(blocked, "SPC a y")
    message = "Kept the blocking Minga change"
    EditorCase.wait_until(kept.ctx, &(NoticeWorkflow.message(&1) == message))
    assert Session.model(kept).echo == message
  end

  test "the task review reaches its tree, confirmation, diff, empty, and completed views" do
    for id <-
          ~w(minga.review.buffer minga.review.keep_all.confirm minga.review.all_decided minga.review.empty minga.review.diff_inline) do
      entry = Registry.fetch!(id)
      session = Registry.drive(entry)

      try do
        model = Session.model(session)
        assert Registry.classify(model) == id

        for check <- entry.checks do
          result = Check.run(check, model)
          assert result == :ok, "#{id}: #{check.name}: #{inspect(result)}\n#{model.review_text}"
        end
      after
        Session.stop(session)
      end
    end
  end

  test "Review modeline names the focused review and then its actual source file" do
    session = Registry.drive("minga.review.buffer")

    try do
      review = Session.model(session)
      segments = Model.modeline_segments(review)
      assert %{text: "*minga-review*"} = Enum.find(segments, &(&1.id == :filename))
      assert %{text: "Minga done 2 to review"} = Enum.find(segments, &(&1.id == :minga))
      refute Enum.any?(segments, &(&1.id in [:filetype, :needs_you]))

      source = session |> Session.press("↩") |> Session.model()
      segments = Model.modeline_segments(source)
      assert %{text: name} = Enum.find(segments, &(&1.id == :filename))
      assert name =~ Path.basename(Session.default_file())
      assert %{text: "Elixir"} = Enum.find(segments, &(&1.id == :filetype))
      assert %{text: "Minga done 2 to review"} = Enum.find(segments, &(&1.id == :minga))
      assert Enum.any?(segments, &(&1.id == :change))
      refute Enum.any?(segments, &(&1.id == :needs_you))
    after
      Session.stop(session)
    end
  end

  test "attribution and both act-menu paths open the exact conversation beside their source" do
    for {scenario, key} <- [
          {"minga.hover.attribution", "↩"},
          {"minga.act_menu", "o"},
          {"minga.act_menu.filtered", "↩"}
        ] do
      session = Registry.drive(scenario)

      try do
        ctx = session.ctx
        source = EditorCase.active_window_id(ctx)
        buffer = EditorCase.active_window_buffer(ctx)
        cursor = Minga.Buffer.cursor(buffer)

        opened = Session.press(session, key)
        windows = EditorCase.editor_state(opened.ctx).workspace.windows

        assert %{content: {:agent_chat, "plan-limit"}, launched_from: ^source} =
                 Windows.active_struct(windows)

        assert {:ok, %{content: {:buffer, ^buffer}, cursor: ^cursor}} =
                 Windows.fetch(windows, source)

        Session.press(opened, "q")
        assert EditorCase.active_window_id(ctx) == source
        assert Minga.Buffer.cursor(buffer) == cursor
      after
        Session.stop(session)
      end
    end
  end
end
