# Run the visual review

Visual review is a look-back that compares frames from a local Storyboard run with their design boards. It catches what measurements miss, such as a surface that passes the layout audit and still reads badly, or that tells a different story on each frontend.

## When it runs

Run it when the owner asks, or when the last pull request of a major ticket or epic has merged, over the scenarios that ticket touched. Use a local Storyboard run at the revision that shipped the change. Each finding is either fixed in a pull request that closes the ticket it belongs to, or dropped. Nothing is filed as a follow-up.

## 1. Gather the inputs

From the repository root on a Mac, run [Storyboard](../design/storyboard.md#run-storyboard-on-a-mac) and prepare the frames and boards. The inputs command uses headless Google Chrome. Set `CHROME` to the executable path if Chrome is installed outside `/Applications`.

```bash
scripts/check_storyboard
python3 design/tools/storyboard/review.py inputs --storyboard _build/storyboard --out /tmp/visual-review --scenario edit.plain
```

Replace `edit.plain` with a scenario from the change and repeat `--scenario` to include more. Omit the option to review every built scenario. The command writes one folder per selected scenario with the captured macOS frames, PNGs drawn from the TUI grids, and the boards rendered in Chrome. It writes the list of scenarios and their files to `review.json`.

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

The command refuses a record that misses a reviewed scenario or one of the two verdicts, or that has more than one critic round. Running the review again replaces the comment instead of adding a new one. Review the frames that `review.json` lists for each scenario.

`comment` posts one "Visual review" comment with both reviewers' verdicts side by side, the critic's items, and the number of scenarios reviewed.

## 5. Act on the findings

Compare each finding with the scenario's design board. Fix the ones where the build is wrong against the board, in one pull request that closes the ticket the finding belongs to. Drop the rest. Never file a finding as a follow-up, a tracker entry or a new issue; if one needs a product decision, ask the owner.
