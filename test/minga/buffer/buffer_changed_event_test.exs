defmodule Minga.Buffer.BufferChangedEventTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.EditSource

  @minga EditSource.minga("task-1", "call-1")
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Core.Decorations
  alias Minga.Core.Face
  alias Minga.Events
  alias Minga.Events.BufferChangedEvent

  setup do
    Events.subscribe(:buffer_changed)
    :ok
  end

  describe "a content replacement tells subscribers what changed (#4475)" do
    # Each replacement knows the text before and after it, so it publishes the changed region as an edit, with the
    # next sequence, and no subscriber starts over. Opening another file has no old text to describe from.
    defp replacements(path, other) do
      [
        replace_generated_content: &BufferProcess.replace_generated_content(&1, &2),
        replace_content_with_decorations:
          &BufferProcess.replace_content_with_decorations(&1, &2, fn decorations ->
            decorations
          end),
        accept_saved_content: &BufferProcess.accept_saved_content(&1, &2),
        reload: fn buf, text ->
          File.write!(path, text)
          BufferProcess.reload(buf)
        end,
        open: fn buf, text ->
          File.write!(other, text)
          BufferProcess.open(buf, other)
        end
      ]
    end

    defp start_edited(path, name) do
      File.write!(path, "one\ntwo\nthree")

      buf =
        start_supervised!({BufferProcess, file_path: path, content: File.read!(path)}, id: name)

      BufferProcess.move_to(buf, {2, 5})
      BufferProcess.insert_char(buf, "!")

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{buffer: ^buf, sequence: 1}}

      buf
    end

    @tag :tmp_dir
    test "a changed line is one edit at the next sequence; opening another file is an unknown change",
         %{
           tmp_dir: dir
         } do
      path = Path.join(dir, "a.txt")

      for {name, replace} <- replacements(path, Path.join(dir, "b.txt")) do
        buf = start_edited(path, name)
        :ok = replace.(buf, "one\nTWO\nthree!")
        {version, sequence} = BufferProcess.sync_revision(buf)
        assert sequence == 2, "#{name} did not advance the change sequence by one"

        expected_delta =
          if name == :open,
            do: nil,
            else: %EditDelta{
              start_byte: 4,
              old_end_byte: 7,
              new_end_byte: 7,
              start_position: {1, 0},
              old_end_position: {1, 3},
              new_end_position: {1, 3},
              inserted_text: "TWO"
            }

        assert_receive {:minga_event, :buffer_changed,
                        %BufferChangedEvent{
                          buffer: ^buf,
                          delta: ^expected_delta,
                          source: :unknown,
                          version: ^version,
                          sequence: ^sequence
                        }},
                       1_000,
                       "#{name} did not publish its change"

        refute_receive {:minga_event, :buffer_changed, %BufferChangedEvent{buffer: ^buf}}, 50
      end
    end

    @tag :tmp_dir
    test "the parser's next snapshot after a replacement is the edit, not the whole text", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "a.txt")

      for {name, replace} <- replacements(path, Path.join(dir, "b.txt")), name != :open do
        buf = start_edited(path, name)
        :ok = replace.(buf, "one\nTWO\nthree!")
        token = make_ref()
        :ok = BufferProcess.request_sync_snapshot(buf, 1, self(), token)

        assert_receive {:buffer_sync_snapshot,
                        %Minga.Buffer.SyncSnapshot{
                          token: ^token,
                          sequence: 2,
                          changes: {:edits, [%EditDelta{inserted_text: "TWO"}]}
                        }},
                       1_000,
                       "#{name} made the parser read the whole text"
      end
    end

    @tag :tmp_dir
    test "identical text is one empty edit, because the replacement moves the version", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "a.txt")

      for {name, replace} <- replacements(path, Path.join(dir, "b.txt")), name != :open do
        buf = start_edited(path, name)
        :ok = replace.(buf, "one\ntwo\nthree!")

        assert_receive {:minga_event, :buffer_changed,
                        %BufferChangedEvent{
                          buffer: ^buf,
                          delta: %EditDelta{
                            start_position: {0, 0},
                            inserted_text: "",
                            old_end_byte: 0
                          },
                          sequence: 2
                        }},
                       1_000,
                       "#{name} did not publish an empty edit"
      end
    end

    @tag :tmp_dir
    test "a change too large to describe is an unknown change", %{tmp_dir: dir} do
      path = Path.join(dir, "a.txt")
      large = String.duplicate("😀", 65_537)

      for {name, replace} <- replacements(path, Path.join(dir, "b.txt")), name != :open do
        buf = start_edited(path, name)
        :ok = replace.(buf, large)

        assert_receive {:minga_event, :buffer_changed,
                        %BufferChangedEvent{
                          buffer: ^buf,
                          delta: nil,
                          source: :unknown,
                          sequence: 2
                        }},
                       1_000,
                       "#{name} did not publish an unknown change"
      end
    end
  end

  describe "insert_char broadcasts delta and source" do
    test "event carries insertion delta with :user source" do
      buf = start_supervised!({BufferProcess, content: "hello"})
      BufferProcess.move_to(buf, {0, 5})
      BufferProcess.insert_char(buf, "!")

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{
                        buffer: ^buf,
                        source: :user,
                        delta: %EditDelta{inserted_text: "!"},
                        sequence: 1
                      }}
    end
  end

  describe "insert_text broadcasts delta and source" do
    test "event carries insertion delta" do
      buf = start_supervised!({BufferProcess, content: ""})
      BufferProcess.insert_text(buf, "world")

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{
                        buffer: ^buf,
                        source: :user,
                        delta: %EditDelta{inserted_text: "world"}
                      }}
    end
  end

  describe "ordinary operation receipts" do
    test "BOF backspace and EOF forward delete leave no edit receipt" do
      buf = start_supervised!({BufferProcess, content: "hello"})
      version = BufferProcess.version(buf)

      boundaries = [
        {{0, 0}, &BufferProcess.delete_before/1},
        {{0, 5}, &BufferProcess.delete_at/1}
      ]

      for {cursor, delete} <- boundaries do
        assert :ok = BufferProcess.move_to(buf, cursor)
        assert :ok = delete.(buf)
        assert BufferProcess.content_and_cursor(buf) == {"hello", cursor}
        refute BufferProcess.dirty?(buf)
        assert BufferProcess.version(buf) == version
        assert BufferProcess.last_undo_source(buf) == nil
        assert {:ok, []} = BufferProcess.consume_edit_deltas(buf, :lsp)
        refute_received {:minga_event, :buffer_changed, %BufferChangedEvent{buffer: ^buf}}
      end
    end

    test "an empty insert records a zero-width edit without moving the cursor" do
      buf = start_supervised!({BufferProcess, content: "hello"})
      assert :ok = BufferProcess.move_to(buf, {0, 2})
      version = BufferProcess.version(buf) + 1
      delta = EditDelta.insertion(2, {0, 2}, "", {0, 2})

      assert :ok = BufferProcess.insert_text(buf, "")
      assert BufferProcess.content_and_cursor(buf) == {"hello", {0, 2}}
      assert BufferProcess.dirty?(buf)
      assert BufferProcess.version(buf) == version
      assert BufferProcess.last_undo_source(buf) == :user

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{
                        buffer: ^buf,
                        source: :user,
                        version: ^version,
                        delta: ^delta
                      }}

      assert {:ok, [^delta]} = BufferProcess.consume_edit_deltas(buf, :lsp)
    end

    test "clearing an empty line records the cursor move but not another clear in place" do
      buf = start_supervised!({BufferProcess, content: "a\n\nb"})
      assert BufferProcess.cursor(buf) == {0, 0}
      version = BufferProcess.version(buf) + 1
      delta = EditDelta.deletion(2, 2, {1, 0}, {1, 0})

      assert {:ok, ""} = BufferProcess.clear_line(buf, 1)
      assert BufferProcess.content_and_cursor(buf) == {"a\n\nb", {1, 0}}
      assert BufferProcess.dirty?(buf)
      assert BufferProcess.version(buf) == version
      assert BufferProcess.last_undo_source(buf) == :user

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{
                        buffer: ^buf,
                        source: :user,
                        version: ^version,
                        delta: ^delta
                      }}

      assert {:ok, [^delta]} = BufferProcess.consume_edit_deltas(buf, :lsp)

      assert {:ok, ""} = BufferProcess.clear_line(buf, 1)
      assert BufferProcess.content_and_cursor(buf) == {"a\n\nb", {1, 0}}
      assert BufferProcess.dirty?(buf)
      assert BufferProcess.version(buf) == version
      assert BufferProcess.last_undo_source(buf) == :user
      assert {:ok, []} = BufferProcess.consume_edit_deltas(buf, :lsp)
      refute_received {:minga_event, :buffer_changed, %BufferChangedEvent{buffer: ^buf}}
    end
  end

  describe "apply_edit broadcasts delta with source" do
    test "default source is :user" do
      buf = start_supervised!({BufferProcess, content: "hello world"})
      BufferProcess.apply_edit(buf, 0, 0, 0, 5, "goodbye")

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{
                        buffer: ^buf,
                        source: :user,
                        delta: %EditDelta{inserted_text: "goodbye"}
                      }}
    end

    test "events preserve the caller's source while undo records its attribution" do
      sources = [
        {EditSource.user(), :user},
        # An agent edit is not yours, so it never enters your undo stack.
        {EditSource.agent(self(), "edit-1"), nil},
        {EditSource.lsp(:elixir_ls), :lsp},
        {EditSource.formatter(), :formatter},
        {EditSource.save_transform(), :save_transform},
        {EditSource.unknown(), :user}
      ]

      for {source, undo_source} <- sources do
        buf = start_supervised!({BufferProcess, content: "hello world"}, id: source)
        assert :ok = BufferProcess.apply_edit(buf, 0, 0, 0, 4, "goodbye", source)
        assert BufferProcess.content(buf) == "goodbye world"
        assert BufferProcess.last_undo_source(buf) == undo_source

        assert_receive {:minga_event, :buffer_changed,
                        %BufferChangedEvent{
                          buffer: ^buf,
                          source: ^source,
                          delta: %EditDelta{inserted_text: "goodbye"} = delta
                        }}

        assert {:ok, [^delta]} = BufferProcess.consume_edit_deltas(buf, :lsp)
      end
    end

    test "replacing text with the same bytes still records an edit" do
      buf = start_supervised!({BufferProcess, content: "abc"})
      version = BufferProcess.version(buf) + 1

      assert :ok = BufferProcess.apply_edit(buf, 0, 0, 0, 0, "a")
      assert BufferProcess.content_and_cursor(buf) == {"abc", {0, 1}}
      assert BufferProcess.dirty?(buf)
      assert BufferProcess.version(buf) == version
      assert BufferProcess.last_undo_source(buf) == :user

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{
                        buffer: ^buf,
                        version: ^version,
                        delta:
                          %EditDelta{start_byte: 0, old_end_byte: 1, inserted_text: "a"} = delta
                      }}

      assert {:ok, [^delta]} = BufferProcess.consume_edit_deltas(buf, :lsp)
    end
  end

  describe "apply_edits broadcasts the edits it makes" do
    test "a batch in two separate places is two edits, the later place first, with its source" do
      buf = start_supervised!({BufferProcess, content: "aaa\nbbb\nccc\nddd"})
      # An edit's end position is the last character it replaces.
      edits = [{{0, 0}, {0, 2}, "AAA"}, {{3, 0}, {3, 2}, "DDD"}]
      BufferProcess.apply_edits(buf, edits, EditSource.lsp(:elixir_ls))
      assert BufferProcess.content(buf) == "AAA\nbbb\nccc\nDDD"

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{
                        buffer: ^buf,
                        source: {:lsp, :elixir_ls},
                        delta: %EditDelta{start_position: {3, 0}, inserted_text: "DDD"},
                        sequence: 1
                      }}

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{
                        buffer: ^buf,
                        source: {:lsp, :elixir_ls},
                        delta: %EditDelta{start_position: {0, 0}, inserted_text: "AAA\n"},
                        sequence: 2
                      }}
    end

    test "a batch that changes line counts, and its undo, leave decorations on the text they were on" do
      content = Enum.map_join(0..9, "\n", &"foo #{&1}")
      buf = start_supervised!({BufferProcess, content: content})
      add_notes(buf, 2..7)

      assert :ok =
               BufferProcess.apply_edits(
                 buf,
                 [{{0, 0}, {0, 0}, "new\n"}, {{9, 0}, {9, 5}, "x\ny"}],
                 :user
               )

      # One line was added above the notes, so each moved down by one.
      assert noted_lines(buf) == [3, 4, 5, 6, 7, 8]

      BufferProcess.undo(buf)
      assert BufferProcess.content(buf) == content
      assert noted_lines(buf) == [2, 3, 4, 5, 6, 7]
    end

    test "a batch in more places than can be described resets its consumers once" do
      content = Enum.map_join(0..199, "\n", &"foo #{&1}")
      buf = start_supervised!({BufferProcess, content: content})
      edits = for line <- 0..199//2, do: {{line, 0}, {line, 3}, "bar"}
      assert :ok = BufferProcess.apply_edits(buf, edits, :user)

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{buffer: ^buf, delta: nil, sequence: 1}}

      # Other tests' buffers publish on the same registry, so only this buffer's events count.
      assert :reset_required = BufferProcess.consume_edit_deltas(buf, :lsp)
      refute_received {:minga_event, :buffer_changed, %BufferChangedEvent{buffer: ^buf}}
    end
  end

  describe "delete_before broadcasts delta" do
    test "backspace sends deletion delta" do
      buf = start_supervised!({BufferProcess, content: "ab"})
      BufferProcess.move_to(buf, {0, 2})
      BufferProcess.delete_before(buf)

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{
                        buffer: ^buf,
                        source: :user,
                        delta: %EditDelta{inserted_text: ""}
                      }}
    end
  end

  describe "clear_line broadcasts delta" do
    test "clear_line sends a deletion delta, records it for consumers, and adjusts decorations" do
      buf = start_supervised!({BufferProcess, content: "one\ntwo\nthree"})

      _id =
        BufferProcess.add_virtual_text(buf, {1, 3},
          segments: [{" note", Face.new(fg: 0xFF0000)}],
          placement: :inline
        )

      assert {:ok, "two"} = BufferProcess.clear_line(buf, 1)

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{
                        buffer: ^buf,
                        source: :user,
                        delta: %EditDelta{inserted_text: ""} = delta
                      }}

      assert delta.start_byte == 4
      assert delta.old_end_byte == 7
      assert delta.new_end_byte == 4
      assert delta.start_position == {1, 0}
      assert delta.old_end_position == {1, 3}
      assert delta.new_end_position == {1, 0}
      assert {:ok, [^delta]} = BufferProcess.consume_edit_deltas(buf, :lsp)

      assert [virtual_text] =
               buf
               |> BufferProcess.decorations()
               |> Decorations.virtual_texts_for_line(1)

      assert virtual_text.anchor == {1, 0}
    end
  end

  describe "undo and redo broadcast the edit they make" do
    test "undo of an insertion publishes its removal, and redo publishes the insertion again" do
      buf = start_supervised!({BufferProcess, content: "one\ntwo\nthree"})
      BufferProcess.move_to(buf, {1, 3})
      BufferProcess.insert_text(buf, "\nnew")

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{buffer: ^buf, delta: %EditDelta{}}}

      BufferProcess.break_undo_coalescing(buf)

      BufferProcess.undo(buf)

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{
                        buffer: ^buf,
                        delta: %EditDelta{} = removal,
                        sequence: 2
                      }}

      # The same change as the insertion undone, described from the text: "new\n" leaves line 2.
      assert removal.start_position == {2, 0}
      assert removal.old_end_position == {3, 0}
      assert removal.new_end_position == {2, 0}
      assert removal.inserted_text == ""
      assert {removal.start_byte, removal.old_end_byte, removal.new_end_byte} == {8, 12, 8}

      BufferProcess.redo(buf)

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{
                        buffer: ^buf,
                        delta: %EditDelta{} = insertion,
                        sequence: 3
                      }}

      assert insertion.start_position == {2, 0}
      assert insertion.old_end_position == {2, 0}
      assert insertion.new_end_position == {3, 0}
      assert insertion.inserted_text == "new\n"
    end

    test "a consumer that read the edit follows the undo without a reset" do
      buf = start_supervised!({BufferProcess, content: "hello"})
      BufferProcess.move_to(buf, {0, 5})
      BufferProcess.insert_char(buf, "!")
      assert {:ok, [_insertion]} = BufferProcess.consume_edit_deltas(buf, :lsp)
      BufferProcess.break_undo_coalescing(buf)

      BufferProcess.undo(buf)

      assert {:ok, [%EditDelta{inserted_text: "", start_byte: 5, old_end_byte: 6}]} =
               BufferProcess.consume_edit_deltas(buf, :lsp)
    end

    test "undo moves a decoration below the restored text, as the edit it undoes moved it" do
      buf = start_supervised!({BufferProcess, content: "one\ntwo\nthree"})

      BufferProcess.batch_decorations(buf, fn decorations ->
        {_id, decorations} =
          Decorations.add_virtual_text(decorations, {2, 0},
            segments: [{"note", Minga.Core.Face.new()}],
            placement: :eol
          )

        decorations
      end)

      BufferProcess.move_to(buf, {0, 3})
      BufferProcess.insert_text(buf, "\nnew")
      BufferProcess.break_undo_coalescing(buf)
      assert [_] = buf |> BufferProcess.decorations() |> Decorations.virtual_texts_for_line(3)

      BufferProcess.undo(buf)

      assert [_] = buf |> BufferProcess.decorations() |> Decorations.virtual_texts_for_line(2)
    end

    test "undo of an edit in two places leaves decorations between them on their lines" do
      content = Enum.map_join(0..9, "\n", &"foo #{&1}")
      buf = start_supervised!({BufferProcess, content: content})
      add_notes(buf, 2..7)

      assert :ok =
               BufferProcess.apply_edits(
                 buf,
                 [{{0, 0}, {0, 3}, "bar"}, {{9, 0}, {9, 3}, "bar"}],
                 :user
               )

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{buffer: ^buf, sequence: 1}}

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{buffer: ^buf, sequence: 2}}

      BufferProcess.undo(buf)
      assert BufferProcess.content(buf) == content
      assert noted_lines(buf) == [2, 3, 4, 5, 6, 7]

      # The undo is two edits, the later place first, each under its own sequence.
      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{delta: %EditDelta{start_position: {9, 0}}, sequence: 3}}

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{delta: %EditDelta{start_position: {0, 0}}, sequence: 4}}

      BufferProcess.redo(buf)
      assert noted_lines(buf) == [2, 3, 4, 5, 6, 7]
    end

    test "the conflict index after an undo is the one a fresh read of the text gives" do
      conflict = "<<<<<<< ours\nmine\n=======\ntheirs\n>>>>>>> theirs\n"
      buf = start_supervised!({BufferProcess, content: "top\n" <> conflict <> "end"})
      before = BufferProcess.conflicts(buf)
      assert [_one] = before

      BufferProcess.move_to(buf, {0, 0})
      BufferProcess.insert_text(buf, "a\nb\n")
      BufferProcess.break_undo_coalescing(buf)
      refute BufferProcess.conflicts(buf) == before

      BufferProcess.undo(buf)
      assert BufferProcess.conflicts(buf) == before

      BufferProcess.redo(buf)

      assert BufferProcess.conflicts(buf) ==
               start_supervised!({BufferProcess, content: "a\nb\ntop\n" <> conflict <> "end"},
                 id: :fresh
               )
               |> BufferProcess.conflicts()
    end

    property "a consumer that applies every published edit holds the buffer's text after any edits, undos and redos" do
      step =
        StreamData.one_of([
          StreamData.tuple(
            {StreamData.constant(:insert), StreamData.integer(0..40),
             StreamData.string([?a, ?\n, 0xE9, 0x1F600], min_length: 1, max_length: 4)}
          ),
          StreamData.tuple(
            {StreamData.constant(:delete), StreamData.integer(0..40), StreamData.integer(1..3)}
          ),
          StreamData.constant(:undo),
          StreamData.constant(:redo)
        ])

      check all(steps <- StreamData.list_of(step, max_length: 25), max_runs: 60) do
        {:ok, buf} = BufferProcess.start_link(content: "one\ntwo\n")

        final =
          Enum.reduce(steps, "one\ntwo\n", fn step, shadow ->
            apply_step(buf, step)

            shadow =
              case BufferProcess.consume_edit_deltas(buf, :shadow) do
                {:ok, deltas} -> Enum.reduce(deltas, shadow, &apply_delta/2)
                :reset_required -> BufferProcess.content(buf)
              end

            assert shadow == BufferProcess.content(buf)
            shadow
          end)

        assert final == BufferProcess.content(buf)
        GenServer.stop(buf)
      end
    end

    test "an undo too large to describe resets its consumers" do
      big = String.duplicate("x", 300_000)
      buf = start_supervised!({BufferProcess, content: "start"})
      BufferProcess.move_to(buf, {0, 5})
      BufferProcess.insert_text(buf, big)

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{buffer: ^buf, delta: %EditDelta{}}}

      BufferProcess.break_undo_coalescing(buf)

      BufferProcess.undo(buf)

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{buffer: ^buf, delta: nil}}

      assert :reset_required = BufferProcess.consume_edit_deltas(buf, :lsp)
    end

    test "an oversized whole-line undo preserves a cursor without publishing the restored text" do
      earlier = String.duplicate("x", 262_144) <> "\n"
      buf = start_supervised!({BufferProcess, content: earlier <> "anchor distinct"})
      :ok = BufferProcess.delete_lines(buf, 0, 0)

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{buffer: ^buf, delta: %EditDelta{}}}

      :ok = BufferProcess.move_to(buf, {0, 7})
      checkpoint = BufferProcess.cursor_checkpoint(buf)
      :ok = BufferProcess.undo(buf)

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{buffer: ^buf, delta: nil}}

      assert :reset_required = BufferProcess.consume_edit_deltas(buf, :lsp)

      :ok = BufferProcess.restore_cursor(buf, checkpoint)
      assert {line, 7} = BufferProcess.cursor(buf)
      assert BufferProcess.lines(buf, line, 1) == ["anchor distinct"]
    end
  end

  describe "replace_content broadcasts the edits it makes, with its source" do
    test "a replacement is published as the edit between the two texts" do
      buf = start_supervised!({BufferProcess, content: "one\ntwo\nthree"})
      BufferProcess.replace_content(buf, "one\nTWO\nthree", :lsp)

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{
                        buffer: ^buf,
                        source: {:lsp, :unknown},
                        delta: %EditDelta{start_position: {1, 0}, inserted_text: "TWO"},
                        sequence: 1
                      }}
    end

    test "a consumer follows a replacement without a reset, and decorations are still cleared" do
      buf = start_supervised!({BufferProcess, content: "one\ntwo\nthree"})
      add_notes(buf, 0..2)
      BufferProcess.move_to(buf, {0, 3})
      BufferProcess.insert_char(buf, "!")
      assert {:ok, [_insert]} = BufferProcess.consume_edit_deltas(buf, :lsp)

      BufferProcess.replace_content(buf, "one!\nnew\ntwo\nthree")

      assert {:ok, [%EditDelta{start_position: {1, 0}, inserted_text: "new\n"}]} =
               BufferProcess.consume_edit_deltas(buf, :lsp)

      assert noted_lines(buf) == []
    end

    test "a replacement with the text the buffer holds is no edit" do
      buf = start_supervised!({BufferProcess, content: "one\ntwo"})
      BufferProcess.move_to(buf, {0, 3})
      BufferProcess.insert_char(buf, "!")
      assert_receive {:minga_event, :buffer_changed, %BufferChangedEvent{buffer: ^buf}}
      %{change_sequence: sequence} = BufferProcess.renderer_consume(buf)
      assert {:ok, [_insert]} = BufferProcess.consume_edit_deltas(buf, :lsp)
      version = BufferProcess.version(buf)

      # A formatter that finds nothing to change, and a whole-text replacement with the same text.
      assert {:ok, ^version} =
               BufferProcess.replace_content_if_version(buf, version, "one!\ntwo", :user)

      assert :ok = BufferProcess.replace_content(buf, "one!\ntwo", :lsp)

      refute_receive {:minga_event, :buffer_changed, %BufferChangedEvent{buffer: ^buf}}, 100

      assert %{changes: {:ok, []}, change_sequence: ^sequence} =
               BufferProcess.renderer_consume(buf)

      assert {:ok, []} = BufferProcess.consume_edit_deltas(buf, :lsp)
      assert BufferProcess.changes_since(buf, sequence) == {:ok, sequence, []}
      assert BufferProcess.version(buf) == version

      # The undo history holds only the real edit.
      assert :ok = BufferProcess.undo(buf)
      assert BufferProcess.content(buf) == "one\ntwo"
    end

    test "a find and replace that changes no text, and its undo, each publish one edit that changes nothing" do
      buf = start_supervised!({BufferProcess, content: "hello world"})
      %{change_sequence: start} = BufferProcess.renderer_consume(buf)

      for step <- [:replace, :undo] do
        {before_version, before_sequence} = BufferProcess.sync_revision(buf)

        case step do
          :replace ->
            assert {:ok, _message} = BufferProcess.find_and_replace(buf, "world", "world", :user)

          :undo ->
            assert :ok = BufferProcess.undo(buf)
        end

        {version, sequence} = BufferProcess.sync_revision(buf)
        refute version == before_version
        assert sequence == before_sequence + 1
        assert BufferProcess.content(buf) == "hello world"

        assert_receive {:minga_event, :buffer_changed,
                        %BufferChangedEvent{
                          buffer: ^buf,
                          version: ^version,
                          sequence: ^sequence,
                          delta:
                            %EditDelta{
                              inserted_text: "",
                              start_byte: 0,
                              old_end_byte: 0,
                              new_end_byte: 0
                            } = delta
                        }}

        refute_receive {:minga_event, :buffer_changed, %BufferChangedEvent{buffer: ^buf}}, 50

        # Consumers follow it as an edit; nothing makes them read the whole text again.
        assert %{changes: {:ok, [^delta]}, change_sequence: ^sequence} =
                 BufferProcess.renderer_consume(buf)

        assert BufferProcess.changes_since(buf, before_sequence) == {:ok, sequence, [delta]}
      end

      assert {:ok, _sequence, [_replace, _undo]} = BufferProcess.changes_since(buf, start)
    end

    test "a replacement too large to describe resets its consumers" do
      buf = start_supervised!({BufferProcess, content: "old"})
      BufferProcess.replace_content(buf, String.duplicate("x", 300_000), :lsp)

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{buffer: ^buf, delta: nil}}

      assert :reset_required = BufferProcess.consume_edit_deltas(buf, :lsp)
    end

    test "version-checked recovery retains its distinct undo source and publishes its edit" do
      buf = start_supervised!({BufferProcess, content: "old"})
      version = BufferProcess.version(buf)
      recovered_version = version + 1

      assert {:ok, ^recovered_version} =
               BufferProcess.replace_content_if_version(buf, version, "recovered", :recovery)

      assert BufferProcess.last_undo_source(buf) == :recovery

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{
                        buffer: ^buf,
                        source: :unknown,
                        delta: %EditDelta{
                          start_byte: 0,
                          old_end_byte: 2,
                          inserted_text: "recovere"
                        },
                        version: ^recovered_version
                      }}

      assert {:ok, [%EditDelta{}]} = BufferProcess.consume_edit_deltas(buf, :lsp)
    end
  end

  describe "find_and_replace broadcasts with its author key" do
    test "sends the replacement as an edit" do
      buf = start_supervised!({BufferProcess, content: "hello world"})
      {:ok, _msg} = BufferProcess.find_and_replace(buf, "hello", "goodbye", @minga)

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{
                        buffer: ^buf,
                        source: @minga,
                        delta: %EditDelta{
                          start_byte: 0,
                          old_end_byte: 5,
                          inserted_text: "goodbye"
                        }
                      }}

      assert BufferProcess.content(buf) == "goodbye world"
    end
  end

  describe "event includes version" do
    test "version is set on the event" do
      buf = start_supervised!({BufferProcess, content: ""})
      BufferProcess.insert_char(buf, "a")

      assert_receive {:minga_event, :buffer_changed,
                      %BufferChangedEvent{buffer: ^buf, version: version}}

      assert is_integer(version)
    end
  end

  defp add_notes(buf, lines) do
    BufferProcess.batch_decorations(buf, fn decorations ->
      Enum.reduce(lines, decorations, fn line, acc ->
        {_id, acc} =
          Decorations.add_virtual_text(acc, {line, 0},
            segments: [{"note", Minga.Core.Face.new()}],
            placement: :eol
          )

        acc
      end)
    end)
  end

  defp noted_lines(buf) do
    decorations = BufferProcess.decorations(buf)
    last = BufferProcess.line_count(buf) - 1
    for line <- 0..last, Decorations.virtual_texts_for_line(decorations, line) != [], do: line
  end

  defp apply_step(buf, {:insert, at, text}) do
    BufferProcess.move_to(buf, position_at(buf, at))
    BufferProcess.insert_text(buf, text)
    BufferProcess.break_undo_coalescing(buf)
  end

  defp apply_step(buf, {:delete, at, count}) do
    BufferProcess.move_to(buf, position_at(buf, at))
    for _ <- 1..count, do: BufferProcess.delete_at(buf)
    BufferProcess.break_undo_coalescing(buf)
  end

  defp apply_step(buf, :undo), do: BufferProcess.undo(buf)
  defp apply_step(buf, :redo), do: BufferProcess.redo(buf)

  # A position at a grapheme boundary of the buffer's text, chosen by an index that wraps.
  defp position_at(buf, index) do
    content = BufferProcess.content(buf)
    graphemes = String.graphemes(content)
    before = graphemes |> Enum.take(rem(index, length(graphemes) + 1)) |> Enum.join()
    breaks = :binary.matches(before, "\n")
    line_start = Enum.reduce(breaks, 0, fn {at, 1}, _start -> at + 1 end)
    {length(breaks), byte_size(before) - line_start}
  end

  defp apply_delta(%EditDelta{} = delta, text) do
    binary_part(text, 0, delta.start_byte) <>
      delta.inserted_text <>
      binary_part(text, delta.old_end_byte, byte_size(text) - delta.old_end_byte)
  end
end
