# Run the visual review

Visual review is a look-back, not a step on every pull request. Per-PR review on slow, shared CI turned small UI changes into long polish loops. The scenarios have design boards to compare against, so the review runs later, on `main`, and compares what shipped with the boards. The review is done by agents and never blocks a merge: the hard gates decide that (see [Renders and baselines](../design/storyboard.md#renders-and-baselines)). It exists to catch what measurements miss, a surface that passes the layout audit and still reads badly, or that tells a different story on each frontend.

## When it runs

Run it when the owner asks, or when the last pull request of a major ticket or epic has merged, over the scenarios that ticket touched. Use the latest CI run on `main` as the input. Each finding is either fixed in a pull request that closes the ticket it belongs to, or dropped. Nothing is filed as a follow-up.

## 1. Gather the inputs

```bash
python3 design/tools/storyboard/review.py inputs --run <ci-run-id> --out /tmp/visual-review
```

This downloads the run's storyboard artifacts and writes one folder per changed scenario: every selected frame as a PNG (TUI frames are drawn from their text grid and colours), the scenario's boards rendered with headless Chrome, and `review.json`, which lists them. Pass `--all` instead of relying on the diff to review every built scenario, for example the first renders of a new set of scenarios. The number of scenarios it prints is the review's cost: reviewers and the critic only ever see changed scenarios.

## 2. Two independent reviewers

Start two reviewer agents in parallel, each in a fresh context, with no access to each other's output. Give each:

- `review.json` and the scenario folders;
- [the rubric](../design/visual_rubric.md) and [anatomy.md](../design/anatomy.md);
- the instruction to return one JSON object per scenario: `{"scenario", "reviewer", "verdict": "pass" | "concern", "notes"}`, naming frontend, theme, size, part and rubric question in the notes.

The reviewers check structure against the board and polish against anatomy, and nothing else. They do not see the pull request's discussion, so their verdicts are not anchored on the implementer's.

## 3. The polish critic, one round

Then start a critic agent, also fresh, without the reviewers' verdicts. Give it the same frames, anatomy.md, the rubric's quality bar (the surfaces and Human Interface Guidelines sections it names), and ask for `{"scenario", "part", "issue", "suggested"}` items. The critic runs once; there is no second round.

## 4. Record the verdicts

Write the review record (the format is at the top of `review.py`), then post it on the pull request that closed the ticket:

```bash
python3 design/tools/storyboard/review.py comment --pr <number> --record record.json --review /tmp/visual-review/review.json
```

The command refuses a record that misses a reviewed scenario or one of the two verdicts, or that has more than one critic round. Running the review again replaces the comment instead of adding a new one. When the run has no macOS renders, `review.json` says so, and the reviewers judge the TUI frames alone.

`comment` posts one "Visual review" comment with both reviewers' verdicts side by side, the critic's items, and the number of scenarios reviewed.

## 5. Act on the findings

Compare each finding with the scenario's design board. Fix the ones where the build is wrong against the board, in one pull request that closes the ticket the finding belongs to. Drop the rest. Never file a finding as a follow-up, a tracker entry or a new issue; if one needs a product decision, ask the owner.
