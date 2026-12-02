defmodule Ledger do
  @moduledoc """
  Plain-text accounting for teams that keep their books next to their code.

  Ledger reads journal files from a workspace, searches them with the fastest tool on the machine, and runs the project's tests before a close. Start with `Ledger.Search.ProjectSearch.search/2` to find postings and `Ledger.Tasks.TestRunner.detect/2` to run checks.
  """

  @version Mix.Project.config()[:version]

  @doc "The application version, read from `mix.exs` at compile time."
  @spec version() :: String.t()
  def version, do: @version
end
