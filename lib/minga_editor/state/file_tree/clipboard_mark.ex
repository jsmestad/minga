defmodule MingaEditor.State.FileTree.ClipboardMark do
  @moduledoc """
  Pending file tree copy or move operation.

  The mark stores the selected source entry until the user chooses a paste destination.
  """

  alias Minga.Core.FileIdentity

  @type operation :: :copy | :move

  @type t :: %__MODULE__{
          path: String.t(),
          name: String.t(),
          dir?: boolean(),
          operation: operation(),
          identity: FileIdentity.t()
        }

  @enforce_keys [:path, :name, :dir?, :operation, :identity]
  defstruct [:path, :name, :dir?, :operation, :identity]

  @doc "Captures the marked directory entry, including a link itself rather than its target."
  @spec capture(String.t(), String.t(), boolean(), operation()) ::
          {:ok, t()} | {:error, File.posix()}
  def capture(path, name, dir?, operation)
      when is_binary(path) and is_binary(name) and is_boolean(dir?) and
             operation in [:copy, :move] do
    with {:ok, stat} <- File.lstat(path) do
      {:ok,
       %__MODULE__{
         path: path,
         name: name,
         dir?: dir?,
         operation: operation,
         identity: FileIdentity.from_stat(stat)
       }}
    end
  end

  @doc "Checks that the marked path still denotes the same entry, regardless of content edits."
  @spec current?(t()) :: boolean()
  def current?(%__MODULE__{path: path, identity: identity}) do
    case File.lstat(path) do
      {:ok, stat} -> FileIdentity.from_stat(stat) == identity
      {:error, _reason} -> false
    end
  end
end
