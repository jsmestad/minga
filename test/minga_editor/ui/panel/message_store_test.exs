defmodule MingaEditor.UI.Panel.MessageStoreTest do
  use ExUnit.Case, async: true

  alias MingaEditor.UI.Panel.MessageStore

  describe "new/0" do
    test "assigns a producer stream instance for restart-safe frontend identity" do
      first = MessageStore.new()
      second = MessageStore.new()

      assert first.stream_instance > 0
      assert second.stream_instance > first.stream_instance
    end
  end

  test "appends wire-safe rows by identity and stores private sources separately" do
    time = ~U[2026-11-30 00:01:12Z]
    source = "/private/project/folder/file.ex"

    store =
      %MessageStore{}
      |> MessageStore.append("Opened: #{source}")
      |> MessageStore.append("Saved: file.ex", :warning, :lsp, source, time)

    assert store.stream_instance > 0
    assert store.next_id == 3
    assert MessageStore.first_retained_id(store) == 1

    assert {:value, %{id: 1, level: 1, text: "Opened: " <> _, has_source: false}} =
             MessageStore.row(store, 1)

    assert MessageStore.source(store, 1) == nil

    assert MessageStore.row(store, 2) ==
             {:value,
              %{
                id: 2,
                level: 2,
                subsystem: 1,
                text: "Saved: file.ex",
                ts_secs: 72,
                has_source: true
              }}

    assert MessageStore.source(store, 2) == source
  end

  test "limits long Unicode rows at a codepoint boundary without retaining the input binary" do
    input = String.duplicate("💾", 25_000)
    store = MessageStore.append(MessageStore.new(), input)
    assert {:value, %{text: text}} = MessageStore.row(store, 1)
    assert text == String.duplicate("💾", 2047) <> "…"
    assert byte_size(text) == 8191
    assert :binary.referenced_byte_size(text) == byte_size(text)
  end

  test "detaches a short row from its oversized backing binary and repairs invalid UTF-8" do
    input = String.duplicate("é", 50_000)
    short = binary_part(input, 0, 128)
    assert :binary.referenced_byte_size(short) > 8_192

    store =
      MessageStore.new()
      |> MessageStore.append(short)
      |> MessageStore.append(:binary.copy(<<"a", 255>>, 4_096))

    assert {:value, %{text: text}} = MessageStore.row(store, 1)
    assert text == short
    assert :binary.referenced_byte_size(text) == byte_size(text)

    assert {:value, %{text: repaired}} = MessageStore.row(store, 2)
    assert String.valid?(repaired)
    assert byte_size(repaired) <= 8_192
    assert String.ends_with?(repaired, "…")
  end

  test "prunes both row and private source at the 1,000-row cap" do
    initial =
      MessageStore.new()
      |> MessageStore.append("one", :info, :editor, "/private/project/one")

    store =
      Enum.reduce(2..1001, initial, fn i, acc -> MessageStore.append(acc, "Entry #{i}") end)

    assert MessageStore.first_retained_id(store) == 2
    assert MessageStore.row(store, 1) == :none
    assert MessageStore.source(store, 1) == nil
    assert {:value, %{id: 1001}} = MessageStore.row(store, 1001)
    assert :gb_trees.size(store.rows) == 1000
  end

  describe "parse_prefix/1" do
    test "parses ZIG prefixes" do
      assert {:error, :zig, "crash"} = MessageStore.parse_prefix("[ZIG/err] crash")
      assert {:warning, :zig, "slow"} = MessageStore.parse_prefix("[ZIG/warn] slow")
      assert {:info, :zig, "ok"} = MessageStore.parse_prefix("[ZIG/info] ok")
      assert {:debug, :zig, "trace"} = MessageStore.parse_prefix("[ZIG/debug] trace")
    end

    test "parses GUI prefixes" do
      assert {:error, :gui, "fail"} = MessageStore.parse_prefix("[GUI/err] fail")
      assert {:info, :gui, "ready"} = MessageStore.parse_prefix("[GUI/info] ready")
    end

    test "parses PARSER prefixes" do
      assert {:error, :parser, "bad"} = MessageStore.parse_prefix("[PARSER/err] bad")
      assert {:warning, :parser, "hmm"} = MessageStore.parse_prefix("[PARSER/warn] hmm")
    end

    test "parses LSP prefix" do
      assert {:info, :lsp, "connected"} = MessageStore.parse_prefix("[LSP] connected")
    end

    test "parses render prefix" do
      assert {:debug, :render, "[render:content] 24µs"} =
               MessageStore.parse_prefix("[render:content] 24µs")
    end

    test "defaults to info/editor" do
      assert {:info, :editor, "Editor started"} = MessageStore.parse_prefix("Editor started")
    end
  end

  describe "encoding helpers" do
    test "level_byte/1" do
      assert MessageStore.level_byte(:debug) == 0
      assert MessageStore.level_byte(:info) == 1
      assert MessageStore.level_byte(:warning) == 2
      assert MessageStore.level_byte(:error) == 3
    end

    test "subsystem_byte/1" do
      assert MessageStore.subsystem_byte(:editor) == 0
      assert MessageStore.subsystem_byte(:lsp) == 1
      assert MessageStore.subsystem_byte(:parser) == 2
      assert MessageStore.subsystem_byte(:git) == 3
      assert MessageStore.subsystem_byte(:render) == 4
      assert MessageStore.subsystem_byte(:agent) == 5
      assert MessageStore.subsystem_byte(:zig) == 6
      assert MessageStore.subsystem_byte(:gui) == 7
    end
  end
end
