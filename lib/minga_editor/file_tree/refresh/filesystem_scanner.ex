defmodule MingaEditor.FileTree.Refresh.FilesystemScanner do
  @moduledoc "Filesystem scanner used by the typed file-tree refresh effect."

  @behaviour MingaEditor.FileTree.Refresh.Scanner

  alias Minga.Project.FileTree

  @impl true
  @spec scan(FileTree.t(), term()) :: FileTree.t() | {:error, {:root_unavailable, File.posix()}}
  def scan(%FileTree{} = tree, _context) do
    # A filtered tree rebuilds its whole match list. An unfiltered tree reads only
    # the listings it reports as missing or stale; the request decides which.
    result =
      if FileTree.filtered?(tree),
        do: FileTree.refresh_checked(tree),
        else: FileTree.load_checked(tree)

    case result do
      {:ok, refreshed} -> refreshed
      {:error, reason} -> {:error, {:root_unavailable, reason}}
    end
  end
end
