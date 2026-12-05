defmodule Minga.Storyboard.RegistryTest do
  @moduledoc """
  Every designed scenario has a registry entry, every built entry drives the real editor into its scenario, and every built scenario matches its design checks.
  """

  use ExUnit.Case, async: true

  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Explorer
  alias Minga.Test.Storyboard.Inventory
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session

  @moduletag :storyboard

  describe "registry and inventory agree" do
    test "every designed scenario has a registry entry" do
      ids = MapSet.new(Registry.entries(), & &1.id)
      missing = Enum.reject(Inventory.designed_ids(), &MapSet.member?(ids, &1))

      assert missing == [],
             "designed scenarios without a registry entry (add a builder or Entry.pending/3): #{inspect(missing)}"
    end

    test "every registry entry names a scenario in the inventory, once" do
      ids = Enum.map(Registry.entries(), & &1.id)
      unknown = Enum.reject(ids, &match?({:ok, _}, Inventory.fetch(&1)))

      assert unknown == [],
             "registry entries with no scenario in scenarios.toml: #{inspect(unknown)}"

      assert ids -- Enum.uniq(ids) == [],
             "duplicate registry entries: #{inspect(ids -- Enum.uniq(ids))}"
    end

    test "every pending entry and pending check names an issue" do
      for entry <- Registry.entries(), issue <- Entry.waiting_on(entry) do
        assert is_integer(issue) and issue > 0, "#{entry.id} waits on #{inspect(issue)}"
      end
    end

    test "prints the pending list" do
      designed = MapSet.new(Inventory.designed_ids())
      entries = Enum.filter(Registry.entries(), &MapSet.member?(designed, &1.id))
      {implemented, rest} = Enum.split_with(entries, &Entry.implemented?/1)
      {partial, pending} = Enum.split_with(rest, &Entry.built?/1)

      IO.puts(pending_report(implemented, partial, pending))
      assert length(implemented) + length(partial) + length(pending) == MapSet.size(designed)
    end
  end

  @tag scenario: "errors.config_error"
  test "recovery exits are exercised unless they need the real loader or server" do
    config = Registry.fetch!("errors.config_error") |> Explorer.edges()
    lsp = Registry.fetch!("errors.lsp_failed") |> Explorer.edges()

    assert %{to: "edit.plain"} = Enum.find(config, &(&1.keys == "SPC f p"))
    assert %{to: "edit.plain"} = Enum.find(config, &(&1.keys == "esc"))
    assert %{to: "edit.plain"} = Enum.find(lsp, &(&1.keys == "esc"))
    assert %{to: :skipped, command: :reload_config} = Enum.find(config, &(&1.keys == "SPC h r"))
    assert %{to: :skipped, command: :lsp_restart} = Enum.find(lsp, &(&1.keys == "SPC c l r"))
  end

  @tag scenario: "errors.lsp_failed"
  test "the Details shortcut focuses the failure reason without clearing the problem" do
    session = Registry.drive("errors.lsp_failed")

    try do
      model = session |> Session.press("SPC c l i") |> Session.model()
      assert %{visible?: true, focused?: true, content_lines: lines} = model.ui.hover_popup

      text =
        Enum.map_join(lines, "\n", fn line ->
          Enum.map_join(line.segments, & &1.text)
        end)

      assert text =~ "LSP Servers"
      assert text =~ "{:server_exited, 1}"

      assert session |> Session.press("esc") |> Session.model() |> Registry.classify() ==
               "errors.lsp_failed"
    after
      Session.stop(session)
    end
  end

  @tag scenario: "code.hover.focused"
  test "scrolling focused hover exposes the final link from both code and diagnostics" do
    for entry <- ["code.hover.focused", "code.diagnostics.hover"] do
      session = Registry.drive(entry)

      try do
        focused =
          if entry == "code.diagnostics.hover", do: Session.press(session, "K"), else: session

        assert focused |> Session.model() |> Registry.classify() == "code.hover.focused"
        model = focused |> Session.press("j j j j j j") |> Session.model()

        assert %{visible?: true, focused?: true, actions?: true, content_lines: lines} =
                 model.ui.hover_popup

        assert Enum.any?(lines, fn line ->
                 Enum.any?(
                   line.segments,
                   &match?(%{text: "ripgrep JSON output reference", style: {:link, _, false}}, &1)
                 )
               end),
               "the final documentation link was not reachable from #{entry}"
      after
        Session.stop(session)
      end
    end
  end

  @tag scenario: "code.diagnostics.in_file"
  test "diagnostic navigation moves the inline message and ordinary motion clears it" do
    session = Registry.drive("code.diagnostics.in_file", rendering: :enabled)

    try do
      messages = fn session ->
        session |> Session.screen_text() |> Enum.filter(&String.contains?(&1, "Expert:"))
      end

      assert [error] = messages.(session)
      assert error =~ "col: 0,  Expert: The pattern %{col: 0} can never match"

      session = Session.press(session, "] e")
      assert [warning] = messages.(session)
      assert warning =~ ~s(flags, root\) do  Expert: variable "flags" is unused)
      assert session |> Session.model() |> Registry.classify() == "code.diagnostics.in_file"

      session = Session.press(session, "[ e")
      assert messages.(session) == [error]
      session = Session.press(session, "j j")
      assert messages.(session) == []
      assert session |> Session.model() |> Registry.classify() == "edit.plain"
    after
      Session.stop(session)
    end
  end

  @tag scenario: "minga.conversation.folder_recovery"
  test "the focused queue takes precedence over the underlying folder recovery row" do
    Explorer.with_session(
      fn -> Registry.drive("minga.conversation.folder_recovery") end,
      fn session ->
        queue = session |> Session.press("SPC a q q") |> Session.model()
        assert Registry.classify(queue) == "minga.queue.empty"
      end
    )
  end

  @tag scenario: "minga.conversation.source_link"
  test "the source picker and filename open the same completed edit and return to the draft" do
    entry = Registry.fetch!("minga.conversation.source_link")

    for action <- [:keyboard, :pointer] do
      Explorer.with_session(fn -> Registry.drive(entry) end, fn session ->
        session =
          session
          |> Session.press("i")
          |> Session.paste("An unsent follow-up")
          |> Session.press("esc")

        model = Session.model(session)
        assert model.mode == :normal
        assert model.ui.agent_chat.input_focused

        [{id, offer}] =
          Enum.flat_map(model.ui.agent_chat.resident_messages, fn
            {id, {:tool_call, %{source_link: {offer, "retry.ex"}}}} -> [{id, offer}]
            {id, {:styled_tool_call, %{source_link: {offer, "retry.ex"}}, _}} -> [{id, offer}]
            _other -> []
          end)

        opened =
          case action do
            :keyboard ->
              transcript = Session.press(session, "esc")
              transcript_model = Session.model(transcript)
              assert transcript_model.mode == :normal
              assert transcript_model.focus.surface == :agent
              refute transcript_model.ui.agent_chat.input_focused

              choosing = Session.press(transcript, "gf")
              picker = Session.model(choosing)

              assert picker.focus.surface == :picker
              assert picker.picker_title == "Open source from completed step"

              assert [%{label: "lib/retry.ex", description: "Edited · step " <> step}] =
                       picker.ui.picker.items

              assert step == Integer.to_string(id)
              assert picker.ui.picker.enter_selects?
              Session.press(choosing, "↩")

            :pointer ->
              target = MingaEditor.Agent.TranscriptSourceTarget.new(offer, id)
              Session.click(session, {:gui_action, {:agent_open_transcript_source, target}})
          end

        assert Registry.classify(Session.model(opened)) == "edit.plain"
        state = Minga.Test.EditorCase.editor_state(opened.ctx)

        assert %{content: {:buffer, buffer}} =
                 MingaEditor.Session.State.active_window_struct(state.workspace)

        assert {:ok, path} =
                 Minga.Project.Root.canonical_path(Path.join(session.root, "lib/retry.ex"))

        assert Minga.Buffer.file_path(buffer) == path
        assert File.read!(path) =~ "reason != :usage_limit_reached"

        returned = opened |> Session.press("SPC a v") |> Session.model()
        assert returned.ui.agent_chat.prompt == "An unsent follow-up"
      end)
    end
  end

  @tag scenario: "minga.conversation.source_link"
  test "q in transcript Normal closes the completed conversation and restores source focus" do
    Explorer.with_session(
      fn -> Registry.drive("minga.conversation.source_link") end,
      fn session ->
        closed = session |> Session.press("q") |> Session.model()
        refute closed.ui.agent_chat.visible?
        assert closed.focus.window_id == session.home_window
        assert Registry.classify(closed) == "edit.plain"
      end
    )
  end

  @tag scenario: "minga.conversation.source_link"
  test "the verified edit source remains available after either review decision" do
    for {decision, expected} <- [
          {"y", "reason != :usage_limit_reached"},
          {"n", "def retry?(_reason), do: true"}
        ] do
      Explorer.with_session(
        fn ->
          Session.start(
            file_name: "lib/retry.ex",
            content: "defmodule Retry do\n  def retry?(_reason), do: true\nend\n",
            conversation: [
              verified_source?: true,
              prompt: "Do not retry when the plan limit is reached.",
              turn: :completed
            ]
          )
          |> Session.press("SPC a v esc")
        end,
        fn session ->
          reviewed = Session.press(session, "SPC a r")
          decided = Session.press(reviewed, decision)
          assert Session.model(decided).review_text =~ "Nothing left to decide."

          returned = decided |> Session.press("q") |> Session.press("SPC a v")

          [{id, offer}] =
            Enum.flat_map(Session.model(returned).ui.agent_chat.resident_messages, fn
              {id, {:tool_call, %{source_link: {offer, "retry.ex"}}}} -> [{id, offer}]
              {id, {:styled_tool_call, %{source_link: {offer, "retry.ex"}}, _}} -> [{id, offer}]
              _other -> []
            end)

          target = MingaEditor.Agent.TranscriptSourceTarget.new(offer, id)
          opened = Session.click(returned, {:gui_action, {:agent_open_transcript_source, target}})
          state = Minga.Test.EditorCase.editor_state(opened.ctx)

          assert %{content: {:buffer, buffer}} =
                   MingaEditor.Session.State.active_window_struct(state.workspace)

          assert {:ok, path} =
                   Minga.Project.Root.canonical_path(Path.join(opened.root, "lib/retry.ex"))

          assert {:ok, ^path} = Minga.Project.Root.canonical_path(Minga.Buffer.file_path(buffer))
          assert Minga.Buffer.content(buffer) =~ expected
        end
      )
    end
  end

  describe "built scenarios" do
    for entry <- Registry.built() do
      @id entry.id

      @tag scenario: entry.id
      test "#{entry.id} is reached by its key path and matches its design checks" do
        entry = Registry.fetch!(@id)

        Explorer.with_session(fn -> Registry.drive(entry) end, fn session ->
          model = Session.model(session)
          classified = Registry.classify(model)

          assert classified == entry.id,
                 "#{entry.id} via #{inspect(entry.reach)} classified as #{inspect(classified)}: " <>
                   Minga.Test.Storyboard.Model.signature(model)

          if entry.checks != [] do
            failures =
              for %Check{pending: nil} = check <- entry.checks,
                  {:error, message} <- [Check.run(check, model)],
                  do: "#{check.name}: #{message}"

            assert failures == [],
                   "#{entry.id} differs from its design:\n" <> Enum.join(failures, "\n")

            promoted =
              for %Check{pending: issue} = check <- entry.checks,
                  issue != nil,
                  Check.run(check, model) == :ok,
                  do: "#{check.name} (##{issue})"

            assert promoted == [],
                   "#{entry.id}: pending checks now pass; make them active with Check.new/2: #{inspect(promoted)}"
          end
        end)
      end
    end
  end

  @spec pending_report([Entry.t()], [Entry.t()], [Entry.t()]) :: String.t()
  defp pending_report(implemented, partial, pending) do
    by_issue =
      pending
      |> Enum.group_by(fn %Entry{status: {:pending, issue, _}} -> issue end, & &1.id)
      |> Enum.sort()
      |> Enum.map(fn {issue, ids} -> "  ##{issue}: #{Enum.join(ids, ", ")}" end)

    partial_lines =
      for entry <- partial do
        waits = entry |> Entry.waiting_on() |> Enum.map_join(", ", &"##{&1}")
        "  #{entry.id} (design checks pending #{waits})"
      end

    """

    Storyboard: #{length(implemented)} implemented, #{length(partial)} built with pending design checks, #{length(pending)} pending
    Implemented: #{Enum.map_join(implemented, ", ", & &1.id)}
    Built, checks pending:
    #{Enum.join(partial_lines, "\n")}
    Pending surfaces, by ticket:
    #{Enum.join(by_issue, "\n")}
    """
  end
end
