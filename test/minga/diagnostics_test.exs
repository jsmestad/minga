defmodule Minga.DiagnosticsTest do
  use ExUnit.Case, async: true

  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic

  setup do
    server = start_supervised!({Diagnostics, name: :"diag_#{System.unique_integer()}"})
    %{server: server}
  end

  defp make_diag(opts \\ []) do
    line = Keyword.get(opts, :line, 0)
    col = Keyword.get(opts, :col, 0)
    end_col = Keyword.get(opts, :end_col, col + 5)

    %Diagnostic{
      range: %{
        start_line: line,
        start_col: col,
        end_line: Keyword.get(opts, :end_line, line),
        end_col: end_col
      },
      severity: Keyword.get(opts, :severity, :error),
      message: Keyword.get(opts, :message, "test error"),
      source: Keyword.get(opts, :source, "test_server"),
      code: Keyword.get(opts, :code, nil),
      advisory: Keyword.get(opts, :advisory, false)
    }
  end

  @uri "file:///tmp/test.ex"
  @uri2 "file:///tmp/other.ex"

  describe "publish/4 and for_uri/2" do
    test "snapshot revisions change only for the requested URI", %{server: s} do
      assert Diagnostics.snapshot(s, @uri) == {0, []}

      Diagnostics.publish(s, :server_a, @uri2, [make_diag()])
      assert Diagnostics.snapshot(s, @uri) == {0, []}

      diagnostic = make_diag(message: "current")
      Diagnostics.publish(s, :server_a, @uri, [diagnostic])
      assert {revision, [^diagnostic]} = Diagnostics.snapshot(s, @uri)
      assert revision > 0

      Diagnostics.clear(s, :server_a, @uri)
      assert Diagnostics.snapshot(s, @uri) == {0, []}
    end

    test "publishes and retrieves diagnostics", %{server: s} do
      d1 = make_diag(line: 0, message: "error on line 0")
      d2 = make_diag(line: 5, message: "error on line 5")

      assert :ok = Diagnostics.publish(s, :server_a, @uri, [d1, d2])
      result = Diagnostics.for_uri(s, @uri)

      assert Enum.count(result) == 2
      assert Enum.at(result, 0).message == "error on line 0"
      assert Enum.at(result, 1).message == "error on line 5"
    end

    test "replaces previous diagnostics for same source+uri", %{server: s} do
      d1 = make_diag(message: "old error")
      d2 = make_diag(message: "new error")

      Diagnostics.publish(s, :server_a, @uri, [d1])
      Diagnostics.publish(s, :server_a, @uri, [d2])

      result = Diagnostics.for_uri(s, @uri)
      assert Enum.count(result) == 1
      assert hd(result).message == "new error"
    end

    test "merges diagnostics from multiple sources", %{server: s} do
      d1 = make_diag(line: 1, source: "server_a", message: "from A")
      d2 = make_diag(line: 2, source: "server_b", message: "from B")

      Diagnostics.publish(s, :server_a, @uri, [d1])
      Diagnostics.publish(s, :server_b, @uri, [d2])

      result = Diagnostics.for_uri(s, @uri)
      assert Enum.count(result) == 2
      assert Enum.at(result, 0).message == "from A"
      assert Enum.at(result, 1).message == "from B"
    end

    test "returns sorted by line then column", %{server: s} do
      d1 = make_diag(line: 10, col: 0, message: "late")
      d2 = make_diag(line: 1, col: 5, message: "early col 5")
      d3 = make_diag(line: 1, col: 0, message: "early col 0")

      Diagnostics.publish(s, :server_a, @uri, [d1, d2, d3])

      messages = Diagnostics.for_uri(s, @uri) |> Enum.map(& &1.message)
      assert messages == ["early col 0", "early col 5", "late"]
    end

    test "returns empty list for unknown URI", %{server: s} do
      assert Diagnostics.for_uri(s, "file:///nonexistent") == []
    end

    test "different URIs are isolated", %{server: s} do
      d1 = make_diag(message: "file1 error")
      d2 = make_diag(message: "file2 error")

      Diagnostics.publish(s, :server_a, @uri, [d1])
      Diagnostics.publish(s, :server_a, @uri2, [d2])

      assert Enum.count(Diagnostics.for_uri(s, @uri)) == 1
      assert hd(Diagnostics.for_uri(s, @uri)).message == "file1 error"
      assert hd(Diagnostics.for_uri(s, @uri2)).message == "file2 error"
    end
  end

  describe "committed publications" do
    test "every non-empty publication commits a fresh positive revision", %{server: s} do
      diagnostic = make_diag()
      Diagnostics.publish(s, :server_a, @uri, [diagnostic])
      first = Diagnostics.revision(s, @uri)

      # An identical republication is still a new publication.
      Diagnostics.publish(s, :server_a, @uri, [diagnostic])
      second = Diagnostics.revision(s, @uri)

      Diagnostics.publish(s, :server_b, @uri, [make_diag(line: 2)])
      third = Diagnostics.revision(s, @uri)

      assert first > 0
      assert Enum.uniq([first, second, third]) == [first, second, third]
      assert {^third, [_, _]} = Diagnostics.snapshot(s, @uri)
    end

    test "clearing the last source returns the URI to revision 0 without retained state",
         %{server: s} do
      uris = for i <- 1..50, do: "file:///tmp/cleared_#{i}.ex"

      for uri <- uris do
        Diagnostics.publish(s, :server_a, uri, [make_diag()])
        Diagnostics.clear(s, :server_a, uri)
      end

      assert Enum.all?(uris, &(Diagnostics.revision(s, &1) == 0))
      assert Enum.all?(uris, &(Diagnostics.snapshot(s, &1) == {0, []}))

      # No per-URI counter or tombstone survives a clear.
      state = :sys.get_state(s)
      assert state |> Map.keys() |> Enum.sort() == [:lines, :published, :table, :uri_index]
      assert :ets.info(state.published, :size) == 0
      assert :ets.info(state.lines, :size) == 0
    end

    test "changed_since copies nothing for the known revision and survives clear/republish ABA",
         %{server: s} do
      assert Diagnostics.changed_since(s, @uri, 0) == :unchanged

      diagnostic = make_diag(line: 3)
      Diagnostics.publish(s, :server_a, @uri, [diagnostic])
      revision = Diagnostics.revision(s, @uri)

      assert {:changed, ^revision, [^diagnostic], %{3 => :error}} =
               Diagnostics.changed_since(s, @uri, 0)

      assert Diagnostics.changed_since(s, @uri, revision) == :unchanged

      Diagnostics.clear(s, :server_a, @uri)
      assert Diagnostics.changed_since(s, @uri, revision) == {:changed, 0, [], %{}}

      # The same list published again must not look like the retained revision.
      Diagnostics.publish(s, :server_a, @uri, [diagnostic])

      assert {:changed, republished, [^diagnostic], _signs} =
               Diagnostics.changed_since(s, @uri, revision)

      assert republished != revision
    end

    test "a restarted server never reissues a revision a reader may retain" do
      name = :"diag_restart_#{System.unique_integer([:positive])}"
      start_supervised!({Diagnostics, name: name}, id: :first)
      Diagnostics.publish(name, :server_a, @uri, [make_diag()])
      before_restart = Diagnostics.revision(name, @uri)
      :ok = stop_supervised(:first)

      start_supervised!({Diagnostics, name: name}, id: :second)
      assert Diagnostics.changed_since(name, @uri, before_restart) == {:changed, 0, [], %{}}

      Diagnostics.publish(name, :server_a, @uri, [make_diag()])
      assert Diagnostics.revision(name, @uri) not in [0, before_restart]
    end

    test "foreign processes cannot write or delete committed diagnostics", %{server: s} do
      diagnostic = make_diag(line: 1)
      Diagnostics.publish(s, :server_a, @uri, [diagnostic])
      committed = Diagnostics.snapshot(s, @uri)

      %{table: table, uri_index: uri_index, published: published, lines: lines} =
        :sys.get_state(s)

      for tab <- [table, uri_index, published, lines] do
        assert_raise ArgumentError, fn -> :ets.insert(tab, {@uri, :forged}) end
        assert_raise ArgumentError, fn -> :ets.delete(tab, @uri) end
        assert_raise ArgumentError, fn -> :ets.delete_all_objects(tab) end
      end

      assert Diagnostics.snapshot(s, @uri) == committed
      assert Diagnostics.for_uri(s, @uri) == [diagnostic]
      assert Diagnostics.count_tuple(s, @uri) == {1, 0, 0, 0}
    end

    test "line, count and sign readers agree with the merged published list", %{server: s} do
      first = make_diag(line: 4, col: 1, message: "first", severity: :warning)
      duplicate = make_diag(line: 4, col: 1, message: "first", severity: :warning)
      advisory = make_diag(line: 7, severity: :hint, advisory: true)
      Diagnostics.publish(s, :server_a, @uri, [first, advisory])
      Diagnostics.publish(s, :server_b, @uri, [duplicate, make_diag(line: 4, col: 0)])

      merged = Diagnostics.for_uri(s, @uri)

      for line <- 0..8 do
        assert Diagnostics.on_line(s, @uri, line) ==
                 Enum.filter(merged, &(&1.range.start_line == line))
      end

      assert Diagnostics.count(s, @uri) == Diagnostics.severity_counts(merged)
      assert Diagnostics.gutter_signs_by_line(s, @uri) == %{4 => :error, 7 => :diag_advisory}

      # Replacing a source moves its line rows with it.
      Diagnostics.publish(s, :server_a, @uri, [make_diag(line: 6)])
      assert Diagnostics.on_line(s, @uri, 7) == []
      assert [%{range: %{start_line: 6}}] = Diagnostics.on_line(s, @uri, 6)

      Diagnostics.clear_source(s, :server_a)
      Diagnostics.clear_source(s, :server_b)
      assert Diagnostics.on_line(s, @uri, 4) == []
      assert Diagnostics.on_line(s, @uri, 6) == []
      assert Diagnostics.count_tuple(s, @uri) == nil
      assert Diagnostics.gutter_signs_by_line(s, @uri) == %{}
    end
  end

  describe "clear/3" do
    test "clears diagnostics for a source+uri pair", %{server: s} do
      Diagnostics.publish(s, :server_a, @uri, [make_diag()])
      assert Enum.count(Diagnostics.for_uri(s, @uri)) == 1

      Diagnostics.clear(s, :server_a, @uri)
      assert Diagnostics.for_uri(s, @uri) == []
    end

    test "does not affect other sources for same URI", %{server: s} do
      Diagnostics.publish(s, :server_a, @uri, [make_diag(message: "A")])
      Diagnostics.publish(s, :server_b, @uri, [make_diag(message: "B")])

      Diagnostics.clear(s, :server_a, @uri)

      result = Diagnostics.for_uri(s, @uri)
      assert Enum.count(result) == 1
      assert hd(result).message == "B"
    end

    test "clearing nonexistent key is a no-op", %{server: s} do
      assert :ok = Diagnostics.clear(s, :nonexistent, @uri)
    end
  end

  describe "clear_source/2" do
    test "clears all diagnostics from a source across all URIs", %{server: s} do
      Diagnostics.publish(s, :server_a, @uri, [make_diag()])
      Diagnostics.publish(s, :server_a, @uri2, [make_diag()])
      Diagnostics.publish(s, :server_b, @uri, [make_diag(message: "B")])

      Diagnostics.clear_source(s, :server_a)

      assert Diagnostics.for_uri(s, @uri) == [make_diag(message: "B")]
      assert Diagnostics.for_uri(s, @uri2) == []
    end

    test "clearing nonexistent source is a no-op", %{server: s} do
      assert :ok = Diagnostics.clear_source(s, :nonexistent)
    end
  end

  describe "severity_by_line/2" do
    test "returns highest severity per line", %{server: s} do
      d1 = make_diag(line: 1, severity: :warning)
      d2 = make_diag(line: 1, severity: :error)
      d3 = make_diag(line: 5, severity: :info)

      Diagnostics.publish(s, :server_a, @uri, [d1, d2, d3])

      result = Diagnostics.severity_by_line(s, @uri)
      assert result[1] == :error
      assert result[5] == :info
    end

    test "merges across sources", %{server: s} do
      d1 = make_diag(line: 1, severity: :info)
      d2 = make_diag(line: 1, severity: :warning)

      Diagnostics.publish(s, :server_a, @uri, [d1])
      Diagnostics.publish(s, :server_b, @uri, [d2])

      result = Diagnostics.severity_by_line(s, @uri)
      assert result[1] == :warning
    end

    test "returns empty map for unknown URI", %{server: s} do
      assert Diagnostics.severity_by_line(s, "file:///nope") == %{}
    end
  end

  describe "gutter_signs_by_line/2" do
    test "marks advisory-only lines as :diag_advisory", %{server: s} do
      ext = make_diag(line: 3, severity: :hint, advisory: true)
      Diagnostics.publish(s, :"ext:adversarial", @uri, [ext])

      assert Diagnostics.gutter_signs_by_line(s, @uri)[3] == :diag_advisory
    end

    test "uses real severity for non-advisory lines", %{server: s} do
      Diagnostics.publish(s, :server_a, @uri, [make_diag(line: 1, severity: :warning)])

      assert Diagnostics.gutter_signs_by_line(s, @uri)[1] == :warning
    end

    test "real diagnostics win over advisory on the same line", %{server: s} do
      real = make_diag(line: 2, severity: :error, source: "expert")
      ext = make_diag(line: 2, severity: :hint, advisory: true)
      Diagnostics.publish(s, :expert, @uri, [real])
      Diagnostics.publish(s, :"ext:adversarial", @uri, [ext])

      assert Diagnostics.gutter_signs_by_line(s, @uri)[2] == :error
    end
  end

  describe "count_tuples_by_uri_prefix/2" do
    test "returns counts for diagnostics under a URI prefix", %{server: s} do
      project_file = "file:///tmp/project/lib/a.ex"
      nested_file = "file:///tmp/project/lib/nested/b.ex"
      other_file = "file:///tmp/other/c.ex"

      Diagnostics.publish(s, :server_a, project_file, [
        make_diag(severity: :error),
        make_diag(severity: :warning)
      ])

      Diagnostics.publish(s, :server_a, nested_file, [make_diag(severity: :hint)])
      Diagnostics.publish(s, :server_a, other_file, [make_diag(severity: :error)])

      counts = Diagnostics.count_tuples_by_uri_prefix(s, "file:///tmp/project")

      assert counts[project_file] == {1, 1, 0, 0}
      assert counts[nested_file] == {0, 0, 0, 1}
      refute Map.has_key?(counts, other_file)
    end
  end

  describe "next/3" do
    test "returns the next diagnostic after current line", %{server: s} do
      d1 = make_diag(line: 2, message: "line 2")
      d2 = make_diag(line: 8, message: "line 8")
      Diagnostics.publish(s, :server_a, @uri, [d1, d2])

      result = Diagnostics.next(s, @uri, 3)
      assert result.message == "line 8"
    end

    test "wraps around to first diagnostic when past last", %{server: s} do
      d1 = make_diag(line: 2, message: "line 2")
      d2 = make_diag(line: 8, message: "line 8")
      Diagnostics.publish(s, :server_a, @uri, [d1, d2])

      result = Diagnostics.next(s, @uri, 10)
      assert result.message == "line 2"
    end

    test "returns nil when no diagnostics", %{server: s} do
      assert Diagnostics.next(s, @uri, 0) == nil
    end

    test "wraps when on last diagnostic line", %{server: s} do
      d1 = make_diag(line: 1, message: "first")
      d2 = make_diag(line: 5, message: "last")
      Diagnostics.publish(s, :server_a, @uri, [d1, d2])

      result = Diagnostics.next(s, @uri, 5)
      assert result.message == "first"
    end
  end

  describe "prev/3" do
    test "returns the previous diagnostic before current line", %{server: s} do
      d1 = make_diag(line: 2, message: "line 2")
      d2 = make_diag(line: 8, message: "line 8")
      Diagnostics.publish(s, :server_a, @uri, [d1, d2])

      result = Diagnostics.prev(s, @uri, 5)
      assert result.message == "line 2"
    end

    test "uses the last published diagnostic on a strictly earlier line", %{server: s} do
      error = make_diag(line: 7, col: 2, severity: :error)
      hint_a = make_diag(line: 7, col: 2, severity: :hint, message: "hint A")
      hint_b = make_diag(line: 7, col: 2, severity: :hint, message: "hint B")
      on_cursor = make_diag(line: 9)
      last = make_diag(line: 12)

      Diagnostics.publish(s, :server_a, @uri, [last, hint_a, error])
      Diagnostics.publish(s, :server_b, @uri, [on_cursor, hint_b])

      assert [^error, _, previous, ^on_cursor, ^last] = Diagnostics.for_uri(s, @uri)
      assert Diagnostics.prev(s, @uri, 9) == previous
      assert Diagnostics.prev(s, @uri, 13) == last
    end

    test "wraps around to last diagnostic when before first", %{server: s} do
      d1 = make_diag(line: 5, message: "line 5")
      d2 = make_diag(line: 10, message: "line 10")
      Diagnostics.publish(s, :server_a, @uri, [d1, d2])

      result = Diagnostics.prev(s, @uri, 3)
      assert result.message == "line 10"
    end

    test "returns nil when no diagnostics", %{server: s} do
      assert Diagnostics.prev(s, @uri, 0) == nil
    end

    test "wraps when on first diagnostic line", %{server: s} do
      d1 = make_diag(line: 1, message: "first")
      d2 = make_diag(line: 5, message: "last")
      Diagnostics.publish(s, :server_a, @uri, [d1, d2])

      result = Diagnostics.prev(s, @uri, 1)
      assert result.message == "last"
    end
  end

  describe "count/2" do
    test "counts diagnostics by severity", %{server: s} do
      diags = [
        make_diag(line: 0, severity: :error),
        make_diag(line: 1, severity: :error),
        make_diag(line: 2, severity: :warning),
        make_diag(line: 3, severity: :info),
        make_diag(line: 4, severity: :hint)
      ]

      Diagnostics.publish(s, :server_a, @uri, diags)

      result = Diagnostics.count(s, @uri)
      assert result == %{error: 2, warning: 1, info: 1, hint: 1}
    end

    test "returns zeros for unknown URI", %{server: s} do
      assert Diagnostics.count(s, @uri) == %{error: 0, warning: 0, info: 0, hint: 0}
    end

    test "counts across multiple sources", %{server: s} do
      Diagnostics.publish(s, :server_a, @uri, [make_diag(severity: :error)])
      Diagnostics.publish(s, :server_b, @uri, [make_diag(severity: :error)])

      result = Diagnostics.count(s, @uri)
      assert result.error == 2
    end
  end

  describe "on_line/3" do
    test "returns diagnostics on a specific line", %{server: s} do
      d1 = make_diag(line: 3, message: "on line 3")
      d2 = make_diag(line: 3, message: "also on line 3", severity: :warning)
      d3 = make_diag(line: 7, message: "on line 7")

      Diagnostics.publish(s, :server_a, @uri, [d1, d2, d3])

      result = Diagnostics.on_line(s, @uri, 3)
      assert Enum.count(result) == 2
      messages = Enum.map(result, & &1.message)
      assert "on line 3" in messages
      assert "also on line 3" in messages
    end

    test "returns empty list when no diagnostics on line", %{server: s} do
      Diagnostics.publish(s, :server_a, @uri, [make_diag(line: 5)])
      assert Diagnostics.on_line(s, @uri, 10) == []
    end

    test "merges from multiple sources", %{server: s} do
      Diagnostics.publish(s, :server_a, @uri, [make_diag(line: 1, message: "A")])
      Diagnostics.publish(s, :server_b, @uri, [make_diag(line: 1, message: "B")])

      result = Diagnostics.on_line(s, @uri, 1)
      assert Enum.count(result) == 2
    end
  end

  describe "at/4" do
    test "returns only diagnostics whose range covers the position, real and most severe first",
         %{server: s} do
      Diagnostics.publish(s, :server_a, @uri, [
        make_diag(line: 2, col: 0, end_col: 3, message: "start of line"),
        make_diag(line: 2, col: 6, end_col: 11, message: "hint", severity: :hint),
        make_diag(line: 2, col: 6, end_col: 11, message: "advisory error", advisory: true)
      ])

      Diagnostics.publish(s, :server_b, @uri, [
        make_diag(line: 1, col: 0, end_line: 2, end_col: 8, message: "spans", severity: :warning)
      ])

      line = "hello world"
      assert Enum.map(Diagnostics.at(s, @uri, {2, 4}, line), & &1.message) == ["spans"]

      assert Enum.map(Diagnostics.at(s, @uri, {2, 7}, line), & &1.message) ==
               ["spans", "hint", "advisory error"]

      assert Enum.map(Diagnostics.at(s, @uri, {2, 9}, line), & &1.message) ==
               ["hint", "advisory error"]

      assert Diagnostics.at(s, @uri, {3, 0}, line) == []
    end
  end

  describe "event bus notifications" do
    # Use per-test unique URIs to avoid cross-contamination via the global
    # event bus when running async: true.
    defp unique_uri, do: "file:///tmp/diag_event_#{:erlang.unique_integer([:positive])}.ex"

    test "publish broadcasts :diagnostics_updated event", %{server: s} do
      uri = unique_uri()
      Minga.Events.subscribe(:diagnostics_updated)
      Diagnostics.publish(s, :server_a, uri, [make_diag()])

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri, source: :server_a}}
    end

    test "clear broadcasts :diagnostics_updated event", %{server: s} do
      uri = unique_uri()
      Minga.Events.subscribe(:diagnostics_updated)
      Diagnostics.publish(s, :server_a, uri, [make_diag()])

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri}}

      Diagnostics.clear(s, :server_a, uri)

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri, source: :server_a}}
    end

    test "clear_source broadcasts :diagnostics_updated per affected URI", %{server: s} do
      uri_a = unique_uri()
      uri_b = unique_uri()
      Minga.Events.subscribe(:diagnostics_updated)
      Diagnostics.publish(s, :server_a, uri_a, [make_diag()])
      Diagnostics.publish(s, :server_a, uri_b, [make_diag()])

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri_a}}

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri_b}}

      Diagnostics.clear_source(s, :server_a)

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri_a, source: :server_a}}

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri_b, source: :server_a}}
    end

    test "event payload includes source field", %{server: s} do
      uri = unique_uri()
      Minga.Events.subscribe(:diagnostics_updated)
      Diagnostics.publish(s, :custom_linter, uri, [make_diag()])

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri, source: :custom_linter}}
    end
  end

  describe "publishing empty diagnostics" do
    test "publishing empty list clears diagnostics for source+uri", %{server: s} do
      Diagnostics.publish(s, :server_a, @uri, [make_diag()])
      assert Enum.count(Diagnostics.for_uri(s, @uri)) == 1

      Diagnostics.publish(s, :server_a, @uri, [])
      assert Diagnostics.for_uri(s, @uri) == []
    end

    test "publishing empty list removes the source from URI tracking", %{server: s} do
      uri = @uri
      Minga.Events.subscribe(:diagnostics_updated)

      Diagnostics.publish(s, :server_a, uri, [make_diag()])

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri, source: :server_a}}

      Diagnostics.publish(s, :server_a, uri, [])

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri, source: :server_a}}

      Diagnostics.clear_source(s, :server_a)

      refute_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri, source: :server_a}},
                     50
    end
  end

  describe "for_buffer/2" do
    setup do
      path = Path.join(System.tmp_dir!(), "diag_buffer_#{System.unique_integer([:positive])}.ex")
      File.write!(path, "defmodule Diag do\nend\n")
      on_exit(fn -> File.rm(path) end)
      %{path: path}
    end

    test "returns the diagnostics published for the buffer's file path", %{server: s, path: path} do
      buffer = start_supervised!({Minga.Buffer, file_path: path})
      uri = Minga.LSP.SyncServer.path_to_uri(path)

      Diagnostics.publish(s, :server_a, uri, [make_diag(message: "undefined variable")])

      assert [%Diagnostic{message: "undefined variable", severity: :error}] =
               Diagnostics.for_buffer(s, buffer)
    end

    test "merges diagnostics from every source for the buffer's file", %{server: s, path: path} do
      buffer = start_supervised!({Minga.Buffer, file_path: path})
      uri = Minga.LSP.SyncServer.path_to_uri(path)

      Diagnostics.publish(s, :server_a, uri, [make_diag(line: 2, message: "late")])
      Diagnostics.publish(s, :server_b, uri, [make_diag(line: 0, message: "early")])

      assert ["early", "late"] = s |> Diagnostics.for_buffer(buffer) |> Enum.map(& &1.message)
    end

    test "returns [] for a buffer without a file path, even when other files have diagnostics", %{
      server: s
    } do
      buffer = start_supervised!({Minga.Buffer, content: "scratch"})
      Diagnostics.publish(s, :server_a, @uri, [make_diag()])

      assert Diagnostics.for_buffer(s, buffer) == []
    end

    test "returns [] for a file-backed buffer with no published diagnostics", %{
      server: s,
      path: path
    } do
      buffer = start_supervised!({Minga.Buffer, file_path: path})
      Diagnostics.publish(s, :server_a, @uri, [make_diag()])

      assert Diagnostics.for_buffer(s, buffer) == []
    end
  end
end
