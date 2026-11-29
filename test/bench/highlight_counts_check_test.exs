Code.require_file("../../bench/highlight_counts_check.exs", __DIR__)

defmodule Minga.Bench.HighlightCountsCheckTest do
  use ExUnit.Case, async: true

  alias Minga.Bench.HighlightCountsCheck

  @budgets %{
    "highlight_counts" => %{
      "budgets" => %{
        "editor.*.*.*.full_hydrations" => 0,
        "editor.elixir_7000.*.middle.rows_emitted" => 2,
        "parser.elixir_7000.middle.highlights.captures" => 96_811
      }
    }
  }

  @baseline %{
    "fixtures" => %{"elixir_7000" => "abc", "go_200" => "def"},
    "counts" => %{
      "editor.elixir_7000.nowrap.middle.full_hydrations" => 0,
      "editor.elixir_7000.nowrap.middle.rows_emitted" => 2,
      "parser.elixir_7000.middle.highlights.captures" => 96_811
    }
  }

  test "a run that matches the baseline and its budgets passes" do
    assert %{failures: [], notes: []} = check([run()])
  end

  test "a record whose repetitions disagreed fails" do
    unstable = update_in(run(), ["editor"], fn [record] -> [%{record | "stable" => false}] end)

    assert [failure] = check([unstable]).failures
    assert failure =~ "[unstable] editor elixir_7000/nowrap/middle"
  end

  test "a record measured once fails, because its stability was never tested" do
    once = update_in(run(), ["editor"], fn [record] -> [%{record | "reps" => 1}] end)
    assert [failure] = check([once]).failures
    assert failure =~ "measured 1 time(s)"

    once = update_in(run(), ["parser"], fn [record] -> [%{record | "iterations" => 1}] end)
    assert [failure] = check([once]).failures
    assert failure =~ "[unstable] parser elixir_7000/-/middle"
  end

  test "runs that disagree on a count fail" do
    other = put_in(run(), ["gated", "editor.elixir_7000.nowrap.middle.rows_emitted"], 1)
    assert [failure | _] = check([run(), other]).failures
    assert failure =~ "[unstable] editor.elixir_7000.nowrap.middle.rows_emitted: [2, 1]"
  end

  test "a baseline count missing from the run fails" do
    missing =
      update_in(
        run(),
        ["gated"],
        &Map.delete(&1, "parser.elixir_7000.middle.highlights.captures")
      )

    failures = check([missing]).failures
    assert Enum.any?(failures, &(&1 =~ "[missing] parser.elixir_7000.middle.highlights.captures"))
  end

  test "a baseline fixture missing from the run, an empty fixtures map, or a different digest fails" do
    missing = update_in(run(), ["fixtures"], &Map.delete(&1, "go_200"))
    assert ["[fixture] go_200 is in the baseline but not in run"] = check([missing]).failures

    empty = put_in(run(), ["fixtures"], %{})
    assert [_one, _other] = check([empty]).failures

    changed = put_in(run(), ["fixtures", "go_200", "sha256"], "other")
    assert [failure] = check([changed]).failures
    assert failure =~ "[fixture] go_200 in run has no digest or is not the fixture"

    no_digest = put_in(run(), ["fixtures", "go_200"], %{})
    assert [_failure] = check([no_digest]).failures
  end

  test "a count that reads 0 against a nonzero baseline fails, even within budget" do
    zeroed = put_in(run(), ["gated", "editor.elixir_7000.nowrap.middle.rows_emitted"], 0)

    assert [failure] = check([zeroed]).failures

    assert failure =~
             "[zero] editor.elixir_7000.nowrap.middle.rows_emitted is 0 but 2 in the baseline"
  end

  test "a count above its budget fails and a nonzero change within budget is a note" do
    over = put_in(run(), ["gated", "parser.elixir_7000.middle.highlights.captures"], 96_812)
    assert [failure] = check([over]).failures
    assert failure =~ "exceeds its budget 96811"

    under = put_in(run(), ["gated", "editor.elixir_7000.nowrap.middle.rows_emitted"], 1)
    assert %{failures: [], notes: [note]} = check([under])
    assert note =~ "2 in the baseline, 1 now"
  end

  test "a count without a budget and a budget without a count both fail" do
    extra = put_in(run(), ["gated", "editor.go_200.nowrap.middle.rows_emitted"], 2)

    assert ["[count] editor.go_200.nowrap.middle.rows_emitted has no budget" <> _] =
             check([extra]).failures

    budgets =
      put_in(@budgets, ["highlight_counts", "budgets", "parser.go_7000.*.symbols.captures"], 1)

    assert ["[count] budget parser.go_7000.*.symbols.captures matches no count" <> _] =
             HighlightCountsCheck.evaluate([{"run", run()}], budgets, @baseline).failures
  end

  defp check(runs) do
    runs
    |> Enum.map(&{"run", &1})
    |> HighlightCountsCheck.evaluate(@budgets, @baseline)
  end

  defp run do
    %{
      "fixtures" => %{"elixir_7000" => %{"sha256" => "abc"}, "go_200" => %{"sha256" => "def"}},
      "gated" => @baseline["counts"],
      "parser" => [
        %{"fixture" => "elixir_7000", "edit" => "middle", "iterations" => 5, "stable" => true}
      ],
      "editor" => [
        %{
          "fixture" => "elixir_7000",
          "wrap" => "nowrap",
          "edit" => "middle",
          "reps" => 2,
          "stable" => true
        }
      ]
    }
  end
end
