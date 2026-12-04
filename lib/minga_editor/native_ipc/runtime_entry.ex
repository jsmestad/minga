defmodule MingaEditor.NativeIPC.RuntimeEntry do
  @moduledoc "Security validation for native IPC runtime files and directories."

  import Bitwise

  @doc "Validates a runtime entry's type, owner, and exact Unix permission bits."
  @spec validate_private(String.t(), atom(), non_neg_integer(), non_neg_integer()) ::
          :ok | {:error, term()}
  def validate_private(path, expected_type, euid, permissions) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: ^expected_type, uid: ^euid, mode: mode}}
      when (mode &&& 0o777) == permissions ->
        :ok

      {:ok, %File.Stat{} = stat} ->
        {:error, {:insecure_runtime_entry, path, stat.type, stat.uid, stat.mode &&& 0o777}}

      {:error, reason} ->
        {:error, {:runtime_entry, path, reason}}
    end
  end

  @doc "Listens on a Unix socket using bounded four-byte message framing."
  @spec listen(String.t(), pos_integer(), pos_integer()) :: {:ok, port()} | {:error, term()}
  def listen(socket_path, max_frame, backlog) do
    :gen_tcp.listen(0, [
      :binary,
      {:ifaddr, {:local, socket_path}},
      {:active, false},
      {:packet, 4},
      {:packet_size, max_frame},
      {:backlog, backlog},
      {:reuseaddr, true}
    ])
  end

  @doc "Stages a private JSON descriptor inside its already-private directory."
  @spec stage_descriptor(String.t(), map(), non_neg_integer()) :: :ok | {:error, term()}
  def stage_descriptor(temp, contents, euid) do
    with :ok <- File.write(temp, JSON.encode!(contents) <> "\n", [:exclusive]),
         :ok <- File.chmod(temp, 0o600) do
      validate_private(temp, :regular, euid, 0o600)
    end
  end

  @spec random_secret(pos_integer()) :: String.t()
  def random_secret(bytes),
    do: bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
end
