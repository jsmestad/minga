defmodule Minga.Storyboard.RenderTest do
  @moduledoc """
  The storyboard renders (#4036): every built scenario through the real render pipeline.

  The text-grid tests drive each scenario at every terminal size in every theme. A theme changes colours, never the grid, so every theme must draw the same grid. What the grid shows is judged by the render comparison against main (`docs/design/storyboard.md`, "Renders and baselines"), not by a committed snapshot, so an intended change never needs a baseline commit.

  The export tests write the packet transcripts the Go TUI and the macOS frontend replay. When `renders.py render --check` runs the suite, the text-grid tests export the TUI transcripts from the sessions they already drove.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Inventory
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Render
  alias Minga.Test.Storyboard.Session
  alias MingaEditor.Shell.Traditional.SignatureHelpWorkflow
  alias MingaEditor.SignatureHelp

  @moduletag :storyboard

  @designed Inventory.designed_ids()
  @built for entry <- Registry.built(), entry.id in @designed, do: entry.id

  for id <- @built, {cols, rows} <- Render.tui_sizes() do
    @id id
    @size "#{cols}x#{rows}"
    @tag scenario: id
    test "#{id} draws the same text grid in every theme at #{cols}x#{rows}" do
      [first | _] = themes = Render.themes()
      target = Enum.find(Render.targets(), &(&1.frontend == :tui and &1.size == @size))
      transcripts = grid_transcripts_dir()

      grids =
        for theme <- themes do
          target = %{target | theme: theme}

          session =
            if transcripts do
              Render.drive(@id, target)
            else
              Render.drive_grid(@id, target, &press_grid_reach/2)
            end

          try do
            grid = Session.screen_text(session)

            assert Session.highlighted?(session) or
                     not Session.highlight_expected?(session),
                   "#{@id} renders without syntax highlighting for a supported file type"

            if transcripts, do: Render.export_capture!(transcripts, @id, session, target)
            {theme, grid}
          after
            Session.stop(session)
          end
        end

      {^first, reference} = hd(grids)

      for {theme, grid} <- tl(grids) do
        assert grid == reference,
               "#{@id} at #{@size} draws a different grid in #{theme} than in #{first}:\n" <>
                 grid_difference(reference, grid)
      end
    end
  end

  test "the same review render target shows the new file on every replay" do
    target = Enum.find(Render.targets(), &(&1.frontend == :tui and &1.size == "120x40"))

    [first, replayed] =
      for _ <- 1..2 do
        session = Render.drive("minga.review.buffer", target)

        try do
          assert Session.model(session).review_text =~ "usage_limit.ex  new · 1"
          Session.screen_text(session)
        after
          Session.stop(session)
        end
      end

    assert replayed == first
  end

  test "closing a conversation restores the full terminal grid" do
    target = Enum.find(Render.targets(), &(&1.frontend == :tui and &1.size == "80x24"))
    target = Map.put(target, :theme, :astrodark)

    session =
      Render.drive("minga.conversation", target, ["esc esc SPC a v"], "conversation-close")

    refute Minga.Test.Storyboard.Model.open?(Session.model(session), :agent_chat)

    assert Enum.count(Session.screen_text(session)) == 24
    Session.stop(session)
  end

  @tag scenario: "code.signature_help"
  @tag :storyboard_export
  test "captures short docs, late-argument overflow, and focused signature details on both frontends" do
    for target <- Render.strip_targets() do
      session =
        Session.start(
          content: "defmodule Fixture do\n  probe\nend\n",
          root: Render.project_root("code.signature_help", target),
          capabilities: Render.capabilities(target.frontend),
          height: target.grid_rows,
          width: target.cols,
          theme: target.theme,
          rendering: :enabled,
          record_packets: true
        )
        |> Session.open_file()

      buffer = EditorCase.active_window_buffer(session.ctx)

      Session.press(session, [{:key, ?2, 0}, {:key, ?G, 0}, {:key, ?A, 0}, {:key, ?(, 0}])
      present_signature(session, buffer, 0)
      capture_signature_state(session, target, "code.signature_help.short")

      Session.press(session, Enum.map(~c"0,0,0,0,", &{:key, &1, 0}))
      present_signature(session, buffer, 4)
      capture_signature_state(session, target, "code.signature_help.overflow")

      Session.press(session, [{:key, ?k, MingaEditor.Input.mod_ctrl()}])
      caret = Minga.Buffer.cursor(buffer)
      Session.press(session, [{:key, 57_363, 0}])
      model = Session.model(session)
      assert %{visible?: false} = model.ui.signature_help
      assert %{visible?: true, focused?: true, content_lines: [first | _]} = model.ui.hover_popup
      assert Enum.map_join(first.segments, & &1.text) =~ "strings argument detail line 1"
      capture_signature_state(session, target, "code.signature_help.details")

      Session.press(session, "q")
      assert %{visible?: false} = Session.model(session).ui.hover_popup
      assert Minga.Buffer.cursor(buffer) == caret
      Session.stop(session)
    end
  end

  defp present_signature(session, buffer, index) do
    editor = session.ctx.editor
    {row, col} = Minga.Buffer.cursor(buffer)
    help = SignatureHelp.from_response(signature_response(index), row + 1, col + 4)
    :sys.replace_state(editor, &SignatureHelpWorkflow.show(&1, help))
    MingaEditor.render(editor)
  end

  defp signature_response(index) do
    labels = ["FIRST", "SECOND", "THIRD", "FOURTH", "LATE_TARGET"]

    signatures =
      for overload <- ["numbers", "strings"] do
        details = Enum.map_join(1..30, "\n", &"#{overload} argument detail line #{&1}")
        docs = %{0 => "First argument.", 4 => details}

        parameters =
          for {label, position} <- Enum.with_index(labels) do
            %{"label" => label, "documentation" => Map.get(docs, position, "")}
          end

        %{
          "label" => "probe(#{Enum.join(labels, ", ")}) #{overload}",
          "parameters" => parameters
        }
      end

    %{"signatures" => signatures, "activeSignature" => 0, "activeParameter" => index}
  end

  defp capture_signature_state(session, target, name) do
    if out = System.get_env("MINGA_STORYBOARD_OUT") do
      session = Session.await_frame(session)
      dir = Path.join([out, "transcripts", name])
      File.mkdir_p!(dir)
      transcript = Render.transcript(name, target, Session.packets(session))
      File.write!(Path.join(dir, Render.file_name(target)), JSON.encode!(transcript))
    end
  end

  # One export test per scenario keeps each test short and lets them run side by side.
  for %{id: id} <- Render.exported_scenarios() do
    @id id
    @tag :storyboard_export
    @tag scenario: id
    test "exports the transcripts of #{id} when MINGA_STORYBOARD_OUT is set" do
      with dir when is_binary(dir) <- System.get_env("MINGA_STORYBOARD_OUT") do
        shared_grid_capture? = @id in @built and not is_nil(grid_transcripts_dir())
        scenario_targets = Render.targets(@id)

        targets =
          if shared_grid_capture? do
            Enum.filter(scenario_targets, &(&1.frontend == :macos))
          else
            scenario_targets
          end

        :ok = Render.export_scenario!(dir, Registry.fetch!(@id), targets)

        # Shared captures are checked after both producers finish, not in ExUnit's execution order.
        unless shared_grid_capture? do
          assert length(File.ls!(Path.join([dir, "transcripts", @id]))) == length(targets)
        end
      end
    end
  end

  @tag :storyboard_export
  test "exports the journey strips and the manifest when MINGA_STORYBOARD_OUT is set" do
    with dir when is_binary(dir) <- System.get_env("MINGA_STORYBOARD_OUT") do
      :ok = Render.export_journeys!(dir)
      manifest = dir |> Path.join("manifest.json") |> File.read!() |> JSON.decode!()
      assert length(manifest["scenarios"]) == length(@designed)

      review = Enum.find(manifest["journeys"], &(&1["name"] == "review and keep a change"))

      {before, [confirm | _]} =
        Enum.split_while(review["frames"], &(&1["scenario"] != "minga.review.keep_all.confirm"))

      [review_rows, prompt_rows] =
        for frame <- [List.last(before), confirm] do
          Path.join([dir, "transcripts", frame["name"], "macos-catppuccin_frappe-1440.json"])
          |> File.read!()
          |> JSON.decode!()
          |> Map.fetch!("grid_rows")
        end

      target = Enum.find(Render.strip_targets(), &(&1.frontend == :macos))
      assert prompt_rows == get_in(target.chrome_grid, ["review_confirm+task_review", "rows"])
      assert prompt_rows < review_rows
    end
  end

  # These grids only observe the settled prompt result. Paste the complete command or query
  # rather than rendering every partial input. Registry checks and transcript drives still type it.
  @spec press_grid_reach(Session.t(), String.t()) :: Session.t()
  defp press_grid_reach(session, "1 : checkhealth SPC terminal ↩"),
    do: paste_grid_prompt(session, "1 :", "checkhealth terminal")

  defp press_grid_reach(session, "1 /limit_lable ↩"),
    do: paste_grid_prompt(session, "1 /", "limit_lable")

  defp press_grid_reach(session, "1 SPC s p limit_lable ↩"),
    do: paste_grid_prompt(session, "1 SPC s p", "limit_lable")

  defp press_grid_reach(
         session,
         "SPC SPC retry_one ↩ SPC SPC retry_two ↩ SPC , retry_two ⌃t" <> clear
       ) do
    session
    |> paste_grid_input("SPC SPC", "retry_one", "↩")
    |> paste_grid_input("SPC SPC", "retry_two", "↩")
    |> paste_grid_input("SPC ,", "retry_two", "⌃t" <> clear)
  end

  defp press_grid_reach(session, path), do: Session.press(session, path)

  @spec paste_grid_prompt(Session.t(), String.t(), String.t()) :: Session.t()
  defp paste_grid_prompt(session, opener, text), do: paste_grid_input(session, opener, text, "↩")

  @spec paste_grid_input(Session.t(), String.t(), String.t(), String.t()) :: Session.t()
  defp paste_grid_input(session, opener, text, suffix) do
    session
    |> Session.press(opener)
    |> Session.paste(text)
    |> Session.press(suffix)
  end

  # The rows that differ, so a failure on CI says what changed rather than only that something did.
  @spec grid_difference([String.t()], [String.t()]) :: String.t()
  defp grid_difference(reference, grid) do
    rows = max(length(reference), length(grid))

    0..(rows - 1)//1
    |> Enum.reject(&(Enum.at(reference, &1) == Enum.at(grid, &1)))
    |> Enum.map_join("\n", fn row ->
      "  row #{row}\n    first: #{inspect(Enum.at(reference, row))}\n    this:  #{inspect(Enum.at(grid, row))}"
    end)
  end

  @spec grid_transcripts_dir() :: Path.t() | nil
  defp grid_transcripts_dir do
    if System.get_env("MINGA_STORYBOARD_REUSE_TUI") == "1",
      do: Path.join(System.fetch_env!("MINGA_STORYBOARD_OUT"), "transcripts")
  end
end
