defmodule Minga.Session.LegacySwapRecord do
  @moduledoc """
  Writes review records byte for byte as builds before #4713 wrote them: a review frame that holds only the dirty snapshot and the committed digest and snapshot, with no text, unreviewed flag or pending checkpoint.

  Tests use it to prove that records already on disk keep loading. It is written out by hand on purpose, so a change to `Minga.Session.Swap`'s encoder cannot change what "the old format" means.
  """

  @doc """
  Writes a legacy review record for `path` in `swap_dir` under `os_pid`.

  `saved` is the committed `{digest, snapshot}` or `nil`; `dirty` is the dirty snapshot or `nil`. A clean record has empty `content`.
  """
  @spec write(String.t(), keyword()) :: String.t()
  def write(path, opts) do
    swap_dir = Keyword.fetch!(opts, :swap_dir)
    os_pid = Keyword.fetch!(opts, :os_pid)
    kind = Keyword.fetch!(opts, :kind)
    content = Keyword.get(opts, :content, "")
    dirty = Keyword.get(opts, :dirty) || ""
    saved = Keyword.get(opts, :saved)
    {incarnation, generation, written} = Keyword.get(opts, :revision, {1, 1, 1})

    header =
      "path=#{path}\nos_pid=#{os_pid}\nmtime=#{System.os_time(:second)}" <>
        disk_base(Keyword.get(opts, :disk_base))

    review_frame =
      case saved do
        nil ->
          <<byte_size(dirty)::64, dirty::binary, 0>>

        {digest, snapshot} ->
          <<byte_size(dirty)::64, dirty::binary, 1, digest::binary, snapshot::binary>>
      end

    kind_code = if kind == :dirty, do: 1, else: 0

    bytes =
      <<"MINGA_SWAP_V2\n", byte_size(header)::32, byte_size(content)::64, incarnation::64,
        generation::64, written::signed-64, kind_code::8, header::binary, content::binary,
        review_frame::binary, :crypto.hash(:sha256, review_frame)::binary>>

    swap_path = Minga.Session.Swap.swap_path(path, swap_dir: swap_dir, os_pid: os_pid)
    File.mkdir_p!(swap_dir)
    File.write!(swap_path, bytes)
    swap_path
  end

  @spec disk_base(<<_::256>> | :missing | nil) :: String.t()
  defp disk_base(nil), do: ""
  defp disk_base(:missing), do: "\ndisk_base=missing"
  defp disk_base(digest), do: "\ndisk_base=" <> Base.encode16(digest)
end
