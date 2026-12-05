defmodule Minga.Clipboard.SystemOrderTest do
  # Runs a real OS process tree (Port open and system process inspection).
  use ExUnit.Case, async: false

  alias Minga.Clipboard.System, as: ClipboardSystem

  @moduletag :tmp_dir
  @moduletag timeout: 20_000

  test "a timed-out writer cannot leave a descendant able to overwrite the next copy", %{
    tmp_dir: dir
  } do
    ready = Path.join(dir, "ready")
    release = Path.join(dir, "release")
    board = Path.join(dir, "board")
    ps = System.find_executable("ps")
    assert {"", 0} = System.cmd(System.find_executable("mkfifo"), [ready, release])
    File.write!(board, "PREVIOUS")

    tool =
      write_tool(dir, "copy tool's input", ~S"""
      #!/bin/sh
      dir=${0%/*}
      text=$(/bin/cat)
      if [ "$text" = OLDER ]; then
        /bin/sh -c '
          trap "" TERM
          printf "%s\n" "$$" > "$1"
          IFS= read -r permit < "$2"
          printf OLDER > "$3"
        ' delayed "$dir/ready" "$dir/release" "$dir/board" &
        wait "$!"
      else
        printf '%s' "$text" > "$dir/board"
      fi
      """)

    old = Task.async(fn -> ClipboardSystem.write("OLDER", {tool, []}) end)

    # The readiness pipe is opened by the actual descendant after installing
    # its TERM handler. It cannot mutate the board until explicitly released.
    {child, 0} = System.cmd("/bin/cat", [ready])
    child = String.trim(child)
    assert {_, ""} = Integer.parse(child)

    on_exit(fn ->
      if runnable?(ps, child), do: System.cmd("/bin/kill", ["-KILL", child])
    end)

    assert Task.await(old, 10_000) == {:error, :timeout}
    refute runnable?(ps, child), "the held writer survived timeout and can still commit OLDER"
    assert File.read!(board) == "PREVIOUS"

    assert :ok = ClipboardSystem.write("NEWER", {tool, []})
    assert File.read!(board) == "NEWER"
  end

  defp runnable?(ps, pid) do
    case System.cmd(ps, ["-o", "stat=", "-p", pid]) do
      {state, 0} -> not String.starts_with?(String.trim(state), "Z")
      {_output, _status} -> false
    end
  end

  defp write_tool(dir, name, script) do
    path = Path.join(dir, name)
    File.write!(path, script)
    File.chmod!(path, 0o755)
    path
  end
end
