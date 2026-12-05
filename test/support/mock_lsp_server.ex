defmodule Minga.Test.MockLSPServer do
  @moduledoc """
  A minimal LSP server for testing, launched as a precompiled Elixir module.

  Speaks JSON-RPC 2.0 over stdin/stdout with Content-Length framing.
  Responds to `initialize` with basic capabilities, accepts document
  sync notifications, and can be told to publish diagnostics.

  Used by `LSP.Client` tests to verify the full protocol flow without
  requiring a real language server.

  ## Usage

  Pass `server_config/1` to `LSP.Client` or `LSP.Supervisor` to start the
  mock through the same native stdio transport as any language server.
  """

  @typedoc "Options for the mock server config."
  @type server_config_opt ::
          {:request_configuration, boolean()}
          | {:request_unknown, boolean()}
          | {:show_message, boolean()}
          | {:show_message_request, boolean()}
          | {:report_cancellations, boolean()}
          | {:incremental_sync, boolean()}
          | {:semantic_tokens, boolean()}
          | {:formatting, boolean()}
          | {:stderr_banner, boolean()}
          | {:position_encoding, String.t()}
          | {:initialize, :stall | {:gate, Path.t()}}
          | {:settings, map()}

  @doc """
  Returns a ServerConfig struct suitable for `LSP.Client.start_link/1`.

  Launches a small BEAM directly, without starting the Elixir CLI or compiling a script.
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
        {Keyword.get(opts, :formatting, false), "--formatting"},
        {Keyword.get(opts, :stderr_banner, false), "--stderr-banner"},
        {true, "--position-encoding=#{Keyword.get(opts, :position_encoding, "utf-8")}"}
      ]
      |> Enum.flat_map(fn
        {true, arg} -> [arg]
        {false, _arg} -> []
      end)

    erl = Path.join(to_string(:code.root_dir()), "bin/erl")
    elixir_ebin = Path.join(to_string(:code.lib_dir(:elixir)), "ebin")
    fixture_ebin = Path.dirname(Path.expand(to_string(:code.which(__MODULE__))))
    startup_args = initialize_args(Keyword.get(opts, :initialize))

    %Minga.LSP.ServerConfig{
      name: :mock_lsp,
      command: erl,
      args: [
        "+S",
        "1:1",
        "+A",
        "1",
        "+SDio",
        "1",
        "-noshell",
        "-pa",
        elixir_ebin,
        fixture_ebin,
        "-s",
        "Elixir.Minga.Test.MockLSPServer.Script",
        "run",
        "-extra" | startup_args ++ request_args
      ],
      settings: Keyword.get(opts, :settings, %{})
    }
  end

  defp initialize_args(nil), do: []
  defp initialize_args(:stall), do: ["--stall-initialize"]
  defp initialize_args({:gate, path}), do: ["--initialize-gate=#{path}"]
end
