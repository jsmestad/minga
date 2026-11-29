defmodule Minga.Bench.HighlightCountsCheck do
  @moduledoc """
  The count gate of `bench/check_latency_budgets.exs` for `bench/highlight_pipeline.exs` results (#4472).

  Counts gate, times inform. A gated count is deterministic for a commit, so the gate is exact. The check fails
  when:

    * a parser or editor record reports `"stable": false` (its repetitions disagreed), or was measured fewer
      than twice, so its stability was never tested;
    * runs passed together report different values for a gated count;
    * a count or fixture named in `bench/baselines/highlight_counts.json` is missing from a run, or a fixture's
      SHA-256 is missing or differs, because a counts baseline is only meaningful for the bytes it was measured
      on;
    * a gated count is 0 where the baseline is not, which is what a renamed telemetry event or a removed
      counter looks like;
    * a gated count matches no budget pattern in the `highlight_counts.budgets` section of
      `bench/latency_budgets.json`, a budget pattern matches no count, or a count exceeds its budget.

  A nonzero count that differs from the baseline but stays within budget is reported, not failed. A budget
  pattern may use `*` for one dotted segment, as in `editor.*.*.*.full_hydrations`.
  """

  @typedoc "A gate failure or a note, ready to print."
  @type finding :: String.t()

  @typedoc "One decoded run and the label its findings use, usually its path."
  @type run :: {String.t(), map()}

  @doc "Checks the runs at `paths`. Returns the failures and the notes."
  @spec check([Path.t()], map(), map()) :: %{failures: [finding()], notes: [finding()]}
  def check(paths, budgets, baseline) do
    paths
    |> Enum.map(fn path -> {path, path |> File.read!() |> JSON.decode!()} end)
    |> evaluate(budgets, baseline)
  end

  @doc "Checks decoded runs against the budgets and the baseline. Pure, so it is tested directly."
  @spec evaluate([run()], map(), map()) :: %{failures: [finding()], notes: [finding()]}
  def evaluate([{_label, first} | _rest] = runs, budgets, baseline) do
    patterns = budgets |> Map.get("highlight_counts", %{}) |> Map.get("budgets", %{})
    baseline_counts = Map.get(baseline, "counts", %{})
    counts = Map.get(first, "gated", %{})

    failures =
      unstable_records(runs) ++
        varying_counts(runs, counts) ++
        missing_counts(runs, baseline_counts) ++
        fixture_failures(runs, Map.get(baseline, "fixtures", %{})) ++
        zeroed_counts(counts, baseline_counts) ++
        unbudgeted(counts, patterns) ++
        unmatched(counts, patterns) ++
        budget_failures(counts, patterns)

    %{failures: failures, notes: baseline_notes(counts, baseline_counts)}
  end

  # A record's `stable` flag compares its own repetitions; with one repetition the flag proves nothing.
  defp unstable_records(runs) do
    for {label, run} <- runs,
        {layer, repetitions_key} <- [{"parser", "iterations"}, {"editor", "reps"}],
        record <- Map.get(run, layer, []),
        reason = instability(record, repetitions_key),
        reason != nil do
      "[unstable] #{layer} #{record_name(record)} in #{label}: #{reason}"
    end
  end

  defp instability(%{"stable" => false}, _key),
    do: "its repetitions counted different work; a count that varies is not a gate"

  defp instability(record, key) do
    case Map.get(record, key) do
      count when is_integer(count) and count >= 2 -> nil
      count -> "measured #{inspect(count)} time(s), so its stability was not tested"
    end
  end

  defp record_name(record),
    do: Enum.map_join(["fixture", "wrap", "edit"], "/", &Map.get(record, &1, "-"))

  defp varying_counts(runs, counts) do
    for {name, value} <- Enum.sort(counts),
        values = Enum.map(runs, fn {_label, run} -> get_in(run, ["gated", name]) end),
        Enum.uniq(values) != [value] do
      "[unstable] #{name}: #{inspect(values)} across #{length(runs)} runs; a count that varies is not a gate"
    end
  end

  defp missing_counts(runs, baseline_counts) do
    for {label, run} <- runs,
        name <- baseline_counts |> Map.keys() |> Enum.sort(),
        not Map.has_key?(Map.get(run, "gated", %{}), name) do
      "[missing] #{name} is in the baseline but not in #{label}"
    end
  end

  defp fixture_failures(runs, expected) do
    for {label, run} <- runs,
        {name, sha} <- Enum.sort(expected),
        failure = fixture_failure(get_in(run, ["fixtures", name]), name, sha, label),
        failure != nil do
      failure
    end
  end

  defp fixture_failure(nil, name, _sha, label),
    do: "[fixture] #{name} is in the baseline but not in #{label}"

  defp fixture_failure(%{"sha256" => sha}, _name, sha, _label), do: nil

  defp fixture_failure(_other, name, _sha, label) do
    "[fixture] #{name} in #{label} has no digest or is not the fixture the baseline was measured on; " <>
      "regenerate the baseline with --update-baseline and give the reason in the pull request"
  end

  defp zeroed_counts(counts, baseline_counts) do
    for {name, 0} <- Enum.sort(counts),
        Map.get(baseline_counts, name, 0) > 0 do
      "[zero] #{name} is 0 but #{baseline_counts[name]} in the baseline; " <>
        "a renamed event or a removed counter reads as 0"
    end
  end

  defp unbudgeted(counts, patterns) do
    for {name, _value} <- Enum.sort(counts),
        not Enum.any?(Map.keys(patterns), &matches?(&1, name)) do
      "[count] #{name} has no budget in bench/latency_budgets.json"
    end
  end

  defp unmatched(counts, patterns) do
    for pattern <- patterns |> Map.keys() |> Enum.sort(),
        not Enum.any?(Map.keys(counts), &matches?(pattern, &1)) do
      "[count] budget #{pattern} matches no count in the run; was a gated count removed?"
    end
  end

  defp budget_failures(counts, patterns) do
    for {name, value} <- Enum.sort(counts),
        {pattern, budget} <- Enum.sort(patterns),
        matches?(pattern, name),
        value > budget do
      "[count] #{name}: #{value} exceeds its budget #{budget} (#{pattern})"
    end
  end

  defp baseline_notes(counts, baseline) do
    for {name, value} <- Enum.sort(counts),
        Map.has_key?(baseline, name),
        baseline[name] != value do
      "#{name}: #{baseline[name]} in the baseline, #{value} now"
    end
  end

  @doc "Whether a dotted budget pattern matches a count name; `*` matches one segment."
  @spec matches?(String.t(), String.t()) :: boolean()
  def matches?(pattern, name) do
    pattern_segments = String.split(pattern, ".")
    name_segments = String.split(name, ".")

    length(pattern_segments) == length(name_segments) and
      Enum.all?(Enum.zip(pattern_segments, name_segments), fn {p, n} -> p == "*" or p == n end)
  end
end
