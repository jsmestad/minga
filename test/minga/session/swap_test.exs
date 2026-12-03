defmodule Minga.Session.SwapTest do
  use ExUnit.Case, async: true

  alias Minga.Session.LegacySwapRecord
  alias Minga.Session.Swap
  alias Minga.Session.Swap.Prepared

  @moduletag :tmp_dir

  defp swap_opts(tmp_dir) do
    [swap_dir: tmp_dir, os_pid: 99_999]
  end

  describe "swap_path/2" do
    test "is deterministic for the same file path", %{tmp_dir: tmp_dir} do
      opts = swap_opts(tmp_dir)
      assert Swap.swap_path("/foo/bar.ex", opts) == Swap.swap_path("/foo/bar.ex", opts)
    end

    test "different paths produce different swap paths", %{tmp_dir: tmp_dir} do
      opts = swap_opts(tmp_dir)
      refute Swap.swap_path("/foo/bar.ex", opts) == Swap.swap_path("/foo/baz.ex", opts)
    end

    test "produces a .swap file in the swap directory", %{tmp_dir: tmp_dir} do
      opts = swap_opts(tmp_dir)
      path = Swap.swap_path("/foo/bar.ex", opts)
      assert String.ends_with?(path, ".swap")
      assert String.starts_with?(path, tmp_dir)
    end

    test "includes OS PID in the filename", %{tmp_dir: tmp_dir} do
      path = Swap.swap_path("/foo/bar.ex", swap_dir: tmp_dir, os_pid: 12_345)
      assert String.contains?(Path.basename(path), ".12345.")
    end
  end

  describe "write/3 and read/1 round-trip" do
    test "preserves content and metadata", %{tmp_dir: tmp_dir} do
      opts = swap_opts(tmp_dir)
      content = "defmodule Foo do\n  def bar, do: :ok\nend\n"
      :ok = Swap.write("/tmp/test.ex", content, opts)

      swap_path = Swap.swap_path("/tmp/test.ex", opts)
      assert {:ok, meta, ^content} = Swap.read(swap_path)
      assert meta.path == "/tmp/test.ex"
      assert meta.os_pid == 99_999
      assert is_integer(meta.mtime)
      assert meta.swap_path == swap_path
    end

    test "preserves empty content", %{tmp_dir: tmp_dir} do
      opts = swap_opts(tmp_dir)
      :ok = Swap.write("/tmp/empty.ex", "", opts)
      swap_path = Swap.swap_path("/tmp/empty.ex", opts)
      assert {:ok, _meta, ""} = Swap.read(swap_path)
    end

    test "preserves unicode content", %{tmp_dir: tmp_dir} do
      opts = swap_opts(tmp_dir)
      content = "# 🎉 Héllo wörld\ndef café, do: :naïve\n"
      :ok = Swap.write("/tmp/unicode.ex", content, opts)
      swap_path = Swap.swap_path("/tmp/unicode.ex", opts)
      assert {:ok, _meta, ^content} = Swap.read(swap_path)
    end

    test "preserves content containing the old text delimiter", %{tmp_dir: tmp_dir} do
      opts = swap_opts(tmp_dir)
      # This content would break a \n---\n text delimiter approach
      content = "before\n---\nafter\n---\nmore"
      :ok = Swap.write("/tmp/tricky.ex", content, opts)
      swap_path = Swap.swap_path("/tmp/tricky.ex", opts)
      assert {:ok, _meta, ^content} = Swap.read(swap_path)
    end

    test "preserves binary content with null bytes", %{tmp_dir: tmp_dir} do
      opts = swap_opts(tmp_dir)
      content = <<0, 1, 2, 3, 0, 255>>
      :ok = Swap.write("/tmp/binary.dat", content, opts)
      swap_path = Swap.swap_path("/tmp/binary.dat", opts)
      assert {:ok, _meta, ^content} = Swap.read(swap_path)
    end

    test "a dirty review generation includes the last saved checkpoint", %{tmp_dir: tmp_dir} do
      path = "/tmp/review.txt"

      review = %{
        kind: :dirty,
        dirty: "dirty review",
        saved: {:crypto.hash(:sha256, "old"), "saved review"}
      }

      opts = [incarnation: 17, generation: 29, review: review] ++ swap_opts(tmp_dir)
      assert :ok = Swap.write(path, "unsaved", opts)
      swap_path = Swap.swap_path(path, opts)

      expected = Map.merge(review, %{text: nil, unreviewed: false, pending: nil})

      assert {:ok, %{path: ^path, kind: :dirty, review: ^expected, revision: {17, 29, stamp}},
              "unsaved"} =
               Swap.read(swap_path)

      assert stamp > 0

      # A truncated review tail leaves independently framed unsaved text recoverable.
      bytes = File.read!(swap_path)
      File.write!(swap_path, binary_part(bytes, 0, byte_size(bytes) - 1))
      assert {:ok, %{kind: :dirty, review: :invalid}, "unsaved"} = Swap.read(swap_path)
    end

    test "a clean review generation does not carry replacement text", %{tmp_dir: tmp_dir} do
      path = "/tmp/review.txt"
      review = %{kind: :clean, dirty: nil, saved: {:crypto.hash(:sha256, "disk"), "saved review"}}
      opts = [incarnation: 17, generation: 31, review: review] ++ swap_opts(tmp_dir)
      assert :ok = Swap.write(path, "", opts)
      swap_path = Swap.swap_path(path, opts)

      assert {:error, :invalid_review} = Swap.write(path, "must not replace disk", opts)

      expected = Map.merge(review, %{text: nil, unreviewed: false, pending: nil})

      assert {:ok, %{kind: :clean, review: ^expected, revision: {17, 31, _}}, ""} =
               Swap.read(swap_path)
    end

    test "a record written in the format before review text reads back with no text or pending checkpoint",
         %{tmp_dir: tmp_dir} do
      path = "/tmp/legacy.txt"
      saved = {:crypto.hash(:sha256, "on disk"), "saved review"}

      swap_path =
        LegacySwapRecord.write(path,
          swap_dir: tmp_dir,
          os_pid: 99_999,
          kind: :clean,
          saved: saved,
          revision: {3, 4, 5}
        )

      assert {:ok, %{kind: :clean, revision: {3, 4, 5}, review: review}, ""} =
               Swap.read(swap_path)

      assert review == %{
               kind: :clean,
               dirty: nil,
               saved: saved,
               text: nil,
               unreviewed: false,
               pending: nil
             }

      dirty_path =
        LegacySwapRecord.write("/tmp/legacy-dirty.txt",
          swap_dir: tmp_dir,
          os_pid: 99_999,
          kind: :dirty,
          content: "unsaved",
          dirty: "dirty review",
          saved: saved,
          disk_base: :crypto.hash(:sha256, "on disk")
        )

      assert {:ok, %{kind: :dirty, review: %{dirty: "dirty review", saved: ^saved, pending: nil}},
              "unsaved"} = Swap.read(dirty_path)
    end

    test "a clean record keeps the committed text, the unreviewed flag and a pending checkpoint",
         %{tmp_dir: tmp_dir} do
      path = "/tmp/review.txt"
      committed = {:crypto.hash(:sha256, "old text"), "committed review"}

      pending = %{
        saved: {:crypto.hash(:sha256, "new text"), "pending review"},
        text: "new text",
        unreviewed: true
      }

      review = %{
        kind: :clean,
        dirty: nil,
        saved: committed,
        text: "old text",
        unreviewed: true,
        pending: pending
      }

      opts = [incarnation: 17, generation: 33, review: review] ++ swap_opts(tmp_dir)
      assert :ok = Swap.write(path, "", opts)
      assert {:ok, %{kind: :clean, review: ^review}, ""} = Swap.read(Swap.swap_path(path, opts))
    end

    test "a clean record may hold only a pending checkpoint", %{tmp_dir: tmp_dir} do
      path = "/tmp/first-save.txt"

      pending = %{
        saved: {:crypto.hash(:sha256, "first"), "pending review"},
        text: nil,
        unreviewed: false
      }

      review = %{
        kind: :clean,
        dirty: nil,
        saved: nil,
        text: nil,
        unreviewed: false,
        pending: pending
      }

      opts = [incarnation: 17, generation: 34, review: review] ++ swap_opts(tmp_dir)
      assert :ok = Swap.write(path, "", opts)
      assert {:ok, %{review: ^review}, ""} = Swap.read(Swap.swap_path(path, opts))
    end

    test "a pending checkpoint for the unsaved text points at the record's content instead of a second copy",
         %{tmp_dir: tmp_dir} do
      path = "/tmp/save.txt"
      unsaved = String.duplicate("unsaved line\n", 200)

      pending = %{
        saved: {:crypto.hash(:sha256, unsaved), "pending review"},
        text: unsaved,
        unreviewed: true
      }

      review = %{
        kind: :dirty,
        dirty: "dirty review",
        saved: {:crypto.hash(:sha256, "old"), "committed review"},
        text: "old",
        unreviewed: true,
        pending: pending
      }

      opts = [incarnation: 17, generation: 35, review: review] ++ swap_opts(tmp_dir)
      assert :ok = Swap.write(path, unsaved, opts)
      swap_path = Swap.swap_path(path, opts)
      assert {:ok, %{review: ^review}, ^unsaved} = Swap.read(swap_path)
      assert File.stat!(swap_path).size < 2 * byte_size(unsaved)
    end

    test "review text is kept only while unreviewed and up to 64 MiB" do
      assert Swap.review_text("text", true) == "text"
      assert Swap.review_text("text", false) == nil
      limit = Swap.max_text_bytes()
      assert limit == 64 * 1024 * 1024
      over_limit = :binary.copy("a", limit + 1)
      at_limit = binary_part(over_limit, 0, limit)
      assert Swap.review_text(at_limit, true) == at_limit
      assert Swap.review_text(over_limit, true) == nil
    end

    test "atomic write leaves no .tmp file", %{tmp_dir: tmp_dir} do
      opts = swap_opts(tmp_dir)
      :ok = Swap.write("/tmp/atomic.ex", "content", opts)
      tmp_files = Path.wildcard(Path.join(tmp_dir, "*.tmp"))
      assert tmp_files == []
    end

    test "independent preparations use unique temporary targets", %{tmp_dir: tmp_dir} do
      opts = swap_opts(tmp_dir)
      assert {:ok, older} = Swap.prepare("/tmp/generations.ex", "older", opts)
      assert {:ok, newer} = Swap.prepare("/tmp/generations.ex", "newer", opts)

      refute older.temporary_path == newer.temporary_path
      assert older.target_path == newer.target_path

      assert :ok = Swap.discard(older)
      assert :ok = Swap.publish(newer)
      assert {:ok, _meta, "newer"} = Swap.read(newer.target_path)
    end
  end

  describe "read/1 error cases" do
    test "returns error for non-existent file" do
      assert {:error, :enoent} = Swap.read("/nonexistent/path.swap")
    end

    test "returns error for corrupt file", %{tmp_dir: tmp_dir} do
      corrupt_path = Path.join(tmp_dir, "corrupt.swap")
      File.write!(corrupt_path, "garbage data")
      assert {:error, :invalid_format} = Swap.read(corrupt_path)
    end

    test "returns error for valid magic but malformed header", %{tmp_dir: tmp_dir} do
      corrupt_path = Path.join(tmp_dir, "bad_header.swap")
      # Valid magic, but header content is garbage
      header = "bad header data"
      data = <<"MINGA_SWAP_V1\n", byte_size(header)::32-big, header::binary, "content">>
      File.write!(corrupt_path, data)
      assert {:error, :invalid_format} = Swap.read(corrupt_path)
    end
  end

  describe "delete/2" do
    test "removes the swap file", %{tmp_dir: tmp_dir} do
      opts = swap_opts(tmp_dir)
      :ok = Swap.write("/tmp/del.ex", "content", opts)
      swap_path = Swap.swap_path("/tmp/del.ex", opts)
      assert File.exists?(swap_path)

      :ok = Swap.delete("/tmp/del.ex", opts)
      refute File.exists?(swap_path)
    end

    test "is idempotent for non-existent files", %{tmp_dir: tmp_dir} do
      opts = swap_opts(tmp_dir)
      assert :ok = Swap.delete("/tmp/never_existed.ex", opts)
    end

    test "returns filesystem deletion failures", %{tmp_dir: tmp_dir} do
      opts = swap_opts(tmp_dir)
      source_path = "/tmp/delete_failure.ex"
      target = Swap.swap_path(source_path, opts)
      File.mkdir_p!(target)

      assert {:error, _reason} = Swap.delete(source_path, opts)
      assert File.dir?(target)
    end
  end

  describe "discard/1" do
    test "is idempotent when the temporary file no longer exists", %{tmp_dir: tmp_dir} do
      prepared = %Prepared{
        temporary_path: Path.join(tmp_dir, "missing.tmp"),
        target_path: Path.join(tmp_dir, "target.swap")
      }

      assert :ok = Swap.discard(prepared)
    end

    test "returns filesystem deletion failures", %{tmp_dir: tmp_dir} do
      temporary_path = Path.join(tmp_dir, "directory.tmp")
      File.mkdir_p!(temporary_path)

      prepared = %Prepared{
        temporary_path: temporary_path,
        target_path: Path.join(tmp_dir, "target.swap")
      }

      assert {:error, _reason} = Swap.discard(prepared)
      assert File.dir?(temporary_path)
    end
  end
end
