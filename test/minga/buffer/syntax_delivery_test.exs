defmodule Minga.Buffer.SyntaxDeliveryTest do
  @moduledoc "The buffer process owns its syntax: it takes parser output, decides what is current and publishes it."
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Syntax
  alias Minga.Events.BufferSyntaxEvent
  alias Minga.Language.Highlight.LineSpans

  setup do
    registry = :"syntax_delivery_events_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    :ok = Minga.Events.subscribe(:buffer_syntax_changed, registry: registry)
    buffer = start_supervised!({Buffer, content: "one\ntwo", events_registry: registry})
    generation = make_ref()
    :ok = Buffer.deliver_syntax(buffer, {:registered, generation})
    assert_receive {:minga_event, :buffer_syntax_changed, %BufferSyntaxEvent{buffer: ^buffer}}
    %{buffer: buffer, generation: generation}
  end

  defp lines(ids), do: ids |> Enum.map(&line/1) |> List.to_tuple()
  defp line(nil), do: ""
  defp line(id), do: LineSpans.line_record(0, 3, id, 0, 3)

  defp sequence(buffer), do: buffer |> Buffer.sync_revision() |> elem(1)

  defp first_ids(syntax, count) do
    for line <- 0..(count - 1) do
      case Syntax.records(syntax, line) do
        [record | _] -> record.capture_id
        [] -> nil
      end
    end
  end

  test "a registration starts the syntax over empty and publishes it", %{buffer: buffer} do
    generation = make_ref()
    :ok = Buffer.deliver_syntax(buffer, {:registered, generation})

    assert_receive {:minga_event, :buffer_syntax_changed,
                    %BufferSyntaxEvent{buffer: ^buffer, syntax: syntax, deltas: []}}

    assert Syntax.parser_generation(syntax) == generation
    refute Syntax.has_records?(syntax)
    assert Buffer.syntax(buffer) == syntax
  end

  test "a current result is published with no edits since; a stale one changes nothing and publishes nothing",
       %{buffer: buffer, generation: generation} do
    at = sequence(buffer)

    :ok =
      Buffer.deliver_syntax(buffer, {:result, {generation, 2, at}, {:line_spans, lines([1, 2])}})

    assert_receive {:minga_event, :buffer_syntax_changed,
                    %BufferSyntaxEvent{syntax: syntax, deltas: []}}

    assert first_ids(syntax, 2) == [1, 2]

    for stale <- [{make_ref(), 3, at}, {generation, 1, at}] do
      :ok = Buffer.deliver_syntax(buffer, {:result, stale, {:line_spans, lines([3, 3])}})
    end

    assert Buffer.syntax(buffer) == syntax
    refute_received {:minga_event, :buffer_syntax_changed, _event}
  end

  test "a result queued behind an edit is taken after the edit, at the text it was parsed from, with the edit to carry it",
       %{buffer: buffer, generation: generation} do
    parsed = sequence(buffer)

    # The edit and the result leave this process in this order, so they reach the buffer in this order.
    request = :gen_server.send_request(buffer, {:insert_text, "\n", EditSource.user()})

    :ok =
      Buffer.deliver_syntax(
        buffer,
        {:result, {generation, 2, parsed}, {:line_spans, lines([1, 2])}}
      )

    assert {:reply, :ok} = :gen_server.receive_response(request, 5_000)

    assert_receive {:minga_event, :buffer_syntax_changed,
                    %BufferSyntaxEvent{syntax: syntax, deltas: [%EditDelta{} = delta]}}

    assert Syntax.sequence(syntax) == parsed
    assert parsed + 1 == sequence(buffer)
    assert delta.inserted_text == "\n"
  end

  test "the renderer consuming the change log leaves a publication the edits since its result",
       %{buffer: buffer, generation: generation} do
    parsed = sequence(buffer)
    :ok = Buffer.insert_text(buffer, "a")
    :ok = Buffer.insert_text(buffer, "b")
    _consumed = Buffer.Process.renderer_consume(buffer)

    :ok =
      Buffer.deliver_syntax(
        buffer,
        {:result, {generation, 2, parsed}, {:line_spans, lines([1, 2])}}
      )

    assert_receive {:minga_event, :buffer_syntax_changed,
                    %BufferSyntaxEvent{syntax: syntax, deltas: deltas}}

    assert Syntax.sequence(syntax) == parsed
    assert Enum.map(deltas, & &1.inserted_text) == ["a", "b"]
  end

  test "names, completion, a restart and a cleared syntax are each published; a foreign clear is not",
       %{buffer: buffer, generation: generation} do
    at = sequence(buffer)

    deliveries = [
      {{:result, {generation, 2, at}, {:names, ["keyword"]}},
       &(Syntax.capture_names(&1) == {"keyword"})},
      {{:result, {generation, 2, at}, :parse_complete}, &Syntax.parse_settled?/1},
      {:parser_restarted, &(&1.version == 0 and Syntax.completed(&1) == nil)},
      {{:unavailable, generation}, &Syntax.parse_settled?/1},
      {:unregistered, &(Syntax.parser_generation(&1) == nil)}
    ]

    for {delivery, published?} <- deliveries do
      :ok = Buffer.deliver_syntax(buffer, delivery)

      assert_receive {:minga_event, :buffer_syntax_changed, %BufferSyntaxEvent{syntax: syntax}}
      assert published?.(syntax), "#{inspect(delivery)}"
    end

    :ok = Buffer.deliver_syntax(buffer, {:unavailable, make_ref()})
    _ = Buffer.syntax(buffer)
    refute_received {:minga_event, :buffer_syntax_changed, _event}
  end

  test "a republish request publishes the syntax as it is", %{buffer: buffer} do
    :ok = Buffer.request_syntax(buffer)
    syntax = Buffer.syntax(buffer)
    assert_receive {:minga_event, :buffer_syntax_changed, %BufferSyntaxEvent{syntax: ^syntax}}
  end
end
