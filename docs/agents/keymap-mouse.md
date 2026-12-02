# Keymap and Mouse Details

Rationale and mechanics behind the keymap rules in `AGENTS.md`, the key grammar, and mouse support requirements.

## Why flat over composed

Emacs's keymap hierarchy is powerful but opaque. With 15 minor mode keymaps stacked, "why doesn't my keybinding work?" requires mentally simulating the entire stack. Neovim's ecosystem moved away from this toward explicit which-key registration because debuggability matters more than automatic composition. Minga makes the same bet: a slightly less flexible system that's transparent beats a powerful system that's invisible.

The tradeoff: scopes can't automatically inherit bindings from a parent scope. If the agent scope needs the same SPC leader keys as the editor scope, those bindings come in through a shared group, not through implicit fallback. The bulk registration helper makes this low-cost. The payoff: you can read one scope module and know exactly what keys do in that context. No surprises from implicit composition.

## What this means in practice

- **Adding a new keybinding:** Add it to the scope trie where it should be active. If it should work in multiple scopes, add it to a shared binding group.
- **Adding a new command:** Register it in the command provider. Bind it in the appropriate scope trie. Don't add context guards inside the command function.
- **Adding a new scope:** Create a new `Minga.Keymap.Scope.*` module implementing the `Minga.Keymap.Scope` behaviour. Declare its tries. Include shared groups for common bindings. Register it in `@builtin_scopes` in `lib/minga/keymap/scope.ex`.
- **Debugging "key does nothing":** Look at the active scope module's trie for that vim state. If the key isn't there, it's not bound. No need to trace through handler stacks or check command guards.

## Key grammar

Every built-in binding follows six rules (design principle 11):

1. **Mnemonic leader sequences first:** `SPC` + which-key group letter + action letter. Match Doom where Doom has a binding, and record each match or deliberate divergence in `test/fixtures/keymap/doom_conventions.tsv`.
2. **Vim grammar inside buffers.** Printable keys in a Vim normal state keep their Vim meaning.
3. **Single mnemonic letters only in special buffers** (conversation navigation, file tree, git status), never where letters type text.
4. **Modifiers only where letters must type text, and only established conventions:** ⌃J/⌃K list movement, ⌃V/⌃T/⌃Q in pickers, ⌥↩ in the composer, ⌃\ ⌃N to leave the terminal, ⌃. for the act menu. Never bind ⌃A ⌃E ⌃H ⌃W ⌃U ⌃K in a prompt, insert state, or the composer, except for list movement.
5. **macOS platform keys** (⌘S ⌘Z ⌘W ⌘Q ⌘. ⌘1 to ⌘4 ⌘[ ⌘], and ⌘↩ in the composer only) only as aliases of a binding without modifiers.
6. **Never** three-modifier chords, two of ⌃ ⌥ ⌘ together (⌃⌘, ⌥⌘, ⌃⌥), or function keys.

Also: one key has one meaning per scope, vim state and overlay (a focused Diff Review is its own context, see `docs/design/keys.md`), a command sits on two leader keys only when one is a declared alias, and every leader binding lives under a declared which-key group.

`test/minga/keymap/grammar_test.exs` enforces these rules with named rule ids through the pure classifier in `test/support/key_grammar.ex`, which also holds the rule 4 and 5 allow-lists and the leader aliases. Violations that existed when the guard landed are listed in `test/fixtures/keymap/grammar_baseline.tsv`. **Never add baseline rows;** fix the binding instead. When you fix a listed violation, remove its row: the test fails on stale rows.

## Mouse Support (first-class citizen)

Mouse support is not optional or secondary to keyboard input. Minga ships multiple frontends (macOS GUI via Swift/Metal, TUI via Go/Bubble Tea, Linux GUI via GTK4 planned), and all must handle mouse interactions properly. The bar is **Doom Emacs**: if Doom supports a mouse interaction, Minga should too.

### Architecture

Mouse events flow through the same protocol as keyboard events. Frontends encode wheel, divider, and other non-text mouse events as `mouse_event` messages (opcode `0x04`) with row, col, button, modifiers, event type, and click count. The BEAM decodes them in `MingaEditor.Frontend.Protocol` and dispatches them through `MingaEditor.Input.Router.dispatch_mouse/7`, which preserves active drag/resize ownership in `MingaEditor.Mouse.handle/7` or routes ordinary events through `MingaEditor.FocusTree` node bubbling. Editor body clicks and drags use presentation-aware `editor_text_event` messages and `MingaEditor.Mouse.handle_text_event/3`.

Key rules for mouse work:

1. **Mouse events must flow through `MingaEditor.Input.Router.dispatch_mouse/7` and the `MingaEditor.FocusTree` hit path for initial clicks, wheels, and ordinary routed events.** Active editor drag/release and resize drag/release keep their direct `MingaEditor.Mouse.handle/7` ownership so an in-progress drag is not retargeted. The file tree, picker, completion menu, and agent panel all need to intercept clicks in their regions. Add `handle_mouse_at_node/8` or legacy `handle_mouse/7` callbacks to `Input.Handler` implementations when building mouse-interactive UI components.

2. **Always pass modifiers through.** The `Editor.handle_info` clause for mouse events must pass modifiers to the mouse handler. Modifier+click combinations (Shift+click, Cmd+click, Ctrl+click) are meaningful interactions, not noise to discard.

3. **Use `MingaEditor.FocusTree` node context for routed surface hits and `Layout.get(state)` rects for surface-local geometry.** Every UI region has a computed rect from `MingaEditor.Layout`. Node-aware mouse handlers receive the hit node from `Input.Router`; once inside a surface, handlers may interpret local regions such as gutters, prompt bands, or modeline segments from the current layout. Never hardcode pixel/cell offsets.

4. **GUI and TUI may diverge on capture, but the BEAM handler is shared.** The Swift GUI captures `NSEvent.clickCount` natively. The Go TUI sends a click count of one, and the BEAM detects repeated clicks using timing and semantic target identity. The BEAM handler applies the same editing operations for both frontends.

5. **When adding new clickable UI elements** (panels, popups, modeline segments), always add mouse interaction alongside keyboard interaction. Don't ship a keyboard-only UI and plan to "add mouse later." Mouse is not a follow-up.

### Reference: what Doom Emacs supports

Use this as the minimum bar. If Doom does it, we should do it:

- Left click to position cursor
- Click + drag for visual selection
- Double-click to select word
- Triple-click to select line
- Scroll wheel (vertical)
- Middle-click paste
- File tree clicking (treemacs)
- Modeline segment clicking (doom-modeline)
- Shift+click to extend selection
- GUI: hover tooltips for diagnostics and LSP hover
- GUI: Cmd+click go-to-definition
- GUI: right-click context menu
- GUI: smooth trackpad scrolling
