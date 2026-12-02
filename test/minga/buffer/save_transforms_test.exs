defmodule Minga.Buffer.SaveTransformsTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Process, as: BufferProcess

  @moduletag :tmp_dir

  @minga EditSource.minga("task-1", "call-1")
  @task {:minga, "task-1"}

  test "trim-only save preserves loaded CRLF bytes and blank lines", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "trim-crlf.txt")
    File.write!(path, "α  \r\n  \r\n你好\t\r\n")
    buffer = start_file_buffer(path)

    assert :ok =
             BufferProcess.save_if_version(buffer, BufferProcess.version(buffer),
               trim_trailing_whitespace: true
             )

    assert File.read!(path) == "α\r\n\r\n你好\r\n"
  end

  test "final-newline-only saves choose CRLF, LF, mixed-file last separator, or default LF", %{
    tmp_dir: tmp_dir
  } do
    cases = [
      {"crlf.txt", "alpha\r\nbeta", "alpha\r\nbeta\r\n"},
      {"lf.txt", "alpha\nbeta", "alpha\nbeta\n"},
      {"mixed.txt", "alpha\nbeta\r\ngamma", "alpha\nbeta\r\ngamma\r\n"},
      {"no-separator.txt", "alpha", "alpha\n"},
      {"existing-crlf.txt", "alpha\r\n", "alpha\r\n"},
      {"existing-lf.txt", "alpha\n", "alpha\n"},
      {"empty.txt", "", ""}
    ]

    for {name, input, expected} <- cases do
      path = Path.join(tmp_dir, name)
      File.write!(path, input)
      buffer = start_file_buffer(path)

      assert :ok =
               BufferProcess.save_if_version(buffer, BufferProcess.version(buffer),
                 insert_final_newline: true
               )

      assert File.read!(path) == expected
    end
  end

  test "combined transforms preserve mixed separators across repeated saves", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "mixed-repeat.txt")
    File.write!(path, "first  \r\nsecond\t\nthird  ")
    buffer = start_file_buffer(path)
    options = [trim_trailing_whitespace: true, insert_final_newline: true]

    assert :ok = BufferProcess.save_if_version(buffer, BufferProcess.version(buffer), options)
    expected = "first\r\nsecond\nthird\n"
    assert File.read!(path) == expected

    assert :ok = BufferProcess.save_if_version(buffer, BufferProcess.version(buffer), options)
    assert File.read!(path) == expected
  end

  test "disabled save transforms retain the loaded file bytes", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "disabled.txt")
    content = "α  \r\n\t\n你好\r\n"
    File.write!(path, content)
    buffer = start_file_buffer(path)

    assert :ok = BufferProcess.save_if_version(buffer, BufferProcess.version(buffer), [])
    assert File.read!(path) == content
  end

  describe "on lines Minga wrote" do
    test "a trim records under its own source, keeps Minga's mark, and a reject restores the file's text",
         %{
           tmp_dir: tmp_dir
         } do
      buffer = start_file_buffer(write(tmp_dir, "a\nold\nb\n"))
      minga_write(buffer, "a\nnew(x)   \nb\n")

      save(buffer, trim_trailing_whitespace: true)

      assert BufferProcess.content(buffer) == "a\nnew(x)\nb\n"
      assert BufferProcess.last_undo_source(buffer) == :save_transform
      assert_minga_words(buffer, 1)

      reject(buffer)
      assert BufferProcess.content(buffer) == "a\nold\nb\n"
    end

    test "a reject takes out the final newline a save added after Minga's text", %{
      tmp_dir: tmp_dir
    } do
      buffer = start_file_buffer(write(tmp_dir, "a"))
      minga_write(buffer, "a\nfoo")

      save(buffer, insert_final_newline: true)
      assert BufferProcess.content(buffer) == "a\nfoo\n"

      reject(buffer)
      assert BufferProcess.content(buffer) == "a"
    end

    test "a formatter's reindent keeps Minga's mark on every word, and both rejects restore the file's text",
         %{
           tmp_dir: tmp_dir
         } do
      for reject <- [&reject/1, &reject_session/1] do
        buffer = start_file_buffer(write(tmp_dir, "a\nb\n"))
        minga_write(buffer, "a\nif x do\ny(1,2)\nend\nb\n")
        format(buffer, "a\nif x do\n  y(1, 2)\nend\nb\n")

        assert BufferProcess.last_undo_source(buffer) == :formatter
        assert_minga_words(buffer, 2)

        reject.(buffer)
        assert BufferProcess.content(buffer) == "a\nb\n"
      end
    end

    test "your typing inside Minga's change survives the reject, the formatter's whitespace does not",
         %{
           tmp_dir: tmp_dir
         } do
      buffer = start_file_buffer(write(tmp_dir, "a\nb\n"))
      minga_write(buffer, "a\nfoo(x,y)\nb\n")

      assert {:ok, _version} =
               BufferProcess.replace_byte_range_if_version(
                 buffer,
                 BufferProcess.version(buffer),
                 {1, 0},
                 0,
                 "bar ",
                 EditSource.user()
               )

      format(buffer, "a\nbar foo(x, y)\nb\n")
      reject(buffer)

      assert BufferProcess.content(buffer) == "a\nbar b\n"
    end
  end

  # Every byte of the line that is not whitespace is still Minga's.
  defp assert_minga_words(buffer, line) do
    text = buffer |> BufferProcess.content() |> String.split("\n") |> Enum.at(line)

    for column <- 0..(byte_size(text) - 1)//1, :binary.at(text, column) not in ~c" \t" do
      assert BufferProcess.author_at(buffer, {line, column}) == @task
    end
  end

  defp write(tmp_dir, content) do
    path = Path.join(tmp_dir, "minga-#{System.unique_integer([:positive])}.txt")
    File.write!(path, content)
    path
  end

  defp minga_write(buffer, content) do
    assert {:ok, _version} =
             BufferProcess.replace_content_if_version(
               buffer,
               BufferProcess.version(buffer),
               content,
               @minga
             )

    assert :ok = BufferProcess.save(buffer)
  end

  defp save(buffer, transforms),
    do:
      assert(
        :ok = BufferProcess.save_if_version(buffer, BufferProcess.version(buffer), transforms)
      )

  defp format(buffer, content) do
    assert {:ok, _version} =
             BufferProcess.replace_content_if_version(
               buffer,
               BufferProcess.version(buffer),
               content,
               :formatter
             )
  end

  # `SPC a d` on the latest change.
  defp reject(buffer) do
    assert {:ok, target, @task, _count} = Minga.Buffer.prepare_review(buffer, :latest)
    assert {:ok, [_receipt]} = Minga.Buffer.decide_review(buffer, target, :reject)
  end

  # `SPC a u`.
  defp reject_session(buffer),
    do: assert({:ok, _reverted} = BufferProcess.undo_agent_session(buffer))

  @spec start_file_buffer(String.t()) :: pid()
  defp start_file_buffer(path) do
    start_supervised!({BufferProcess, file_path: path}, id: {BufferProcess, make_ref()})
  end
end
