defmodule Minga.Test.MockLSPServer do
  @moduledoc """
  A minimal LSP server for testing, implemented as an Elixir script.

  Speaks JSON-RPC 2.0 over stdin/stdout with Content-Length framing.
  Responds to `initialize` with basic capabilities, accepts document
  sync notifications, and can be told to publish diagnostics.

  Used by `LSP.Client` tests to verify the full protocol flow without
  requiring a real language server.

  ## Usage

  Start via `Port.open/2` pointing at `elixir` with this script as arg.
  The mock server reads from stdin and writes responses to stdout.
  """

  @doc """
  Returns the path to the mock server script.
  """
  @spec script_path() :: String.t()
  def script_path do
    Path.join([__DIR__, "mock_lsp_server_script.exs"])
  end

  @typedoc "Options for the mock server config."
  @type server_config_opt ::
          {:request_configuration, boolean()}
          | {:request_unknown, boolean()}
          | {:show_message, boolean()}
          | {:show_message_request, boolean()}
          | {:report_cancellations, boolean()}
          | {:incremental_sync, boolean()}
          | {:semantic_tokens, boolean()}
          | {:stderr_banner, boolean()}
          | {:position_encoding, String.t()}
          | {:settings, map()}

  @doc """
  Returns a ServerConfig struct suitable for `LSP.Client.start_link/1`.

  Uses a small Elixir VM with the mock script as the argument.
  """
  @spec server_config([server_config_opt()]) :: Minga.LSP.ServerRegistry.server_config()
  def server_config(opts \\ []) do
    request_args =
      [
        {Keyword.get(opts, :request_configuration, false), "--request-configuration"},
        {Keyword.get(opts, :request_unknown, false), "--request-unknown"},
        {Keyword.get(opts, :show_message, false), "--show-message"},
        {Keyword.get(opts, :show_message_request, false), "--show-message-request"},
        {Keyword.get(opts, :report_cancellations, false), "--report-cancellations"},
        {Keyword.get(opts, :incremental_sync, false), "--incremental-sync"},
        {Keyword.get(opts, :semantic_tokens, false), "--semantic-tokens"},
        {Keyword.get(opts, :stderr_banner, false), "--stderr-banner"},
        {true, "--position-encoding=#{Keyword.get(opts, :position_encoding, "utf-8")}"}
      ]
      |> Enum.flat_map(fn
        {true, arg} -> [arg]
        {false, _arg} -> []
      end)

    %Minga.LSP.ServerConfig{
      name: :mock_lsp,
      command: "elixir",
      args: ["--erl", "+S 2:2 +A 1", script_path() | request_args],
      settings: Keyword.get(opts, :settings, %{})
    }
  end
end
