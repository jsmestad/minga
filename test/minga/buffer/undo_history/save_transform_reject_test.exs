defmodule Minga.Buffer.UndoHistory.SaveTransformRejectTest do
  @moduledoc """
  A formatter or a save transform reformatting Minga's change records under its own source, keeps Minga's marks, and goes out with the change when it is rejected (ADR-0012 decision 11). Every history operation is replayed into the never-drop model, so the untracked removal stays consistent with it.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer.Document
  alias Minga.Buffer.Provenance
  alias Minga.Buffer.UndoHistory
  alias Minga.Buffer.UndoPatch
  alias Minga.Test.ProvenanceModel

  @step {:minga, "task-1", "call-1"}
  @t0 1_000

  describe "reject after a reformat" do
    test "a reject takes the formatter's indentation of Minga's line out with it" do
      world =
        "a\nb\n"
        |> world()
        |> minga("a\n  foo()\nb\n")
        |> reformat(:formatter, "a\n    foo()\nb\n")

      assert UndoHistory.last_undo_source(world.history) == :formatter
      assert text(reject(world)) == "a\nb\n"
      assert text(reject_session(world)) == "a\nb\n"
    end

    test "a reject takes the final newline a save added after Minga's text" do
      world =
        "a"
        |> world()
        |> minga("a\nfoo")
        |> reformat(:save_transform, "a\nfoo\n")

      assert text(reject(world)) == "a"
      assert text(reject_session(world)) == "a"
    end

    test "trimming Minga's replacement no longer refuses the reject, and the replaced text comes back" do
      world =
        "a\nold\nb\n"
        |> world()
        |> minga("a\nnew   \nb\n")
        |> reformat(:save_transform, "a\nnew\nb\n")

      assert text(reject(world)) == "a\nold\nb\n"
      assert text(reject_session(world)) == "a\nold\nb\n"
    end

    test "your typed text inside Minga's change survives, whitespace included" do
      world =
        "a\nb\n"
        |> world()
        |> minga("a\nfoo(x,y)\nb\n")
        |> edit(:user, 2, 0, "bar ")
        |> reformat(:formatter, "a\nbar foo(x, y)\nb\n")

      assert text(reject(world)) == "a\nbar b\n"
      assert text(reject_session(world)) == "a\nbar b\n"
    end

    test "your typing is never taken out, even when it is only whitespace next to Minga's text" do
      world =
        "a\nb\n"
        |> world()
        |> minga("a\nfoo\nb\n")
        |> edit(:user, 2, 0, "  ")
        |> reformat(:formatter, "a\n  foo \nb\n")

      assert UndoHistory.last_undo_source(world.history) == :formatter
      assert text(reject(world)) == "a\n  b\n"
      assert text(reject_session(world)) == "a\n  b\n"
    end

    test "the formatter's indentation of a line you typed below Minga's survives the reject" do
      world =
        "a\nb\n"
        |> world()
        |> minga("a\nfoo\nb\n")
        |> edit(:user, 6, 0, "c\n")
        |> reformat(:formatter, "a\nfoo\n  c\nb\n")

      assert text(reject(world)) == "a\n  c\nb\n"
      assert text(reject_session(world)) == "a\n  c\nb\n"
    end

    test "the formatter's indentation of a line from before Minga stays" do
      world =
        "a\nb\n"
        |> world()
        |> minga("a\nfoo\nb\n")
        |> reformat(:formatter, "a\nfoo\n  b\n")

      assert text(reject(world)) == "a\n  b\n"
    end

    test "a blank line the formatter added after Minga's lines goes out with them" do
      world =
        "a\n\nb\n"
        |> world()
        |> minga("a\n\nx\nb\n")
        |> reformat(:formatter, "a\n\nx\n\nb\n")

      assert text(reject(world)) == "a\n\nb\n"
    end

    test "a formatter that rewrote more than whitespace of Minga's replacement still refuses the reject" do
      world =
        "a\nold\nb\n"
        |> world()
        |> minga("a\nnew x\nb\n")
        |> edit(:formatter, 5, 2, "")

      {:ok, target} = UndoHistory.prepare_review(world.history, :latest)

      assert {:blocked, {:overlaps, :you}} =
               UndoHistory.reject_review(world.history, target, world.doc, <<0::128>>)
    end

    test "formatting from before Minga's change stays" do
      world =
        "a\nb\n"
        |> world()
        |> reformat(:formatter, "a\n  b\n")
        |> minga("a\n  bc\n")

      assert text(reject(world)) == "a\n  b\n"
      assert text(reject_session(world)) == "a\n  b\n"
    end

    test "the formatter's whitespace on lines Minga did not touch stays" do
      world =
        "a\nb\nc\n"
        |> world()
        |> minga("a\nb\nx\nc\n")
        |> reformat(:formatter, "  a\nb\nx\nc\n")

      assert text(reject(world)) == "  a\nb\nc\n"
    end

    test "a restored reject brings Minga's change back as Minga wrote it" do
      world =
        "a\nold\nb\n"
        |> world()
        |> minga("a\nnew   \nb\n")
        |> reformat(:save_transform, "a\nnew\nb\n")

      {:ok, target} = UndoHistory.prepare_review(world.history, :latest)

      {:ok, restore, history, [receipt]} =
        UndoHistory.reject_review(world.history, target, world.doc, <<0::128>>)

      rejected = install(world, restore, history)
      assert text(rejected) == "a\nold\nb\n"

      assert {:ok, restore, history} =
               UndoHistory.restore_review(rejected.history, receipt, rejected.doc)

      assert text(install(rejected, restore, history)) == "a\nnew\nb\n"
    end
  end

  describe "whitespace-only reformat of Minga's lines" do
    property "keeps Minga's author on every other byte, and a reject restores the text from before Minga" do
      check all(
              original <- lines(word_line(), 1..4),
              block <- lines(minga_line(), 1..3),
              at <- StreamData.integer(0..4),
              layout <- StreamData.list_of(gap(), length: 40),
              source <- StreamData.member_of([:formatter, :save_transform])
            ) do
        at = min(at, length(original))
        {before, after_} = Enum.split(original, at)
        written = Enum.join(before) <> render(block, nil) <> Enum.join(after_)
        formatted_block = render(block, layout)
        formatted = Enum.join(before) <> formatted_block <> Enum.join(after_)
        block_start = before |> Enum.join() |> byte_size()

        world =
          original
          |> Enum.join()
          |> world()
          |> minga(written)
          |> reformat(source, formatted)

        assert text(world) == formatted

        for offset <- block_start..(block_start + byte_size(formatted_block) - 1)//1,
            :binary.at(formatted, offset) not in ~c" \t\n" do
          assert author_at(world, offset) == {:minga, "task-1"}
        end

        assert text(reject(world)) == Enum.join(original)
        assert text(reject_session(world)) == Enum.join(original)
      end
    end
  end

  # Lines of words, each line ending in a newline; Minga's lines carry their own whitespace between the words.
  defp lines(line, range),
    do: StreamData.list_of(line, min_length: range.first, max_length: range.last)

  # Minga's words use other letters than the file's, so the line diff cannot place Minga's lines on the file's.
  defp word(letters), do: StreamData.string(letters, min_length: 1, max_length: 3)

  defp word_line do
    StreamData.map(
      StreamData.list_of(word(?a..?e), min_length: 1, max_length: 3),
      &(Enum.join(&1, " ") <> "\n")
    )
  end

  defp minga_line, do: StreamData.list_of(word(?f..?j), min_length: 1, max_length: 4)

  # The whitespace the formatter puts in one gap between words, or at the start or end of a line, or between lines.
  defp gap, do: StreamData.member_of(["", " ", "  ", "\t", " \t", "\n"])

  # Writes Minga's words as Minga did (no indentation, one space between words, no trailing space), or with the
  # formatter's whitespace taken from `layout` in order. A gap between words is never empty, so the words stay apart.
  defp render(block, nil), do: Enum.map_join(block, &(Enum.join(&1, " ") <> "\n"))

  defp render(block, layout) do
    {text, _layout} =
      Enum.reduce(block, {"", layout}, fn words, {text, layout} ->
        {indent, layout} = take_gap(layout, :edge)
        {line, layout} = join_words(words, layout)
        {trailing, layout} = take_gap(layout, :edge)
        {text <> indent <> line <> trailing <> "\n", layout}
      end)

    text
  end

  defp join_words([first | rest], layout) do
    Enum.reduce(rest, {first, layout}, fn word, {line, layout} ->
      {space, layout} = take_gap(layout, :between)
      {line <> space <> word, layout}
    end)
  end

  defp take_gap([], :between), do: {" ", []}
  defp take_gap([], :edge), do: {"", []}
  defp take_gap(["" | rest], :between), do: {" ", rest}
  defp take_gap(["\n" | rest], :edge), do: {"", rest}
  defp take_gap([gap | rest], _where), do: {gap, rest}

  # ── World: history, document and version, recorded as the buffer process records them ──

  defp world(text) do
    history = UndoHistory.new(Document.new(text))

    %{
      history: %{history | provenance: Provenance.start_trace(history.provenance)},
      doc: Document.new(text),
      version: 0,
      at: @t0,
      model: ProvenanceModel.new(text)
    }
  end

  defp minga(world, new_text),
    do: record(world, @step, UndoPatch.changes(world.doc, Document.new(new_text)), new_text)

  # As in the buffer, a format that changes nothing records nothing.
  defp reformat(world, source, new_text) do
    case UndoPatch.whitespace_changes(world.doc, Document.new(new_text)) do
      [] -> world
      patches -> record(world, source, patches, new_text)
    end
  end

  defp edit(world, source, start, removed_bytes, inserted) do
    removed = binary_part(text(world), start, removed_bytes)
    patch = UndoPatch.replacement(start, removed, inserted, Document.cursor(world.doc))
    {:ok, doc} = Document.splice_byte_range(world.doc, start, removed_bytes, inserted, {0, 0})
    record(world, source, [patch], Document.content(doc))
  end

  # Each recording is a separate edit: far enough apart in time never to coalesce.
  defp record(world, source, patches, new_text) do
    history =
      world.history
      |> UndoHistory.before_change(world.doc)
      |> UndoHistory.record_edit_batch(world.version, patches, source, world.at)
      |> UndoHistory.before_change(nil)

    shadow(%{
      world
      | history: history,
        doc: Document.new(new_text),
        version: world.version + 1,
        at: world.at + 10 * UndoHistory.coalesce_ms()
    })
  end

  defp reject(world) do
    {:ok, target} = UndoHistory.prepare_review(world.history, :latest)

    {:ok, restore, history, [_receipt]} =
      UndoHistory.reject_review(world.history, target, world.doc, <<0::128>>)

    install(world, restore, history)
  end

  defp reject_session(world) do
    {:ok, restore, history, _summary} =
      UndoHistory.undo_agent_session(world.history, world.version, world.doc)

    install(world, restore, history)
  end

  defp install(world, restore, history) do
    version = if restore.version == :advance, do: world.version + 1, else: restore.version
    shadow(%{world | history: history, doc: restore.document, version: version})
  end

  # Replays every provenance operation into the model, which never forgets a byte, and checks it agrees with the text.
  defp shadow(world) do
    {operations, provenance} = Provenance.take_trace(world.history.provenance)
    model = ProvenanceModel.replay(world.model, operations)
    assert ProvenanceModel.text(model) == text(world)
    %{world | history: %{world.history | provenance: provenance}, model: model}
  end

  defp text(world), do: Document.content(world.doc)

  defp author_at(world, offset),
    do: world.history |> UndoHistory.provenance() |> Provenance.author_at(offset)
end
