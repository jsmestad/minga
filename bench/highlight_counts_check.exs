defmodule Minga.Bench.HighlightCountsCheck do
  @moduledoc """
  The count gate of `bench/check_latency_budgets.exs` for `bench/highlight_pipeline.exs` results (#4472).

  Counts gate, times inform. A gated count is deterministic for a commit, so the gate is exact:

    * every run passed with `--highlight-counts` must report the same value for every gated count, or the count
      is not a gate and the check fails;
    * every gated count must match a budget pattern in the `highlight_counts.budgets` section of
      `bench/latency_budgets.json`, and every budget pattern must match at least one count, so a count can
      neither escape its budget nor disappear silently;
    * a count above its budget fails;
    * each fixture's SHA-256 must equal the one in `bench/baselines/highlight_counts.json`, because a counts
      baseline is only meaningful for the bytes it was measured on.

  A count that differs from the baseline but stays within budget is reported, not failed. A budget pattern may
  use `*` for one dotted segment, as in `editor.*.*.*.full_hydrations`.
  """

  @typedoc "A gate failure or a note, ready to print."
  @type finding :: String.t()

  @doc "Checks the runs at `paths`. Returns the failures and the notes."
  @spec check([Path.t()], map(), map()) :: %{failures: [finding()], notes: [finding()]}
  def check(paths, budgets, baseline) do
    runs = Enum.map(paths, fn path -> {path, path |> File.read!() |> JSON.decode!()} end)
    patterns = budgets |> Map.get("highlight_counts", %{}) |> Map.get("budgets", %{})

    {counts, unstable} = merge_runs(runs)

    failures =
      unstable ++
        fixture_failures(runs, Map.get(baseline, "fixtures", %{})) ++
        budget_failures(counts, patterns) ++
        unbudgeted(counts, patterns) ++ unmatched(counts, patterns)

    %{failures: failures, notes: baseline_notes(counts, Map.get(baseline, "counts", %{}))}
  end

  defp merge_runs([{_path, first} | _rest] = runs) do
    counts = Map.get(first, "gated", %{})

    unstable =
      for {name, value} <- Enum.sort(counts),
          values = Enum.map(runs, fn {_path, run} -> get_in(run, ["gated", name]) end),
          Enum.uniq(values) != [value] do
        "[unstable] #{name}: #{inspect(values)} across #{length(runs)} runs; a count that varies is not a gate"
      end

    {counts, unstable}
  end

  defp fixture_failures(runs, expected) do
    for {path, run} <- runs,
        {name, sha} <- Enum.sort(Map.get(run, "fixtures", %{})),
        Map.has_key?(expected, name),
        sha["sha256"] != expected[name] do
      "[fixture] #{name} in #{path} is not the fixture the baseline was measured on; " <>
        "regenerate the baseline with --update-baseline and give the reason in the pull request"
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
