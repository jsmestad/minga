# Masked API-key entry walkthrough (#3450)

This covers local entry, Cancel and Save, not the full #3450 acceptance criteria. Use only synthetic values and send no provider requests; if the flow needs a real provider operation, stop and report that boundary.

1. In an isolated live workspace, start with an unsent draft holding a unique non-secret marker, a supported API-key provider, and a disposable credential store in a known state.
2. Run the flow on macOS and Go at normal and narrow widths, once with the keyboard and once with the pointer, resetting the store between runs. Open credential entry from the visible setup controls. The prompt and both actions should be reachable and typed text masked. Use a synthetic value that differs from the starting one so an unintended write shows up.
3. Cancel: enter the value and cancel. The prompt closes, the draft marker stays, the store is unchanged, and no turn or provider request starts.
4. Save: reopen, enter the value and save. You see a confirmation, the draft marker stays, only the intended provider entry changes, and no turn or provider request starts. Compare stored values without printing them.
5. Keep one result per frontend, width and input route, with only sanitized captures and boolean credential comparisons. Discard the isolated profile afterward.
