defmodule MingaEditor.MessagesBufferTest do
  @moduledoc """
  Editor-facing smoke coverage for external log delivery.

  Archive lifecycle and output commands are covered at their owning boundaries.
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Events
  alias MingaEditor.UI.Panel.MessageStore

  test "external warning broadcasts append without opening or focusing Messages" do
    tag = "msgtest-#{System.unique_integer([:positive])}"
    ctx = start_editor("hello")

    Minga.Events.broadcast(
      :log_message,
      %Minga.Events.LogMessageEvent{text: tag, level: :warning},
      ctx.events_registry
    )

    assert Enum.any?(message_store_entries(ctx), fn entry ->
             String.contains?(entry.text, tag) and
               entry.level == MessageStore.level_byte(:warning)
           end)

    assert output_drawer(ctx) == nil
  end

  test "an origin marker suppresses only its editor's echo, not ordinary fanout" do
    first = start_editor("one")
    second = start_editor("two", events_registry: first.events_registry)
    prose = "Opened: /some/path/only-in-prose.txt"

    Minga.Events.broadcast(
      :log_message,
      %Minga.Events.LogMessageEvent{
        text: prose,
        level: :info,
        subsystem: :git,
        stored_by: first.editor,
        occurred_at: ~U[2026-11-30 01:00:01Z]
      },
      first.events_registry
    )

    refute Enum.any?(message_store_entries(first), &(&1.text == prose))

    assert %{has_source: false, ts_secs: 3601, subsystem: 3} =
             Enum.find(message_store_entries(second), &(&1.text == prose))

    assert output_drawer(first) == nil
    assert output_drawer(second) == nil
  end

  @tag :tmp_dir
  test "one actual auto-save produces one actionable row in each tracking editor only", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "notes.txt")
    File.write!(path, "original")
    first = start_editor("original", file_path: path)
    registry = first.events_registry
    buffer = first.buffer
    second = start_editor_with_buffer(buffer, events_registry: registry)
    unrelated = start_editor("unrelated", events_registry: registry)

    :ok = Events.subscribe(:buffer_saved, registry)
    assert {:ok, 1} = BufferProcess.set_option(buffer, :auto_save_delay_ms, 1)
    assert :ok = BufferProcess.insert_text(buffer, "!")

    assert_receive {:minga_event, :buffer_saved,
                    %Events.BufferEvent{buffer: ^buffer, path: ^path, save_origin: :auto}},
                   5_000

    assert File.read!(path) == "!original"
    refute BufferProcess.dirty?(buffer)

    for editor <- [first, second] do
      assert [%{text: "Auto-saved: notes.txt", has_source: true}] = save_rows(editor)
    end

    assert save_rows(unrelated) == []

    assert {:ok, 0} = BufferProcess.set_option(buffer, :auto_save_delay_ms, 0)
    assert :ok = BufferProcess.insert_text(buffer, "?")
    assert :ok = BufferProcess.save(buffer)

    for editor <- [first, second] do
      assert [
               %{text: "Auto-saved: notes.txt", has_source: true},
               %{text: "Saved: notes.txt", has_source: true}
             ] = save_rows(editor)
    end

    assert save_rows(unrelated) == []
  end

  defp save_rows(editor) do
    Enum.filter(message_store_entries(editor), fn row ->
      String.starts_with?(row.text, ["Auto-saved: ", "Saved: "])
    end)
  end
end
