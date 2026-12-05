defmodule Minga.Clipboard.System do
  @moduledoc """
  System clipboard backend using platform-native tools.

  Reads from and writes to the system clipboard using the best available
  tool for the current platform:

  - **macOS**: native plain-text pasteboard via `osascript`
  - **Linux (Wayland)**: `wl-paste` / `wl-copy`
  - **Linux (X11)**: `xclip -selection clipboard`
  - **Linux (X11 alt)**: `xsel --clipboard`

  All functions degrade gracefully: `read/0` returns `nil` and `write/1`
  returns `:unavailable` when no clipboard tool is found.

  ## Executable caching

  The clipboard tool and its path are detected once on first use and cached
  in `:persistent_term`. The tool doesn't change during a session, so
  repeating `System.find_executable/1` on every read/write is wasted work.
  """

  @behaviour Minga.Clipboard.Behaviour

  # pbcopy infers RTF and EPS from the first bytes. Declare the text type explicitly.
  @write_macos_text """
  ObjC.import("AppKit");
  function run() {
    const input = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
    const board = $.NSPasteboard.generalPasteboard;
    board.clearContents;
    if (!board.setDataForType(input, $.NSPasteboardTypeString)) {
      throw new Error("The pasteboard rejected the text");
    }
  }
  """

  # pbpaste can fall back to RTF or EPS. Editor pastes read only plain text.
  # Write the exact bytes to stdout instead of osascript's line-oriented result.
  @read_macos_text """
  ObjC.import("AppKit");
  function run() {
    const text = $.NSPasteboard.generalPasteboard.stringForType($.NSPasteboardTypeString);
    if (ObjC.unwrap(text) != null) {
      $.NSFileHandle.fileHandleWithStandardOutput.writeData(text.dataUsingEncoding($.NSUTF8StringEncoding));
    }
  }
  """

  # Cached tool info stores the resolved paths for both the read and write
  # executables. The clipboard tool doesn't change during a session, so we
  # detect once and cache in :persistent_term to avoid repeated PATH lookups.
  @typep tool_info ::
           %{read: {String.t(), [String.t()]}, write: {String.t(), [String.t()]}}
           | :none

  @impl true
  @spec read() :: String.t() | nil
  def read do
    case cached_tool_info() do
      %{read: {path, args}} -> run_read(path, args)
      :none -> nil
    end
  end

  @impl true
  @spec write(String.t()) :: :ok | :unavailable | {:error, term()}
  def write(text) when is_binary(text) do
    case cached_tool_info() do
      %{write: command} -> write(text, command)
      :none -> :unavailable
    end
  end

  @doc "Writes through an already resolved clipboard executable and its arguments."
  @spec write(String.t(), {String.t(), [String.t()]}) :: :ok | {:error, term()}
  def write(text, {path, args}) when is_binary(text), do: run_write(path, args, text)

  # ── Tool detection and caching ─────────────────────────────────────────────

  @persistent_term_key {__MODULE__, :tool_info}

  @spec cached_tool_info() :: tool_info()
  defp cached_tool_info do
    case :persistent_term.get(@persistent_term_key, nil) do
      nil ->
        info = detect_tool()
        :persistent_term.put(@persistent_term_key, info)
        info

      info ->
        info
    end
  end

  @doc false
  @spec reset_cache() :: :ok
  def reset_cache do
    :persistent_term.erase(@persistent_term_key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec detect_tool() :: tool_info()
  defp detect_tool do
    find_platform(
      "osascript",
      "osascript",
      ["-l", "JavaScript", "-e", @write_macos_text],
      ["-l", "JavaScript", "-e", @read_macos_text]
    ) ||
      find_platform("wl-copy", "wl-paste", [], ~w[--no-newline]) ||
      find_platform("xclip", "xclip", ~w[-selection clipboard], ~w[-selection clipboard -o]) ||
      find_platform("xsel", "xsel", ~w[--clipboard --input], ~w[--clipboard --output]) ||
      :none
  end

  @spec find_platform(String.t(), String.t(), [String.t()], [String.t()]) :: tool_info() | nil
  defp find_platform(write_cmd, read_cmd, write_args, read_args) do
    with write_path when write_path != nil <- System.find_executable(write_cmd),
         read_path when read_path != nil <- System.find_executable(read_cmd) do
      %{write: {write_path, write_args}, read: {read_path, read_args}}
    else
      _ -> nil
    end
  end

  # ── Read/Write ─────────────────────────────────────────────────────────────

  @spec run_read(String.t(), [String.t()]) :: String.t() | nil
  defp run_read(executable, args) do
    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :use_stdio,
        args: args
      ])

    collect_port_output(port, [])
  rescue
    ErlangError -> nil
    ArgumentError -> nil
  end

  @spec collect_port_output(port(), [binary()]) :: String.t() | nil
  defp collect_port_output(port, chunks) do
    receive do
      {^port, {:data, data}} ->
        collect_port_output(port, [data | chunks])

      {^port, {:exit_status, 0}} ->
        chunks |> Enum.reverse() |> IO.iodata_to_binary()

      {^port, {:exit_status, _code}} ->
        nil
    after
      5_000 ->
        Port.close(port)
        nil
    end
  end

  @spec run_write(String.t(), [String.t()], String.t()) :: :ok | {:error, term()}
  defp run_write(executable, args, text) do
    # The shipped native runner feeds exactly the supplied bytes, closes the
    # child's stdin and owns its process group. Its timeout result is emitted
    # only after the terminated child has been reaped, so a later clipboard
    # writer cannot overtake a still-running older command.
    helper = Path.join(:code.priv_dir(:minga), "minga-hook-runner")
    command = "exec " <> Enum.map_join([executable | args], " ", &shell_quote/1)
    arguments = ["5000", Integer.to_string(byte_size(text)), command]

    port =
      Port.open({:spawn_executable, helper}, [
        :binary,
        :exit_status,
        :use_stdio,
        args: arguments
      ])

    if text != "", do: Port.command(port, text)
    await_write_result(port, [])
  rescue
    e in [ErlangError, ArgumentError] -> {:error, Exception.message(e)}
  end

  @spec shell_quote(String.t()) :: String.t()
  defp shell_quote(arg), do: "'" <> String.replace(arg, "'", "'\"'\"'") <> "'"

  @spec await_write_result(port(), [binary()]) :: :ok | {:error, term()}
  defp await_write_result(port, chunks) do
    receive do
      {^port, {:data, data}} ->
        await_write_result(port, [data | chunks])

      {^port, {:exit_status, 0}} ->
        chunks |> Enum.reverse() |> IO.iodata_to_binary() |> decode_write_result()

      {^port, {:exit_status, code}} ->
        {:error, {:clipboard_runner_exit, code}}
    end
  end

  @spec decode_write_result(binary()) :: :ok | {:error, term()}
  defp decode_write_result(output) do
    case JSON.decode(output) do
      {:ok, %{"status" => "allow"}} -> :ok
      {:ok, %{"reason" => %{"type" => "timeout"}}} -> {:error, :timeout}
      {:ok, %{"reason" => %{"type" => "exit", "status" => code}}} -> {:error, "exit #{code}"}
      _ -> {:error, :clipboard_runner_failed}
    end
  end
end
