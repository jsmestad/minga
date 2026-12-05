defmodule MingaEditor.Commands.DiagnosticNavigationTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Command
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.LSP.SyncServer
  alias MingaEditor.RenderPipeline.TestHelpers

  @tag :tmp_dir
  test "next and previous visit each distinct caret in buffer order across diagnostic encodings",
       %{tmp_dir: dir} do
    state = TestHelpers.base_state(content: "🙂abcdef\nnext")
    buf = state.workspace.buffers.active
    path = Path.join(dir, "diagnostic.ex")
    :ok = Buffer.save_as(buf, path)
    uri = SyncServer.path_to_uri(path)

    Diagnostics.publish(:expert, uri, [
      at(0, 5, :utf8),
      at(0, 3, :utf32),
      at(1, 0, :utf8),
      at(0, 3, :utf16)
    ])

    on_exit(fn -> Diagnostics.clear(:expert, uri) end)

    {:ok, %Command{execute: forward}} = Command.lookup(:next_diagnostic)
    {:ok, %Command{execute: backward}} = Command.lookup(:prev_diagnostic)

    for expected <- [{0, 5}, {0, 6}, {1, 0}, {0, 5}] do
      forward.(state)
      assert Buffer.cursor(buf) == expected
    end

    for expected <- [{1, 0}, {0, 6}, {0, 5}, {1, 0}] do
      backward.(state)
      assert Buffer.cursor(buf) == expected
    end
  end

  @tag :tmp_dir
  test "navigation wraps between reachable carets even with stale rows or columns inside a grapheme",
       %{tmp_dir: dir} do
    state = TestHelpers.base_state(content: "Ábc\r\nnext")
    buf = state.workspace.buffers.active
    path = Path.join(dir, "unicode.ex")
    :ok = Buffer.save_as(buf, path)
    uri = SyncServer.path_to_uri(path)

    Diagnostics.publish(:expert, uri, [
      at(0, 1, :utf32),
      at(0, 3, :utf8),
      at(0, 99, :utf8),
      at(9, 0, :utf8)
    ])

    on_exit(fn -> Diagnostics.clear(:expert, uri) end)

    {:ok, %Command{execute: forward}} = Command.lookup(:next_diagnostic)
    {:ok, %Command{execute: backward}} = Command.lookup(:prev_diagnostic)

    for expected <- [{0, 3}, {0, 5}, {0, 0}] do
      forward.(state)
      assert Buffer.cursor(buf) == expected
    end

    backward.(state)
    assert Buffer.cursor(buf) == {0, 5}
  end

  defp at(row, col, encoding) do
    %Diagnostic{
      range: %{start_line: row, start_col: col, end_line: row, end_col: col + 1},
      severity: :warning,
      message: "check this position",
      encoding: encoding
    }
  end
end
