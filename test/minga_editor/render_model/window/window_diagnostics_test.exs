defmodule MingaEditor.RenderModel.Window.WindowDiagnosticsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Diagnostics.Diagnostic
  alias Minga.RenderModel.Window.DiagnosticRange
  alias MingaEditor.RenderModel.Window.WindowDiagnostics

  defp diagnostic(start_line, end_line, message \\ "d") do
    %Diagnostic{
      range: %{start_line: start_line, start_col: 0, end_line: end_line, end_col: 3},
      severity: :error,
      message: message
    }
  end

  defp view(diagnostics, revision \\ 7),
    do:
      WindowDiagnostics.apply_change(
        WindowDiagnostics.empty(),
        {:changed, revision, diagnostics, %{}}
      )

  test "an unchanged revision keeps the same retained terms" do
    current = view([diagnostic(1, 1), diagnostic(4, 6)])
    next = WindowDiagnostics.apply_change(current, :unchanged)

    assert :erts_debug.same(current, next)
    assert :erts_debug.same(current.diagnostics, next.diagnostics)
  end

  test "a change to revision 0 resets to the empty view" do
    current = view([diagnostic(1, 1)])

    assert WindowDiagnostics.apply_change(current, {:changed, 0, [], %{}}) ==
             WindowDiagnostics.empty()

    assert WindowDiagnostics.snapshot(WindowDiagnostics.empty()) == {0, []}
    assert WindowDiagnostics.visible(WindowDiagnostics.empty(), 0, 100) == []
  end

  test "visible keeps published order, duplicates and malformed spans" do
    late = diagnostic(9, 9, "late")
    duplicate = diagnostic(9, 9, "late")
    malformed = diagnostic(12, 8, "malformed")
    spanning = diagnostic(0, 20, "spanning")
    outside = diagnostic(30, 31, "outside")
    current = view([late, outside, malformed, duplicate, spanning])

    assert WindowDiagnostics.visible(current, 9, 9) == [late, malformed, duplicate, spanning]
    assert WindowDiagnostics.visible(current, 21, 29) == []
    assert WindowDiagnostics.visible(current, 5, 4) == []
  end

  test "the inline message ignores an exclusive line end but includes point diagnostics" do
    spanning = %{
      diagnostic(1, 2, "previous error")
      | range: %{start_line: 1, start_col: 1, end_line: 2, end_col: 0}
    }

    warning = %{diagnostic(2, 2, "This line") | severity: :warning, source: "Expert"}

    point = %{
      diagnostic(3, 3, "point")
      | range: %{start_line: 3, start_col: 0, end_line: 3, end_col: 0}
    }

    current = view([spanning, warning, point])

    assert WindowDiagnostics.cursor_message(current, 1) == "previous error"
    assert WindowDiagnostics.cursor_message(current, 2) == "Expert: This line"
    assert WindowDiagnostics.cursor_message(current, 3) == "point"
    assert WindowDiagnostics.cursor_message(current, 4) == nil
  end

  test "the inline message selects by severity and then published order" do
    malformed = diagnostic(7, 1, "Malformed range")
    warning = %{diagnostic(0, 6, "Earlier warning") | severity: :warning}
    first = diagnostic(1, 6, "First error")
    second = diagnostic(4, 6, "Second error")

    assert WindowDiagnostics.cursor_message(view([malformed, warning, first, second]), 5) ==
             "First error"

    assert WindowDiagnostics.cursor_message(view([malformed, warning, second, first]), 5) ==
             "Second error"
  end

  test "a blank winning message does not expose a less severe diagnostic" do
    warning = %{diagnostic(0, 2, "Earlier warning") | severity: :warning}
    error = diagnostic(1, 2, " \t\rIgnored second line")

    assert WindowDiagnostics.cursor_message(view([warning, error]), 1) == nil
  end

  test "an oversized diagnostic stays on one line and ends on a valid UTF-8 boundary" do
    entry = %{diagnostic(1, 1, String.duplicate("é", 2_100) <> "\nextra") | source: "Expert"}

    assert WindowDiagnostics.cursor_message(view([entry]), 1) ==
             "Expert: " <> String.duplicate("é", 2_042) <> "…"
  end

  property "viewport ranges from visible candidates equal ranges from the full list" do
    line = integer(0..60)

    check all(
            spans <- list_of(tuple({line, line}), max_length: 60),
            top <- line,
            rows <- integer(0..25)
          ) do
      diagnostics =
        spans
        |> Enum.with_index()
        |> Enum.map(fn {{first, last}, i} -> diagnostic(first, last, "d#{rem(i, 3)}") end)

      bottom = top + rows
      current = view(diagnostics)
      candidates = WindowDiagnostics.visible(current, top, top + max(rows - 1, 0))

      assert DiagnosticRange.from_diagnostics(candidates, top, bottom) ==
               DiagnosticRange.from_diagnostics(diagnostics, top, bottom)
    end
  end
end
