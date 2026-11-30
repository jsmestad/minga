defmodule MingaEditor.SyntaxPrewarmTest do
  use ExUnit.Case, async: true

  alias MingaEditor.SyntaxPrewarm

  defmodule FilesServer do
    @moduledoc false
    use GenServer

    @spec start_link([String.t()]) :: GenServer.on_start()
    def start_link(files), do: GenServer.start_link(__MODULE__, files)
    @impl true
    def init(files), do: {:ok, files}
    @impl true
    def handle_call(:files, _from, files), do: {:reply, files, files}
  end

  test "the most common languages with a grammar come first, and files without one are ignored" do
    paths =
      ~w(lib/a.ex lib/b.ex lib/c.exs test/d_test.exs main.go cmd/tool.go README.md notes.txt LICENSE)

    assert SyntaxPrewarm.most_common_languages(paths, 2) == ["elixir", "go"]
    assert SyntaxPrewarm.most_common_languages(paths, 5) == ["elixir", "go", "markdown"]
    assert SyntaxPrewarm.most_common_languages([], 3) == []
  end

  test "running prepares the project's languages and reports them" do
    files = start_supervised!({FilesServer, ~w(a.ex b.ex c.go)})
    pool = :"syntax_prewarm_pool_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Minga.Parser.Pool, name: pool, size: 2, parser_path: "/missing/minga-parser"}
    )

    request = SyntaxPrewarm.request(files, pool, limit: 1)
    assert SyntaxPrewarm.run(request.effect) == {:ok, ["elixir"]}
  end

  test "an unavailable project server fails the run instead of crashing it" do
    pool = :"syntax_prewarm_pool_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Minga.Parser.Pool, name: pool, size: 1, parser_path: "/missing/minga-parser"}
    )

    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, _, _}

    assert {:error, _reason} = SyntaxPrewarm.run(SyntaxPrewarm.request(dead, pool).effect)
  end
end
