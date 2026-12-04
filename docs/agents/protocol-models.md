# Protocol models

Some of Minga's protocols only break under one particular order of messages, crashes and restarts, which unit tests and driver runs rarely hit. For those protocols we keep a bounded TLA+ model under `specs/`. The TLC model checker explores every order of events within the model's bounds and, when a rule can be broken, prints the exact sequence of steps that breaks it.

A model checks the design, not the code. That is why each model maps every one of its actions to the BEAM, Swift and Go functions that perform it, in a comment table at the top of the `.tla` file, so a reader can hold the two side by side.

## When to update a model

A pull request that changes one of these protocols updates its model in the same pull request. Each model lists the source files it describes in its `sources.txt`, and CI selects the model whenever one of them changes. A model whose own files have not changed reuses main's existing proof (see below), so CI does not tell you the model is out of date; keeping it true is the author's job. A pull request that changes a listed file must leave the model true: either the change keeps the protocol as the model describes it, or the pull request updates the model too.

| Protocol | Model | Contract |
| --- | --- | --- |
| Frame transactions, acknowledgements, rejections, keyframe recovery and frontend output back-pressure | `specs/frame-protocol/` | `docs/PROTOCOL.md`, "Frame Transactions" |
| Live agent edits: the buffer call, parked requests, stop, keep and reject, and the checkpoint record | `specs/live-edits/` | `docs/adr/0012-live-edits.md`, decisions 4 to 8 and 12 |

"Changes the protocol" means it changes what a message carries, when a party sends or accepts one, what state a crash or restart resets, or a check that decides whether a status is current. A refactor that keeps all of that the same leaves the model alone. If the code and the model disagree, one of them is wrong, so find out which before you merge.

When you change the model, keep the action table at the top of the `.tla` file pointing at the code that performs each action.

## How to run a model

`scripts/tlc` needs only Java 11 or newer. It downloads a pinned `tla2tools.jar` once into `${XDG_CACHE_HOME:-$HOME/.cache}/minga/tla/`, checks its SHA-256, and keeps TLC's working files in a temporary directory.

```bash
scripts/tlc frame-protocol            # the main config and every checks/*.cfg, each of which must pass
scripts/tlc frame-protocol --bugs     # every reintroduced historical bug, each of which must fail as its expect line says
scripts/tlc frame-protocol --findings # every known problem in today's design, the same way
scripts/tlc frame-protocol --config specs/frame-protocol/variants/back-pressure-4695.cfg
scripts/tlc --all                     # both, for every model under specs/
scripts/tlc --models frame-protocol   # both, for the named models
```

`TLC_WORKERS` sets the worker count (the default is one per core) and `TLC_JAVA_OPTS` passes JVM options.

CI runs the "TLA+ models" job on Linux. It checks a model when anything in its `specs/<protocol>/` directory changes or when a file its `sources.txt` lists changes (`scripts/tlc --models <affected>`), and every model when `scripts/tlc` or the workflow changes and every night (`scripts/tlc --all`). The job also fails if a `sources.txt` pattern no longer matches any tracked file, so a rename cannot quietly stop a model from running. The job needs no macOS runner. Each must-pass config, the main `<Name>.cfg` and every `checks/*.cfg`, must finish in under 5 minutes on a Linux runner. If a change makes one too slow, split it into `checks/` slices that together cover the same runs, or say which part of the protocol drives the size, rather than cutting the bounds until it passes.

A selected model is not checked again when main's CI has already proved it on the same input. TLC's result depends only on the model's tracked files under `specs/<protocol>/`, on `scripts/tlc` (which pins the TLA+ version and the jar's checksum), on `scripts/tla_results.py` and the `tla-models` job that run it, and on the Java major version, so `scripts/tla_results.py` hashes those into a fingerprint. When the job succeeds on `main` (a push or the nightly), it saves a record per model in the Actions cache: the fingerprint, the Java version, the commit, the run that proved it and every PASS line. A record is written only when the log has exactly one PASS line for each of the model's configs. Pull requests never write records. A later run reuses a record only after checking it: the GitHub API must show that the named run is a `ci.yml` push or nightly run of this repository for the named commit, that the commit is on `main`, and that the run's "TLA+ models" job succeeded, and the model's fingerprint at that commit, computed from git, must equal the fingerprint now. So a stale or forged cache entry can only claim something true. The job log names each reused model and links the run that proved it, and anything that fails a check means the model runs. The nightly run ignores recorded results and checks every model.

## The layout every model follows

- Each model lives in `specs/<protocol>/`, where `<protocol>` is a lowercase, hyphenated name. The main module is `<Name>.tla`, and `<Name>.cfg` next to it describes today's design and must pass.
- `specs/<protocol>/sources.txt` lists the source files the model describes, one glob per line, relative to the repository root, with `#` comments. The globs follow Python's `fnmatch`, where `*` also matches `/`, so `dir/**` covers everything below `dir`. Keep it in step with the action table in the `.tla` file: every file the table names belongs in the list.
- `checks/` holds more configs that must pass, for a model too big to check in one config within the time limit. Each `specs/<protocol>/checks/<slice>.cfg` checks one slice of the bounds (for example crashes without review commands), and `scripts/tlc <protocol>` runs every one after the main config. Say in each config's comment which slice it covers and why the slices together cover every run, and keep each under the same 5-minute budget as the main config.
- `bugs/` holds reintroduced historical bugs, one `specs/<protocol>/bugs/<bug-name>.cfg` each, usually named after its issue (`3274-renderer-restart-reuses-generation.cfg`). It sets the constants that switch the bug back on in the model.
- `findings/` holds known problems in today's design that the model found and the owner has not fixed yet, one `specs/<protocol>/findings/<name>.cfg` each. They are expected to fail until the problem is fixed.
- Every config in `bugs/` and `findings/` carries a line `\* expect: <InvariantOrPropertyName>`, naming the one invariant or property it must violate. `scripts/tlc` runs both folders (`--bugs`, `--findings`, and as part of `--models` and `--all`) and fails a config that has no expect line, passes, or fails for any other reason, such as a different property, a parse error or a configuration error. So a bug config cannot quietly start failing for the wrong reason. TLC does not name the temporal property it violated (for example `Progress`), so a config that expects one must list only that property under `PROPERTIES`.
- A finding that starts passing fails CI with a message that the problem looks fixed. When that happens, move its rule into the main config (switch the fixed behavior on there) and delete the finding.
- `variants/` holds configs for a design that is still in review, such as an open pull request's rule. CI does not run them; `scripts/tlc <protocol> --config <file>` does.
- PlusCal is fine. Commit the translated TLA+ alongside the algorithm. `scripts/tlc` runs the PlusCal translator on a temporary copy and fails if the committed translation is stale.

## How to read a counterexample

When a property fails, TLC prints `Error: Invariant <name> is violated` (or `Action property`, or `Temporal properties were violated`) followed by the behavior that breaks it, one numbered state at a time. Each state after the first names the action that produced it, such as `<RendererReceive line 361, col 5 ...>`, and lists every variable.

Most of a state does not change from one step to the next, so read the trace as a diff: for each step, note the action and the few variables that changed. The action names match the table at the top of the model, which tells you which function in the code takes that step.

A liveness failure (`Progress`, for example) ends with `Back to state N` or `Stuttering`. That means the behavior loops from state N forever, or stops, without ever reaching the promised condition. Look at what the loop keeps doing: a recovery that restarts itself, or a process waiting for a message that cannot arrive.

Then check the trace against the code. Either the code really can do this, which is a bug to report to the protocol's owner, or the model allows something the code cannot do, which is a modelling mistake to fix in the model. Record which it was in the pull request.

## The frame protocol model

`specs/frame-protocol/FrameProtocol.tla` covers the frame transaction protocol: the renderer's single frame credit and recovery generation, the frontend manager's admission and acknowledgement watermarks and output back-pressure, and the macOS and Go TUI frontends' staging and committed watermarks. Its bounds are three render intents and two faults (crashes, reconnects, stalls, spurious timeouts, decode failures, manual retries). It checks:

- `BaseIsApplied` and `NoWrongBase`: the BEAM only builds deltas on a frame the frontend applied with the content the BEAM expects.
- `IdentityMovesForward`: frame identities on one connection never move back.
- `OnlyMatchingAppliedAdvances`, `StaleStatusIsInert` and `RecoveryClearsOnKeyframeAck`: only a matching `frame_applied` advances the base or returns the credit; any other status changes nothing; recovery clears only when the keyframe's matching status arrives.
- `NoRecoveryLoop` and `Progress`: recovery always ends, and once faults and intents stop, the frontend shows the latest intent and the BEAM knows it.

`SlowReaderKeepsConnection` (a stall alone never ends the connection) is the back-pressure rule from #4666 and #4695. Today's design fails it by design, so only `variants/back-pressure-4695.cfg` checks it, with `SlowReaderIsBackPressure = TRUE`. When #4695 merges, set that constant in the main config, add the property there, and turn today's behavior into a bug config.
