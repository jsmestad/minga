defmodule Minga.Buffer.Persistence do
  @moduledoc """
  Stateless file persistence operations for buffers.

  `Minga.Buffer.Process` owns the process transaction: undo state, dirty state, events, timers, and registry updates. This module owns the file-system and remote-storage details that make those transactions possible: reading content, writing content, collecting file metadata, fingerprinting saved content, and deciding whether the backing file changed since the buffer last saved or loaded it.
  """

  alias Minga.Buffer.Persistence.LocalWriter
  alias Minga.Buffer.Persistence.SystemFileSystem
  alias Minga.Buffer.SaveState
  alias Minga.Buffer.State, as: BufState
  alias Minga.Buffer.State.LocalPersistence
  alias Minga.Core.Unicode

  @type storage :: BufState.storage()
  @type metadata :: {mtime :: integer() | nil, size :: non_neg_integer() | nil}
  @type state_or_storage :: BufState.t() | storage()
  @type saved_content_status :: SaveState.saved_content_status()
  @type write_policy :: :replace | :exclusive_create

  @doc "Loads initial buffer content from storage or returns the supplied scratch content when no path is set."
  @spec load_content(storage(), String.t() | nil, String.t()) ::
          {:ok, String.t(), String.t() | nil, metadata()} | {:error, term()}
  @spec load_content(storage(), String.t() | nil, String.t(), boolean()) ::
          {:ok, String.t(), String.t() | nil, metadata()} | {:error, term()}
  def load_content(storage, path, initial_content, allow_missing? \\ true)

  def load_content(_storage, nil, initial_content, _allow_missing?),
    do: {:ok, initial_content, nil, {nil, nil}}

  def load_content(storage, file_path, _initial_content, allow_missing?) do
    case read_content(storage, file_path) do
      {:ok, text} ->
        if Unicode.valid_utf8?(text) do
          {:ok, text, file_path, file_metadata(storage, file_path)}
        else
          {:error, :binary_file}
        end

      {:error, :enoent} when allow_missing? ->
        {:ok, "", file_path, {nil, nil}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Reads file content through the buffer's storage backend."
  @spec read_content(state_or_storage(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def read_content(%BufState{storage: storage}, path), do: read_content(storage, path)
  def read_content(:local, path), do: File.read(path)

  def read_content({:remote, node, _base_path}, path) do
    :erpc.call(
      node,
      Minga.Distribution.File,
      :read_local,
      [path, Minga.Distribution.File.max_file_bytes()],
      5_000
    )
  catch
    :exit, reason -> remote_unavailable(reason)
    :error, {:erpc, _reason} = reason -> remote_unavailable(reason)
  end

  @doc "Writes file content, optionally rechecking its authority immediately before commit."
  @spec write_content(BufState.t(), String.t(), String.t(), write_policy(), keyword()) ::
          :ok | {:error, term()}
  def write_content(state, file_path, content, policy \\ :replace, opts \\ [])

  def write_content(
        %BufState{storage: :local, local_persistence: %LocalPersistence{} = config},
        file_path,
        content,
        policy,
        opts
      ) do
    write_local(config, file_path, content, policy, opts)
  end

  def write_content(
        %BufState{storage: {:remote, node, _base_path}},
        file_path,
        content,
        policy,
        opts
      ) do
    with :ok <- LocalWriter.check_commit(opts) do
      :erpc.call(node, File, :write, [file_path, content, write_modes(policy)], 10_000)
    end
  catch
    :exit, reason -> remote_unavailable(reason)
    :error, {:erpc, _reason} = reason -> remote_unavailable(reason)
  end

  @spec write_local(LocalPersistence.t(), String.t(), String.t(), write_policy(), keyword()) ::
          :ok | {:error, term()}
  defp write_local(
         %LocalPersistence{file_system: nil},
         file_path,
         content,
         policy,
         opts
       ) do
    LocalWriter.write(file_path, content, policy, SystemFileSystem, opts)
  end

  defp write_local(
         %LocalPersistence{file_system: file_system, file_system_options: fs_opts},
         file_path,
         content,
         policy,
         opts
       )
       when is_atom(file_system) and not is_nil(file_system) do
    LocalWriter.write(file_path, content, policy, file_system, Keyword.merge(fs_opts, opts))
  end

  @spec write_modes(write_policy()) :: [File.mode()]
  defp write_modes(:replace), do: []
  defp write_modes(:exclusive_create), do: [:exclusive]

  @doc "Deletes the file at `file_path` through the buffer's storage backend. A symlink is removed, not its target."
  @spec delete_content(BufState.t(), String.t()) :: :ok | {:error, term()}
  def delete_content(
        %BufState{storage: :local, local_persistence: %LocalPersistence{} = config},
        file_path
      ) do
    case config do
      %LocalPersistence{file_system: nil} -> SystemFileSystem.remove(file_path, [])
      %LocalPersistence{file_system: fs, file_system_options: opts} -> fs.remove(file_path, opts)
    end
  end

  def delete_content(%BufState{storage: {:remote, node, _base_path}}, file_path) do
    :erpc.call(node, File, :rm, [file_path], 10_000)
  catch
    :exit, reason -> remote_unavailable(reason)
    :error, {:erpc, _reason} = reason -> remote_unavailable(reason)
  end

  @doc "Returns `{mtime, size}` for a file, or `{nil, nil}` when metadata cannot be read."
  @spec file_metadata(state_or_storage(), String.t() | nil) :: metadata()
  def file_metadata(_state_or_storage, nil), do: {nil, nil}

  def file_metadata(state_or_storage, path) do
    case file_info(state_or_storage, path) do
      {:ok, %{mtime: mtime, size: size}} -> {mtime, size}
      {:error, _} -> {nil, nil}
    end
  end

  @doc "Returns file information through the buffer's storage backend."
  @spec file_info(state_or_storage(), String.t()) :: {:ok, File.Stat.t()} | {:error, term()}
  def file_info(%BufState{storage: storage}, path), do: file_info(storage, path)
  def file_info(:local, path), do: File.stat(path, time: :posix)

  def file_info({:remote, node, _base_path}, path) do
    :erpc.call(node, File, :stat, [path, [time: :posix]], 5_000)
  catch
    :exit, reason -> remote_unavailable(reason)
    :error, {:erpc, _reason} = reason -> remote_unavailable(reason)
  end

  @doc "Returns true when two path spellings identify the same file in the buffer's storage."
  @spec same_file?(BufState.t(), String.t() | nil, String.t()) :: boolean()
  def same_file?(_state, nil, _right), do: false

  def same_file?(state, left, right) do
    if Path.expand(left) == Path.expand(right) do
      true
    else
      same_storage_identity?(file_info(state, left), file_info(state, right))
    end
  end

  @spec same_storage_identity?(
          {:ok, File.Stat.t()} | {:error, term()},
          {:ok, File.Stat.t()} | {:error, term()}
        ) :: boolean()
  defp same_storage_identity?({:ok, left}, {:ok, right}) do
    storage_identity(left) == storage_identity(right)
  end

  defp same_storage_identity?(_left, _right), do: false

  @spec storage_identity(File.Stat.t()) ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer()}
  defp storage_identity(stat), do: {stat.major_device, stat.minor_device, stat.inode}

  @doc "Returns true when the backing file differs from the buffer's saved baseline."
  @spec changed_since_saved?(BufState.t(), integer() | nil, non_neg_integer() | nil) :: boolean()
  def changed_since_saved?(%BufState{} = state, disk_mtime, disk_size) do
    BufState.changed_since_saved?(state, disk_mtime, disk_size, saved_content_status(state))
  end

  @doc "Fingerprints content with the algorithm used to track saved file baselines."
  @spec content_fingerprint(String.t()) :: binary()
  def content_fingerprint(content), do: SaveState.content_fingerprint(content)

  @doc "Returns a saved-content fingerprint only when a path and concrete mtime make the baseline meaningful."
  @spec saved_content_fingerprint(String.t() | nil, integer() | nil, String.t()) :: binary() | nil
  def saved_content_fingerprint(path, mtime, content) do
    SaveState.saved_content_fingerprint(path, mtime, content)
  end

  @spec saved_content_status(BufState.t()) :: saved_content_status()
  defp saved_content_status(%BufState{file_path: path} = state) when is_binary(path) do
    hash = BufState.file_hash(state)

    if is_binary(hash) do
      saved_content_status_for_hash(state, path, hash)
    else
      :unknown
    end
  end

  defp saved_content_status(_state), do: :unknown

  @spec saved_content_status_for_hash(BufState.t(), String.t(), binary()) ::
          saved_content_status()
  defp saved_content_status_for_hash(state, path, hash) do
    case read_content(state, path) do
      {:ok, content} -> if content_fingerprint(content) == hash, do: :same, else: :changed
      {:error, _reason} -> :changed
    end
  end

  @spec remote_unavailable(term()) :: {:error, {:remote_unavailable, term()}}
  defp remote_unavailable(reason), do: {:error, {:remote_unavailable, reason}}
end
