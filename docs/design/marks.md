# Marks

Two marks make Minga look like Minga. Both come from the band in the app icon. Fonts and themes belong to the user, so identity lives in these shapes, in the colour roles below, and in the voice, not in a typeface.

- **The twist** says where Minga's work is in your text.
- **The orbit** says what Minga is doing.

Use the exact shapes in [`marks/`](https://github.com/getminga/minga/tree/main/docs/design/marks). Do not redraw them by hand; drift starts there.

## Colour roles

Each colour is a theme role, and each role means one thing. Themes choose the values; they never change the meanings. The full list of roles, where each lives in `MingaEditor.UI.Theme`, and how the reference themes fill them is in [themes.md](themes.md). The hex values below are examples from the default theme, Catppuccin Frappé. The SVGs in [`marks/`](https://github.com/getminga/minga/tree/main/docs/design/marks) carry the design canvas's placeholder colours; a frontend takes the shapes from them and the colours from the theme.

| Role | Means | catppuccin_frappe (default) |
|---|---|---|
| you | Your edits, your cursor, your messages | `#8CAAEE` |
| minga | Minga, its cursor, its changes, the light twist strand | `#CA9EE6` |
| minga_shade | The twist's shade strand (derived: minga mixed over the background) | derived |
| you_shade | Your opposite strand inside Minga's twist | derived |
| minga_kept | The dim strand of a kept Minga change | derived |
| needs_you | Only "Minga needs you" | `#EF9F76` |
| failure | Only errors and failed states | `#E78284` |
| done | Only completed states | `#A6D189` |
| warning | Only diagnostic warnings | `#E5C890` |
| selection | The focused list's selected row | system accent on macOS, `editor.selection_bg` in the TUI |

The needs-you colour is never a warning colour and never decorative. If something is in the needs-you colour, Minga is waiting for you.

## The twist

A ribbon of two strands in the gutter's authorship column, 10 pt wide, between the sign column and the text.

**Where.** The strands cross once, on the first line of a change. That crossing is the change's handle: click it for Keep, Reject, Show Diff and Open Conversation. The crossing is always on the first line, never centred, because the change grows while Minga writes and a handle must not move.

Pending edits from the same task on the same or consecutive source lines form one ribbon, even when the editor preserved unchanged bytes between edits. An untouched line, another task's pending edit, or a separate deletion anchor between the edits breaks the ribbon. The ribbon is one in-file navigation stop and counts as one change. Keep and Reject act on the whole history units represented by that ribbon, including any disjoint pieces of those units.

**Who.** Strand colours carry authorship. Minga's change pairs `minga` with `minga_shade`. When you edit inside it, the opposite strand takes `you_shade`. A strand outside Minga's change uses the full `you` role. The shaded strands contrast with the main strand, while kept ink contrasts with the code surface.

**Settled or not.**

| State | Drawing | File |
|---|---|---|
| Unreviewed, first line | two strands crossing | [`twist-head.svg`](marks/twist-head.svg) |
| Unreviewed, other lines | two parallel strands | [`twist-body.svg`](marks/twist-body.svg) |
| Unreviewed, last line | two strands with rounded ends | [`twist-last.svg`](marks/twist-last.svg) |
| Shared authorship | the opposite strand uses `you_shade` on your lines | [`twist-shared-body.svg`](marks/twist-shared-body.svg) |
| Kept | one thin strand in `minga_kept` until the next commit | [`twist-kept.svg`](marks/twist-kept.svg) |
| Rejected | gone with the text | |
| Current change while reviewing | head gets a soft halo in the minga role at about 18% (circle r=7) | |

Each line draws its own segment, so the ribbon stays aligned at any line height. The files use a 26 pt line; scale the height to the real line height and keep the crossing in the top 18 pt. The crossing gap is drawn in the code background colour (`#1e1f24` in the default theme). A single-line change uses the head shape with both strands ending at 21 pt.

**Only in the code gutter.** The twist marks a place in your text, so its crossing and continuing strands appear only in the code gutter. Lists, menus, popovers and headers never carry a ribbon: in a list where every row is Minga's change, the same mark on every row says nothing, and the header already names the source.

**Authorship strand in mixed lists.** A list that mixes sources, such as the switcher's Changed section (your edits and Minga's) or a quickfix list that combines search hits with Minga's changes, shows a thin authorship strand at each row's left edge: 2 pt on macOS, a one-cell bar in the TUI. The strand uses the minga role for Minga's rows and the you role for yours; rows from neither get nothing. A list whose rows all share one source carries no mark.

**Sticky twist.** When part of a long change is visible but its first line has scrolled above the viewport, the twist head pins to the top of the gutter column with a hairline shadow, like a sticky section header. It stays clickable and lets go when the change scrolls away.

**Small mark.** Lists, the switcher and menus use the head shape scaled to 10 × 14 pt, with the gap drawn in the surrounding background colour.

## The orbit

The orbit appears only while Minga is moving. When Minga stops, the orbit goes and the satellite remains, shaped by why it stopped. There are six state words and five shapes. The shapes differ without colour, so they work for colour-blind users and in 16-colour terminals. A state is always followed by its word, and the word is what tells Waiting and Stopped apart: they share the hollow dot. Which state an Agent status speaks as (thinking and running a tool are Working, a pending approval Needs you, an error Failed) is one table in `docs/design_tokens.toml`, generated for Elixir, Swift and Go, so every surface names a status with the same word.

| State | Shape | Word | File | TUI |
|---|---|---|---|---|
| Working | satellite running its orbit, trailing an arc; animated, static under Reduce Motion | "Working", or what it is doing | [`state-working.svg`](marks/state-working.svg) | `◐`, cycling `◐ ◓ ◑ ◒` |
| Needs you | dot with a soft halo, needs_you role | "Needs you" | [`state-needs-you.svg`](marks/state-needs-you.svg) | `◉` |
| Waiting | hollow dot, waiting role | "Waiting", with the reason and time, e.g. "rate limited, retry in 40 s" | [`state-waiting.svg`](marks/state-waiting.svg) | `○` |
| Stopped | hollow dot, the same shape as Waiting, waiting role | "Stopped". You stopped it; it waits for you to continue, not for anything outside | [`state-waiting.svg`](marks/state-waiting.svg) | `○` |
| Failed | diamond, failure role | "Failed", with the reason | [`state-failed.svg`](marks/state-failed.svg) | `◆` |
| Done | solid dot, done role | "Done" ("Passt." once, at completion) | [`state-done.svg`](marks/state-done.svg) | `●` |

## The gutter

One layout everywhere, left to right: line number, sign column (8 pt), authorship column (10 pt). The sign column holds Git signs and extension icons; diagnostics never take it (see [Diagnostics](#diagnostics)). The authorship column replaces a separate git gutter and answers one question: who wrote this line, and is it settled?

- Your uncommitted lines: one thin strand in the you role (1.5 pt, centred). Deleted lines: a small notch in the same role between lines.
- Minga's unreviewed lines: the twist ribbon.
- Kept Minga lines: one thin strand in the `minga_kept` role until commit.

## Folds

A closed fold should still read as code, and you should see at a glance where it hides lines and how to open it. So the header keeps its line, a small capsule stands in for the hidden lines, and the word that closes the fold stays after it:

```
30  ▸ def merge(edit_splices, changed_lines) do (⋯) end
37
```

The board [`Fold_Capsule`](https://github.com/getminga/minga/blob/main/design/boards/Fold_Capsule.dc.html) is the picture of this design on both frontends, with its motion and a table of every value and the code that owns it; start a change to folds there.

- **The capsule.** One unpainted cell after the line's text, then a midline ellipsis `⋯` with one padding cell on each side, on a tint: muted text (`text_muted`) mixed over the editor background at 30%. The ellipsis is primary text, and both frontends draw it as that glyph. On macOS the tint is a pill 0.62 of the row tall with fully rounded ends; in the terminal it is a tinted three-cell block. A decoration fold (an agent block, a collapsed region) has no line text, so its row starts with the capsule.
- **Hover on macOS.** While the pointer is over the pill, the pill lightens to muted text mixed over the editor background at 48%, and the pointer becomes a pointing hand. The frontend derives that tint from the pill's own colour and the background, so no theme slot or wire field carries it. Hover is local to the frontend: it ends when the pointer leaves the pill and when a fold starts to move, and a click still opens the fold through the BEAM as before. The terminal has no hover.
- **The closer.** When the fold's last line closes it, the header keeps that line's text after the capsule: one unpainted cell, then the closer in the closing line's own syntax colours (the default text colour when the line has none). The last line closes the fold when its text, trimmed of surrounding whitespace, is not empty, is at most 20 cells, holds no `⋯`, and the line starts with exactly the header line's indentation. It must also start with a closing token: a closing delimiter (`)`, `]`, `}`, a triple quote or `</`) or a closing word such as `end`, `fi`, `done` or `endif`. So `end`, `end)`, `};` and `</div>` close a fold, while a Python body, whose last line is indented deeper, a markdown section and plain text under a manual fold have no closer. A decoration fold never has one. Without a closer the header ends with the capsule.
- **The count.** Only a decoration fold shows how many lines it hides, one unpainted cell after its capsule, as plain upright text in `text_muted`: "6 lines" ("1 line" for one). A window fold's header shows no count, because its line, its closer and the jump in the line numbers already say what it hides; its row ends with the capsule or the closer. A decoration fold's row has no other text, so the count is what says what it holds.
- **The click.** A click anywhere from the capsule's first cell to the end of the row opens the fold, on both frontends, so a click on the closer, or on a decoration fold's count, opens it too. A click on the line's own text places the cursor there, as on any line. A drag, a modified click or a right-click on the capsule acts on the end of the line. The BEAM decides from the row it sent. A frontend finds the capsule only to draw it, to show its hover on macOS and to drop a gutter press on a capsule-first header while a fold is moving.
- **The gutter mark.** A solid `▸` on every closed fold. A solid `▾` on an open fold only on the cursor's line, so the gutter stays quiet; macOS also shows every `▾` while the pointer is over the gutter. Both marks are the same triangle, 0.36 of the row tall (on macOS `▾` is `▸` turned a quarter turn clockwise), in `gutter.fold_fg`, which every built-in theme keeps at 3:1 against the editor background and the cursor line. The gutter reads number, sign, fold mark on both frontends, so the mark is the gutter's column nearest the text and never touches a digit. On macOS the line number's padding cell sits between the digits and the sign, and the mark takes the last of the three sign-and-fold cells, the cell the BEAM's `fold_control` hit region names. The terminal spends the gutter's last cell on the padding before the text, where the twist draws, so its mark sits one cell earlier, right after the sign; the sign's glyph keeps the same cell as on macOS, with a blank cell between it and the digits. Its whole cell is the click target, whether or not the mark shows.
- **The motion in the terminal.** A fold you open or close on screen unrolls or rolls up whole rows at a time on a spring that settles in about 130 ms, and its capsule and closer fade with it; the mark switches at once. Without 24-bit colour the capsule switches instead of fading: at the start of an opening, at the end of a closing. With `MINGA_REDUCE_MOTION` set, the fold changes at once. See [Motion](tui.md#motion).
- **The motion on macOS.** On macOS a fold opens and closes in 160 ms on the CSS `ease-out` curve, `cubic-bezier(0, 0, 0.58, 1)`, which the slide, the fades, the shrink and the turn all share. Opening, the rows below the header slide down and the fold's lines are uncovered from the header down, each at its open place. On the header the capsule and its ellipsis fade out and shrink to 60% about the capsule's centre, while the capsule's width and the unpainted cell on each side of it close to nothing, so the closer, fading too, slides left until it meets the line's text. The gutter mark is one triangle that turns a quarter turn clockwise from `▸` to `▾`, and fades out as it turns when an open fold would not show `▾`. Closing plays the same in reverse. All of this is drawing only: the header's text, cells and click targets are the committed row's throughout. The header and every row above it stay still, and the cursor, cursor line, selection, line numbers and marks of a moving row move with it. The slide is at most the rows below the header in the window, so a 10,000-line fold travels and costs what a 6-line fold does. With Reduce Motion on, a fold opens and closes at once. It also shows at once when more than one fold changes in one frame (`zM`, `zR`, or opening a fold that holds a closed one), when the frame is not a row update of the same layout (a file load, a new epoch or layout, a scroll the editor made), when the window's top row moved, when the header is outside the window or the window is scrolled sideways, and while you scroll, drag the scrollbar or drag a selection in that window. A newer frame for the window, a key, a scroll or a resize ends the motion at its final state. A row in motion takes presses only where it is painted: a fold's line only on the part the open gap shows, and a line cut away entirely not at all. The cursor rides its row through the motion and never slides on its own. The motion is drawn by the frontend from two frames the BEAM already sent; it adds nothing to the wire.
- **Presses during the motion.** On both frontends a press lands on the row painted under the pointer, in the text and in the gutter, and then ends the motion. A press on a line number or a sign lands at the start of that row, as it does at rest; on a row where a press at its start would do more than place the cursor (a virtual line, a block row, or a fold header that begins with its capsule) it does nothing. A press on a line of a fold that is closing names a line the BEAM already hides, so the BEAM ignores it.

## Diagnostics

The failure role means failure, so only errors use it.

Diagnostics mark the text, never the left gutter, so they never hide a Git or authorship mark on the same line. Each one is an underline on its exact range. On macOS every diagnostic in the file also has a mark on the scrollbar, so you can see where a long file's problems are without scrolling to them.

| Severity | Underline | Scrollbar mark (macOS) |
|---|---|---|
| Error | curly, failure role | failure role |
| Warning | dotted, warning role at 70% | warning role at 70% |
| Info, hint | faint dotted, secondary text colour | secondary text colour at 55% |

- **The scrollbar marks.** One mark, 6 × 2 pt with round ends, for each line where a diagnostic starts, placed where that line sits in the whole file: the top of the track is the first line and the bottom the last. Marks that would overlap merge into one in the most severe colour. In a pane that holds every row, a line a closed fold hides marks the fold's header, because the track counts the rows you can see; a windowed pane's track counts source lines, so it marks the line itself. The marks stay on the track when the thumb fades, are drawn under the thumb while it shows, and appear only when the file is longer than the window. They follow the publication, so a windowed pane and a pane that holds every row show the same set of marks.
- **The terminal** has no scrollbar marks: it keeps the underlines, `]e` / `[e` and the Diagnostics drawer (`SPC c x`), whose rows name each severity with `E`, `W`, `I` or `H` in its role.

The message for the line under the cursor appears as quiet italic text after the code, prefixed by its source ("elixir:", "credo:"). Other lines stay clean. See [surfaces](surfaces.md#diagnostics) for the list, hover and Minga's part.

## The twist in the terminal

The TUI draws the twist in one cell per line, with the two strands as foreground and background colour:

- Changed lines: `▐`, the minga role as foreground over minga_shade as background.
- First line of a change: `▚`, so the strands swap sides from the top half to the bottom half and visibly cross.
- Your lines: a thin `│` in `you`. Kept lines: a dim `│` in `minga_kept` on the editor background.
- 16 colours: the theme's 16-colour mapping of minga over its shade, magenta over dark magenta by default.

Block characters fill the whole cell in a real terminal, so the strands join from line to line. On terminals with a graphics protocol (Kitty, Ghostty, WezTerm, iTerm2) the gutter may draw the exact SVG twist instead. See [tui.md](tui.md).
