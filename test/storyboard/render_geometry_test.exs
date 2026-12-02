defmodule Minga.Storyboard.RenderGeometryTest do
  @moduledoc """
  The grid each render target lays out in follows the chrome open at the scenario's reached frame (`Render.fitted_target/2`), the way a frontend reports its grid fit (ADR-0001). A scenario that shows chrome macOS draws natively around the editor must have that grid in `test/storyboard/macos_geometry.json`.
  """

  use ExUnit.Case, async: true

  alias Minga.RenderModel.UI
  alias Minga.RenderModel.UI.TabBar
  alias Minga.RenderModel.UI.TabBar.Tab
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
      {mac, [], {177, 45}},
      {mac, [:file_tree], {146, 45}},
      {mac, [:git_status], {146, 45}},
      # The native home has no file tabs. The terminal keeps its one-row header.
      {mac, [:empty_state], {179, 45}},
      {tui, [:empty_state], {tui.cols, tui.rows - 1}},
      {target(:tui, "80x24"), [:empty_state], {80, 23}},
      {mac, [:minibuffer], {177, 40}},
      {mac, [:tasks_drawer], {177, 32}},
      {mac, [:tasks_drawer, :agent_chat], {179, 31}},
      {mac, [:output_drawer], {177, 34}},
      {tui, [:output_drawer], {tui.cols, tui.grid_rows}},
      {mac, [:tasks_drawer, :minibuffer], {177, 28}},
      {mac, [:task_review], {177, 45}},
      {mac, [:minibuffer, :task_review], {177, 40}},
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
  test "a second header row needs both multiple visible workspaces and a visible tab" do
    target = target(:tui, "80x24")
    spaces = for id <- 1..2, do: %Workspace{id: id, kind: :manual, label: "Space #{id}", icon: ""}
    tabs = for id <- 1..2, do: %Tab{id: id, workspace_id: 1, label: "File #{id}", icon: ""}

    for {spaces, tabs, grid_rows} <- [
          {spaces, tabs, 22},
          {spaces, Enum.take(tabs, 1), 22},
          {spaces, [], 23},
          {Enum.take(spaces, 1), tabs, 23}
        ] do
      ui = %UI{
        workspaces: %Workspaces{visible?: true, workspaces: spaces},
        tab_bar: %TabBar{visible?: true, tabs: tabs}
      }

      fitted = Render.fitted_target(target, %Model{ui: ui})
      assert {fitted.grid_cols, fitted.grid_rows} == {80, grid_rows}
      assert {fitted.cols, fitted.rows} == {80, 24}
    end
  end

  test "the conversation carries the composer's fit on macOS, and only there" do
    fitted =
      Render.fitted_target(target(:macos, "1440"), %Model{ui: nil, surfaces: [:agent_chat]})

    assert fitted.prompt_fit == {173, 8}

    assert Render.transcript("s", Map.put(fitted, :theme, :astrodark), [])["prompt"] == %{
             "cols" => 173,
             "rows" => 8
           }

    tui = target(:tui, "120x40")
    assert Render.fitted_target(tui, %Model{ui: nil, surfaces: [:agent_chat]}).prompt_fit == nil

    mac = target(:macos, "1440")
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
