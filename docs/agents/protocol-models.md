# Protocol models

Some of Minga's protocols only break under one particular order of messages, crashes and restarts, which unit tests and driver runs rarely hit. For those protocols we keep a bounded TLA+ model under `specs/`. The TLC model checker explores every order of events within the model's bounds and, when a rule can be broken, prints the exact sequence of steps that breaks it.

A model checks the design, not the code. That is why each model maps every one of its actions to the BEAM, Swift and Go functions that perform it, in a comment table at the top of the `.tla` file, so a reader can hold the two side by side.

## When to update a model

A pull request that changes one of these protocols updates its model in the same pull request. Each model lists the source files it describes in its `sources.txt`, and CI runs the model whenever one of them changes. A pull request that changes a listed file must leave the model true: either the change keeps the protocol as the model describes it, or the pull request updates the model too.

| Protocol | Model | Contract |
| --- | --- | --- |
| Frame transactions, acknowledgements, rejections, keyframe recovery and frontend output back-pressure | `specs/frame-protocol/` | `docs/PROTOCOL.md`, "Frame Transactions" |

"Changes the protocol" means it changes what a message carries, when a party sends or accepts one, what state a crash or restart resets, or a check that decides whether a status is current. A refactor that keeps all of that the same leaves the model alone. If the code and the model disagree, one of them is wrong, so find out which before you merge.

When you change the model, keep the action table at the top of the `.tla` file pointing at the code that performs each action.

## How to run a model

`scripts/tlc` needs only Java 11 or newer. It downloads a pinned `tla2tools.jar` once into `${XDG_CACHE_HOME:-$HOME/.cache}/minga/tla/`, checks its SHA-256, and keeps TLC's working files in a temporary directory.

```bash
scripts/tlc frame-protocol            # the main config, which must pass
scripts/tlc frame-protocol --bugs     # every reintroduced historical bug, each of which must fail
scripts/tlc frame-protocol --config specs/frame-protocol/variants/back-pressure-4695.cfg
scripts/tlc --all                     # both, for every model under specs/
scripts/tlc --models frame-protocol   # both, for the named models
```

`TLC_WORKERS` sets the worker count (the default is one per core) and `TLC_JAVA_OPTS` passes JVM options.

CI runs the "TLA+ models" job on Linux. It checks a model when anything in its `specs/<protocol>/` directory changes or when a file its `sources.txt` lists changes (`scripts/tlc --models <affected>`), and every model when `scripts/tlc` or the workflow changes and every night (`scripts/tlc --all`). The job also fails if a `sources.txt` pattern no longer matches any tracked file, so a rename cannot quietly stop a model from running. The job needs no macOS runner, and a full check must stay under 5 minutes on a Linux runner. If a change makes the model too slow, say which part of the protocol drives the size rather than cutting the bounds until it passes.

## The layout every model follows

- Each model lives in `specs/<protocol>/`, where `<protocol>` is a lowercase, hyphenated name. The main module is `<Name>.tla`, and `<Name>.cfg` next to it describes today's design and must pass.
- `specs/<protocol>/sources.txt` lists the source files the model describes, one glob per line, relative to the repository root, with `#` comments. The globs follow Python's `fnmatch`, where `*` also matches `/`, so `dir/**` covers everything below `dir`. Keep it in step with the action table in the `.tla` file: every file the table names belongs in the list.
- Each reintroduced historical bug is a `specs/<protocol>/bugs/<bug-name>.cfg`, usually named after its issue (`3274-renderer-restart-reuses-generation.cfg`). It sets the constants that switch the bug back on in the model. TLC must fail on it with an invariant, action property or temporal property violation. `scripts/tlc --bugs` fails if a bug config passes or fails for any other reason, such as a parse or configuration error, so a bug config cannot silently stop testing anything.
- A config for a design that is still in review, or one that shows a finding the owner has not decided on, goes in `variants/` or `findings/`. CI does not run those; `scripts/tlc <protocol> --config <file>` does.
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
