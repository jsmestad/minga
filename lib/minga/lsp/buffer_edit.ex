defmodule Minga.LSP.BufferEdit do
  @moduledoc "Applies LSP text edits against the exact open-buffer snapshot the caller validated."

  alias Minga.Buffer
  alias Minga.Buffer.TextSnapshot
  alias Minga.LSP.PositionEncoding
  alias Minga.LSP.TextEdit

  @doc """
  Applies the edits and replaces the buffer only if its exact snapshot identity still matches.

  `source` is the edit's author: `:lsp`, Minga's author key, or the legacy unattributed `:agent`.
  """
  @spec apply(
          pid(),
          TextSnapshot.t(),
          [map()],
          PositionEncoding.encoding(),
          :agent | :lsp | Minga.Buffer.Author.key()
        ) ::
          {:ok, non_neg_integer()} | {:error, TextEdit.error() | :read_only | :stale}
  def apply(pid, %TextSnapshot{content: content} = snapshot, edits, encoding, source) do
    with {:ok, replacement} <- TextEdit.apply(content, edits, encoding) do
      Buffer.replace_content_if_snapshot(
        pid,
        TextSnapshot.identity(snapshot),
        replacement,
        source
      )
    end
  end
end
