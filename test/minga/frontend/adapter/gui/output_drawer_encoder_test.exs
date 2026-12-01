defmodule Minga.Frontend.Adapter.GUI.OutputDrawerEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.{Caches, OutputDrawerEncoder}
  alias Minga.Protocol.{Encode, Opcodes}
  alias MingaEditor.OutputDrawer
  alias MingaEditor.UI.Panel.MessageStore

  test "a filtered append stays silent until it evicts a displayed row" do
    store =
      MessageStore.append(
        MessageStore.new(),
        "Config failed",
        :error,
        :editor,
        "/private/config.exs",
        ~U[2026-01-01 00:00:01Z]
      )

    drawer = OutputDrawer.open(1, :warnings, 30, store)
    view = OutputDrawer.view(drawer, store, true)
    {first, cache} = OutputDrawerEncoder.encode(view, Caches.new())
    row = %{id: 1, level: 3, subsystem: 0, ts_secs: 1, has_source: 1, text: "Config failed"}
    assert first == packet(view, 1, [row])
    refute first =~ "/private/config.exs"

    store = Enum.reduce(1..999, store, fn _, acc -> MessageStore.append(acc, "progress") end)

    assert {nil, cache} =
             OutputDrawerEncoder.encode(OutputDrawer.view(drawer, store, true), cache)

    store = MessageStore.append(store, "progress")
    {:value, newest} = MessageStore.row(store, 1001)
    view = drawer |> OutputDrawer.appended(store, newest) |> OutputDrawer.view(store, true)
    {prune, cache} = OutputDrawerEncoder.encode(view, cache)
    assert view.first_retained_id == 2
    assert view.selected_id == 0
    assert prune == packet(view, 0, [])
    assert {nil, ^cache} = OutputDrawerEncoder.encode(view, cache)
  end

  test "append sends only new matches, but changing the query replaces the rows" do
    store =
      MessageStore.append(
        MessageStore.new(),
        "First issue",
        :warning,
        :git,
        nil,
        ~U[2026-01-01 00:00:01Z]
      )

    drawer = OutputDrawer.open(1, :warnings, 30, store)
    {_, cache} = OutputDrawerEncoder.encode(OutputDrawer.view(drawer, store, true), Caches.new())

    store =
      MessageStore.append(store, "Second issue", :error, :lsp, nil, ~U[2026-01-01 00:00:02Z])

    {:value, newest} = MessageStore.row(store, 2)
    drawer = OutputDrawer.appended(drawer, store, newest)
    view = OutputDrawer.view(drawer, store, true)
    {append, cache} = OutputDrawerEncoder.encode(view, cache)

    assert append ==
             packet(view, 0, [
               %{id: 2, level: 3, subsystem: 1, ts_secs: 2, has_source: 0, text: "Second issue"}
             ])

    view =
      drawer |> OutputDrawer.change(store, {:query, "FIRST"}) |> OutputDrawer.view(store, true)

    {replace, _cache} = OutputDrawerEncoder.encode(view, cache)

    assert replace ==
             packet(view, 1, [
               %{id: 1, level: 2, subsystem: 3, ts_secs: 1, has_source: 0, text: "First issue"}
             ])
  end

  test "a full replacement of 1,000 oversized rows fits comfortably in a frontend frame" do
    oversized = String.duplicate("💾", 25_000)

    store =
      Enum.reduce(1..1000, MessageStore.new(), fn _, store ->
        MessageStore.append(store, oversized)
      end)

    view = 1 |> OutputDrawer.open(:messages, 30, store) |> OutputDrawer.view(store, true)
    {command, cache} = OutputDrawerEncoder.encode(view, Caches.new())
    opcode = Opcodes.gui_output_drawer()

    assert <<^opcode, size::32, _payload::binary-size(size)>> = command
    assert byte_size(command) < 9 * 1024 * 1024
    assert Enum.count_until(:binary.matches(command, "…"), 1001) == 1000
    assert {nil, ^cache} = OutputDrawerEncoder.encode(view, cache)
  end

  test "a held anchor and a coalesced hold and resume are metadata-only updates" do
    store =
      Enum.reduce(~w(first second third), MessageStore.new(), fn text, store ->
        MessageStore.append(store, text, :warning)
      end)

    drawer = OutputDrawer.open(1, :warnings, 30, store)
    initial = OutputDrawer.view(drawer, store, true)
    assert %{follow: true, selected_id: 3, anchor_id: 0, resume_generation: 0} = initial
    {_, following_cache} = OutputDrawerEncoder.encode(initial, Caches.new())

    held = OutputDrawer.change(drawer, store, {:scrolled_away, 1, 1})
    held_view = OutputDrawer.view(held, store, true)
    assert %{follow: false, selected_id: 3, anchor_id: 1, resume_generation: 0} = held_view
    {hold_packet, held_cache} = OutputDrawerEncoder.encode(held_view, following_cache)
    assert hold_packet == packet(held_view, 0, [])

    scrolled_view =
      held |> OutputDrawer.change(store, {:scrolled_away, 2, 2}) |> OutputDrawer.view(store, true)

    assert %{anchor_id: 2, selected_id: 3, follow: false, scroll_sequence: 2} = scrolled_view
    assert {scroll_packet, _} = OutputDrawerEncoder.encode(scrolled_view, held_cache)
    assert scroll_packet == packet(scrolled_view, 0, [])

    resumed = held |> OutputDrawer.change(store, :latest) |> OutputDrawer.view(store, true)
    assert resumed == %{initial | resume_generation: 1, scroll_sequence: 1}
    assert {resume_packet, cache} = OutputDrawerEncoder.encode(resumed, following_cache)
    assert resume_packet == packet(resumed, 0, [])
    assert {nil, ^cache} = OutputDrawerEncoder.encode(resumed, cache)
  end

  defp packet(view, replace, rows) do
    payload =
      %{
        offer: view.offer,
        stream_instance: view.stream_instance,
        focused: 1,
        title: "Warnings",
        level_mask: 12,
        subsystem_mask: 255,
        query: view.query,
        selected_id: view.selected_id,
        follow: if(view.follow, do: 1, else: 0),
        height_percent: 30,
        replace_rows: replace,
        first_retained_id: view.first_retained_id,
        anchor_id: view.anchor_id,
        resume_generation: view.resume_generation,
        scroll_sequence: view.scroll_sequence,
        rows: rows
      }
      |> Encode.encode_gui_output_drawer()
      |> IO.iodata_to_binary()

    <<Opcodes.gui_output_drawer(), byte_size(payload)::32, payload::binary>>
  end
end
