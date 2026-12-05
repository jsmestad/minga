defmodule Minga.Test.ClipboardFixture do
  @moduledoc "An isolated clipboard owner for tests using the per-test clipboard mock."

  @spec start!() :: pid()
  def start! do
    server = ExUnit.Callbacks.start_supervised!({Minga.Clipboard, name: nil})
    Mox.allow(Minga.Clipboard.Mock, self(), server)
    Process.put(__MODULE__, server)
    server
  end

  @spec server() :: GenServer.server()
  def server, do: Process.get(__MODULE__, Minga.Clipboard)

  @spec interaction() :: MingaEditor.State.Interaction.t()
  def interaction do
    MingaEditor.State.Interaction.new(clipboard_server: server())
  end
end
