defmodule Minga.LSP.Client.OpenDocumentTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer.TextSnapshot
  alias Minga.LSP.Client.OpenDocument

  @uri "file:///tmp/open_document.ex"

  defp snapshot(sequence, version \\ nil),
    do: %TextSnapshot{
      content: "text #{sequence}",
      version: version || sequence,
      sequence: sequence
    }

  defp change(text), do: {0, 0, 0, 0, text}

  defp bound(sequence, version \\ nil),
    do: OpenDocument.open(@uri, self(), snapshot(sequence, version))

  defp other_buffer do
    pid = spawn(fn -> :ok end)
    pid
  end

  describe "open" do
    test "a bound document starts at wire version 1 with the text's revision and sequence" do
      doc = bound(4, 9)

      assert doc.version == 1
      assert doc.buffer == self()
      assert doc.buffer_revision == 9
      assert doc.buffer_sequence == 4
    end

    test "an unbound document has no revision or sequence" do
      assert %OpenDocument{version: 1, buffer: nil, buffer_revision: nil, buffer_sequence: nil} =
               OpenDocument.open(@uri)
    end
  end

  describe "full_change" do
    test "text read at a later sequence is sent at the next wire version, even at a lower revision" do
      assert {:send, doc} = OpenDocument.full_change(bound(4, 9), self(), snapshot(5, 2))

      assert doc.version == 2
      assert doc.buffer_revision == 2
      assert doc.buffer_sequence == 5
    end

    test "text at the held sequence or an earlier one is not sent" do
      for sequence <- [3, 4] do
        assert OpenDocument.full_change(bound(4), self(), snapshot(sequence)) == :ignore
      end
    end

    test "another buffer's text is not sent" do
      assert OpenDocument.full_change(bound(4), other_buffer(), snapshot(9)) == :ignore
    end

    test "an unbound document takes every change" do
      assert {:send, %OpenDocument{version: 2, buffer: nil}} =
               OpenDocument.full_change(OpenDocument.open(@uri), nil, nil)
    end
  end

  describe "incremental_change" do
    test "changes that follow the held sequence are sent and the record holds the last one" do
      changes = [{5, change("a")}, {6, change("b")}]

      assert {:send, doc, [{0, 0, 0, 0, "a"}, {0, 0, 0, 0, "b"}]} =
               OpenDocument.incremental_change(bound(4, 9), self(), changes, 3)

      assert doc.version == 2
      assert doc.buffer_sequence == 6
      assert doc.buffer_revision == 3
    end

    test "changes the server's text already contains are skipped, and only the rest are sent" do
      changes = [{3, change("old")}, {4, change("held")}, {5, change("new")}]

      assert {:send, doc, [{0, 0, 0, 0, "new"}]} =
               OpenDocument.incremental_change(bound(4), self(), changes, 5)

      assert doc.buffer_sequence == 5
    end

    test "a batch the server already holds sends nothing" do
      changes = [{3, change("old")}, {4, change("held")}]
      assert OpenDocument.incremental_change(bound(4), self(), changes, 4) == :ignore
    end

    test "a missing change between the held text and the batch is a gap" do
      assert OpenDocument.incremental_change(bound(4), self(), [{6, change("x")}], 6) == :gap
    end

    test "another buffer's changes are not sent" do
      assert OpenDocument.incremental_change(bound(4), other_buffer(), [{5, change("x")}], 5) ==
               :ignore
    end

    test "an unbound document takes every change" do
      assert {:send, %OpenDocument{version: 2}, [{0, 0, 0, 0, "x"}]} =
               OpenDocument.incremental_change(OpenDocument.open(@uri), nil, [change("x")], nil)
    end
  end

  describe "admit" do
    test "a request for the held text is admitted under the snapshot's revision" do
      assert {:held, doc} = OpenDocument.admit(bound(4, 9), self(), snapshot(4, 2))
      assert doc.version == 1
      assert doc.buffer_revision == 2
    end

    test "a request for newer text finds the server behind" do
      assert OpenDocument.admit(bound(4), self(), snapshot(5)) == :behind
    end

    test "a request for older text is stale" do
      assert OpenDocument.admit(bound(4), self(), snapshot(3)) == {:error, :stale_document}
    end

    test "a document of another buffer or of none was replaced" do
      assert OpenDocument.admit(bound(4), other_buffer(), snapshot(4)) ==
               {:error, :document_replaced}

      assert OpenDocument.admit(OpenDocument.open(@uri), self(), snapshot(4)) ==
               {:error, :document_replaced}
    end
  end

  describe "holds? and validate" do
    test "the server holds exactly the recorded sequence of its own buffer" do
      doc = bound(4)

      assert OpenDocument.holds?(doc, self(), 4)
      refute OpenDocument.holds?(doc, self(), 3)
      refute OpenDocument.holds?(doc, self(), 5)
      refute OpenDocument.holds?(doc, other_buffer(), 4)
      refute OpenDocument.holds?(OpenDocument.open(@uri), self(), 4)
    end

    test "a wire version validates only with the revision, change sequence and buffer it was sent for" do
      doc = bound(4, 9)

      assert OpenDocument.validate(doc, 1, self(), 9, 4) == :ok
      assert OpenDocument.validate(doc, 2, self(), 9, 4) == {:error, :version_mismatch}
      assert OpenDocument.validate(doc, 1, self(), 8, 4) == {:error, :version_mismatch}
      assert OpenDocument.validate(doc, 1, self(), 9, 5) == {:error, :version_mismatch}
      assert OpenDocument.validate(doc, 1, other_buffer(), 9, 4) == {:error, :version_mismatch}
    end
  end

  describe "replaying a buffer's history" do
    # A buffer's text after change S is a list of the inserted markers 1..S.
    # A client that receives full texts and overlapping batches in any order holds every marker once, in order.
    property "every change reaches the server text once, and the wire version only grows" do
      check all(deliveries <- list_of(delivery(), max_length: 30)) do
        {doc, text} =
          Enum.reduce(deliveries, {bound(0), []}, fn delivery, {doc, text} ->
            {next, next_text} = deliver(doc, text, delivery)
            assert next.version >= doc.version
            assert next.buffer_sequence >= doc.buffer_sequence
            assert next_text == Enum.to_list(1..next.buffer_sequence//1)
            {next, next_text}
          end)

        assert text == Enum.to_list(1..doc.buffer_sequence//1)
      end
    end
  end

  defp delivery do
    one_of([
      tuple({constant(:full), integer(0..20)}),
      tuple({constant(:batch), integer(0..20), integer(0..5)}),
      tuple({constant(:admit), integer(0..20)})
    ])
  end

  defp deliver(doc, _text, {:full, sequence}) do
    case OpenDocument.full_change(doc, self(), snapshot(sequence)) do
      {:send, next} -> {next, Enum.to_list(1..sequence//1)}
      :ignore -> {doc, Enum.to_list(1..doc.buffer_sequence//1)}
    end
  end

  defp deliver(doc, text, {:batch, from, count}) do
    changes =
      for sequence <- (from + 1)..(from + count)//1, do: {sequence, {0, 0, 0, 0, sequence}}

    case OpenDocument.incremental_change(doc, self(), changes, from + count) do
      {:send, next, sent} -> {next, text ++ Enum.map(sent, &elem(&1, 4))}
      :ignore -> {doc, text}
      :gap -> {doc, text}
    end
  end

  defp deliver(doc, text, {:admit, sequence}) do
    case OpenDocument.admit(doc, self(), snapshot(sequence)) do
      {:held, next} -> {next, text}
      :behind -> deliver(doc, text, {:full, sequence})
      {:error, :stale_document} -> {doc, text}
    end
  end
end
