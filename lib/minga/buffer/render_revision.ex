defmodule Minga.Buffer.RenderRevision do
  @moduledoc false

  alias Minga.Buffer.ChangeLog

  @opaque t :: :ets.tid()

  @doc "Starts a revision cell owned by the calling buffer process."
  @spec new() :: t()
  def new do
    table = :ets.new(__MODULE__, [:set, :protected])
    publish(table, 0)
    table
  end

  @doc "Publishes the final sequence of a buffer edit before replying."
  @spec publish(t(), ChangeLog.sequence()) :: :ok
  def publish(table, sequence) do
    true = :ets.insert(table, {self(), sequence})
    :ok
  end

  @doc "Reads the named buffer's sequence without sending it a message."
  @spec read(t(), pid()) :: {:ok, ChangeLog.sequence()} | :unavailable
  def read(table, buffer) do
    case :ets.lookup(table, buffer) do
      [{^buffer, sequence}] -> {:ok, sequence}
      [] -> :unavailable
    end
  rescue
    # The unnamed table dies with its owner, including in-flight observations.
    ArgumentError -> :unavailable
  end
end
