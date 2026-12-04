defmodule Minga.Storyboard.RenderGeometryTest do
  @moduledoc """
  The grid each render target lays out in follows the chrome open at the scenario's reached frame (`Render.fitted_target/2`), the way a frontend reports its grid fit (ADR-0001). A scenario that shows chrome macOS draws natively around the editor must have that grid in `test/storyboard/macos_geometry.json`.
  """

  use ExUnit.Case, async: true

  alias Minga.RenderModel.UI
  alias Minga.RenderModel.UI.Minibuffer
  alias Minga.RenderModel.UI.Minibuffer.Candidate
  alias Minga.RenderModel.UI.Workspaces
  alias Minga.RenderModel.UI.Workspaces.Workspace
  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Inventory
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Render
  alias Minga.Test.Storyboard.Session
  alias MingaEditor.Layout

  @moduletag :storyboard

  @designed Inventory.designed_ids()
  @built for entry <- Registry.built(), entry.id in @designed, do: entry.id

  defp target(frontend, size),
    do: Enum.find(Render.targets(), &(&1.frontend == frontend and &1.size == size))

  test "the chrome open at the reached frame picks the grid each frontend reports" do
    mac = target(:macos, "1440")
    tui = target(:tui, "120x40")

    cases = [
      {mac, [], {181, 45}},
      {mac, [:file_tree], {150, 45}},
      {mac, [:git_status], {150, 45}},
      # The native home's grid can differ from an editor window's. The terminal keeps its one-row header.
      {mac, [:empty_state], {183, 45}},
      {tui, [:empty_state], {tui.cols, tui.rows - 1}},
      {target(:tui, "80x24"), [:empty_state], {80, 23}},
      {mac, [:tasks_drawer], {181, 32}},
      {mac, [:output_drawer], {181, 36}},
      {tui, [:output_drawer], {tui.cols, tui.grid_rows}},
      {mac, [:task_review], {181, 45}},
      {tui, [:tasks_drawer, :minibuffer], {tui.cols, tui.grid_rows}}
    ]

    for {target, surfaces, {cols, rows}} <- cases do
      fitted = Render.fitted_target(target, %Model{ui: nil, surfaces: surfaces})

      assert {fitted.grid_cols, fitted.grid_rows} == {cols, rows},
             "#{target.size} with #{inspect(surfaces)}"

      assert fitted.cols == if(target.frontend == :macos, do: cols, else: target.cols)
      assert fitted.rows == if(target.frontend == :macos, do: rows, else: target.rows)
    end
  end

  test "native prompts with different numbers of choices reserve their measured grid" do
    mac = target(:macos, "1440")

    for {count, rows} <- [{2, 41}, {3, 39}] do
      choices = Enum.map(1..count, &%Candidate{label: "Choice #{&1}"})
      minibuffer = %Minibuffer{visible?: true, mode: :text_prompt, candidates: choices}
      model = Model.from_ui(%UI{minibuffer: minibuffer})
      fitted = Render.fitted_target(mac, model)

      assert {fitted.cols, fitted.rows} == {181, rows}
      assert {fitted.grid_cols, fitted.grid_rows} == {181, rows}
    end
  end

  for {id, size, {cols, rows}} <- [
        {"files.tree.empty", "120x40", {90, 39}},
        {"git.status.clean", "80x24", {59, 23}}
      ] do
    @id id
    @size size
    @grid {cols, rows}
    @tag :terminal_fit
    test "#{id} fits the editor beside the sidebar without changing terminal size" do
      target = target(:tui, @size)
      session = Render.drive(@id, target)

      try do
        model = Session.model(session)
        fitted = Render.fitted_target(target, model)
        assert {fitted.grid_cols, fitted.grid_rows} == @grid
        assert Render.fitted_target(fitted, model) == fitted

        # The BEAM receives the fit and uses it once. Window coordinates stay grid-relative.
        {cols, rows} = @grid
        layout = session.ctx |> EditorCase.editor_state() |> Layout.compute()
        assert layout.terminal == {0, 0, cols, rows}
        assert {0, 0, ^cols, _height} = layout.editor_area

        assert %{"cols" => physical_cols, "rows" => physical_rows, "grid_rows" => ^rows} =
                 Render.transcript(@id, fitted, [])

        assert {physical_cols, physical_rows} == {target.cols, target.rows}
      after
        Session.stop(session)
      end
    end
  end

  @tag :terminal_fit
  test "the terminal header stays one row with one or several workspaces" do
    target = target(:tui, "80x24")
    spaces = for id <- 1..2, do: %Workspace{id: id, kind: :manual, label: "Space #{id}", icon: ""}

    for spaces <- [spaces, Enum.take(spaces, 1), []] do
      ui = %UI{workspaces: %Workspaces{visible?: true, workspaces: spaces}}

      fitted = Render.fitted_target(target, %Model{ui: ui})
      assert {fitted.grid_cols, fitted.grid_rows} == {80, 23}
      assert {fitted.cols, fitted.rows} == {80, 24}
    end
  end

  test "the composer carries its own chrome profile on macOS, and only there" do
    mac = target(:macos, "1440")

    # Distinct fits detect choosing a parent-only profile for the child or drawer.
    # PreviewHost checks the actual profile numbers independently.
    profiles = %{
      "agent_chat" => %{"cols" => 181, "rows" => 43, "prompt" => %{"cols" => 83, "rows" => 8}},
      "agent_chat+subagent_peek" => %{
        "cols" => 181,
        "rows" => 41,
        "prompt" => %{"cols" => 37, "rows" => 7}
      },
      "tasks_drawer+agent_chat" => %{
        "cols" => 181,
        "rows" => 30,
        "prompt" => %{"cols" => 73, "rows" => 6}
      }
    }

    mac = %{mac | chrome_grid: Map.merge(mac.chrome_grid, profiles)}

    for {surfaces, rows, {cols, prompt_rows}} <- [
          {[:agent_chat], 43, {83, 8}},
          {[:agent_chat, :subagent_peek], 41, {37, 7}},
          {[:agent_chat, :tasks_drawer], 30, {73, 6}}
        ] do
      fitted = Render.fitted_target(mac, %Model{ui: nil, surfaces: surfaces})
      assert %{grid_cols: 181, grid_rows: ^rows, prompt_fit: {^cols, ^prompt_rows}} = fitted

      assert Render.transcript("s", fitted, [])["prompt"] == %{
               "cols" => cols,
               "rows" => prompt_rows
             }
    end

    tui = target(:tui, "120x40")
    assert Render.fitted_target(tui, %Model{ui: nil, surfaces: [:agent_chat]}).prompt_fit == nil

    assert Render.fitted_target(mac, %Model{ui: nil, surfaces: [:file_tree]}).prompt_fit == nil
  end

  test "chrome a frontend draws natively around the editor without an entry names the key to add" do
    mac = %{target(:macos, "1440") | chrome_grid: %{}}

    assert_raise ArgumentError, ~r/no "file_tree" entry/, fn ->
      Render.fitted_target(mac, %Model{ui: nil, surfaces: [:file_tree]})
    end
  end

  for id <- @built do
    @id id
    test "#{id} has a grid on every render target" do
      session = Registry.drive(@id)
      model = Session.model(session)
      Session.stop(session)

      for target <- Render.targets(@id), do: Render.fitted_target(target, model)
    end
  end
end
