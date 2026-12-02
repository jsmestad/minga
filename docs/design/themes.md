# Themes and colour roles

Minga is themeable. Users pick a theme (`set :theme, :catppuccin_frappe`), and every colour on screen comes from it. So the design never says "purple" or `#a463e6`; it says **minga**, and each theme decides what minga looks like.

**The default theme is Catppuccin Frappé** (`:catppuccin_frappe`), the theme closest to the design. Astrodark stays as a built-in. Every hex value quoted in these docs is a Frappé example, nothing more. (The code change that makes Frappé the default lands in its own PR.)

This page lists the roles the design uses, where each one lives in `MingaEditor.UI.Theme`, and how the reference themes fill them. The roles themselves are defined once, in [`docs/design_tokens.toml`](https://github.com/getminga/minga/blob/main/docs/design_tokens.toml), together with the six state words and shapes, the twist variants and the voice lines. `mix codegen` turns that file into `Minga.Design.Tokens` (Elixir), `DesignTokens.generated.swift` (macOS) and `design_tokens.go` (TUI), so both frontends draw the same word, shape and role for every state.

## The rules

- **Frontends never use hex.** Swift and Go draw a role the BEAM sends (theme slots in `MingaEditor.UI.Theme.Slots`), never a literal colour. A colour literal in a view is a bug. Each role has its own slot (0x70 to 0x8F); Swift reads it with `ThemeColors.roleColor(_:)` and Go with `palette.Role`. `test/minga/render_model/frontend_token_guardrails_test.exs` fails on a new colour literal in Swift or Go view code; the literals that predate it are listed in a baseline that only shrinks.
- **One role, one meaning.** You is you, minga is Minga, needs-you is only "Minga needs you", failure is only failure, done is only done. A theme may make needs-you pink if it likes, but it may not reuse that value for something else on the same screen.
- **Shapes carry meaning without colour.** Every state is a shape plus a word (see [marks](marks.md#the-orbit)), so a theme with weak hues, a colour-blind user, or a 16-colour terminal still reads every state.
- **Derived colours are computed, not configured.** The twist's shade strand and the diff tints are mixes of a role over the background, so a new theme gets them for free.
- **The TUI degrades through the colour profile.** Truecolor roles map down to 256 and 16 colours (see [tui.md](tui.md#colour-profiles)); the 16-colour mapping of each role is part of the theme, not guessed per screen.
- **Every scenario renders in more than one theme.** The storyboard factory renders each scenario in catppuccin_frappe (the default), astrodark, and one light theme (catppuccin_latte or one_light). See [storyboard.md](storyboard.md).

## Roles

Every role below is a token in `docs/design_tokens.toml`. "Theme field" is the `MingaEditor.UI.Theme` field that supplies the value; `MingaEditor.UI.Theme.role_color/2` resolves a role for any theme.

| Role | Means | Theme field |
|---|---|---|
| you | Your edits, cursor, messages, your strand in the gutter | `agent.user_label` |
| minga | Minga, its cursor tag, its changes, the light twist strand, the working orbit | `agent.minga_fg` |
| minga_shade | The opposite strand in a pending twist | derived: minga mixed over surface at 25% |
| you_shade | Your opposite strand inside a pending twist | derived: you mixed over surface at 23% |
| minga_kept | The single strand left by a Keep | derived: minga mixed over surface at 75% |
| needs_you | Only "Minga needs you": the modeline chip, the needs-you state | `agent.attention_fg` |
| failure | Errors, failed states, red diagnostics | `gutter.error_fg` |
| done | Completed states | `agent.status_done` |
| warning | Diagnostic warnings only | `gutter.warning_fg` |
| waiting | The hollow dot of Waiting and Stopped, and its words | `agent.status_idle` |
| info | Diagnostic info and hints | `gutter.info_fg` |
| group | Which-key and menu group labels, with their chevron | `popup.group_fg`, else `popup.fg` |
| text | Primary text | `editor.fg` |
| text_muted | Secondary text, line numbers, hints | `gutter.fg` |
| surface | Editor background | `editor.bg` |
| surface_raised | Drawers, which-key, menus, popups | `popup.bg` |
| surface_bar | The modeline | `modeline.bar_bg` |
| border | Quiet pane and popup borders | `popup.border_fg` (sent as the role slot); pane splits draw `editor.split_border_fg` |
| focus | The focused pane's border and the global accent | `popup.title_fg`, else `modeline.filetype_fg` |
| selection | The selected row in a focused list | macOS: system accent. TUI: `editor.selection_bg` (platform-specific, not a token) |
| diff_added_tint, diff_removed_tint | Review and diff line backgrounds | derived: `git.added_fg` and `git.deleted_fg` mixed over `editor.bg` (not a token yet) |
| mode pills | NORMAL, INSERT, and so on | `modeline.mode_colors` (not a token) |

Theme authors set the new roles through the palette keys `minga`, `needs_you`, `done`, `waiting` and `group` (see `MingaEditor.UI.Theme.Palette.Semantic`). A theme that leaves them out gets defaults: done follows success, waiting follows muted, and group follows the highlight colour.

### States

Each state is a token too: a word, a shape, a colour role, a TUI glyph and a VoiceOver label (see [marks](marks.md#the-orbit)). The agent status slots in `gui_theme` carry the colour of the state each status shows, resolved through the state's role.

| State | Word | Shape | Role | TUI |
|---|---|---|---|---|
| working | Working | orbit | minga | `◐`, cycling `◐ ◓ ◑ ◒` |
| needs_you | Needs you | halo dot | needs_you | `◉` |
| waiting | Waiting | hollow dot | waiting | `○` |
| stopped | Stopped | hollow dot | waiting | `○` |
| failed | Failed | diamond | failure | `◆` |
| done | Done | solid dot | done | `●` |

### Conflicts fixed

Two agent fields broke "one role, one meaning". Both now follow the minga role in every built-in theme:

- `agent.assistant_label` was green in astrodark, catppuccin_frappe and catppuccin_latte, and green means done. Minga's label now uses **minga**.
- `agent.status_thinking` was yellow, too close to needs-you. Working is drawn in **minga** with the moving orbit, so thinking uses minga as well.

## The reference themes

Values are read from the built structs (`MingaEditor.UI.Theme.CatppuccinFrappe.theme/0`, `AstroDark.theme/0`, `CatppuccinLatte.theme/0`) through `role_color/2`.

| Role | catppuccin_frappe (default) | astrodark | catppuccin_latte |
|---|---|---|---|
| surface | `#303446` | `#1A1D23` | `#EFF1F5` |
| surface_raised | `#414559` | `#14161B` | `#CCD0DA` |
| surface_bar | `#292C3C` | `#111317` | `#E6E9EF` |
| text | `#C6D0F5` | `#ADB0BB` | `#4C4F69` |
| text_muted | `#949CBB` (overlay2) | `#858892` | `#5C5F77` (subtext1) |
| you | `#8CAAEE` | `#50A4E9` | `#1E66F5` |
| minga | `#CA9EE6` (mauve) | `#DD97F1` | `#8839EF` (mauve) |
| minga_shade | `#574F6E` | `#4B3C57` | `#D5C3F4` |
| you_shade | `#454F6D` | `#263C51` | `#BFD1F5` |
| minga_kept | `#A484BE` | `#AC79BE` | `#A267F1` |
| needs_you | `#EF9F76` (peach) | `#F5983A` | `#D35400` (darkened peach) |
| failure | `#E78284` | `#F8747E` | `#D20F39` |
| done | `#A6D189` | `#75AD47` | `#388E25` (darkened green) |
| warning | `#E5C890` | `#D09214` | `#A86D10` (darkened yellow) |
| waiting | `#838BA7` | `#696C76` | `#7C7F93` (overlay2) |
| group | `#BABBF1` (lavender) | `#50A4E9` | `#1650C0` (darkened blue) |
| border | `#838BA7` | `#696C76` | `#7C7F93` (overlay2) |

File-tab labels use full tab ink; the active marker and background still show which file has focus. In the terminal an icon without its own colour inherits the label ink. The terminal draws end-of-buffer tildes in the line-number ink instead of borrowing muted chrome text.

## On the design canvas

Most canvas boards were drawn in an astrodark-like palette before Frappé became the default. The Catppuccin Frappé and Latte boards on the canvas are automatic remaps of the same boards, made to show the default and a light theme; they are not hand-tuned, and a few of their colours (inset strips, tints) are only approximate. New boards should be drawn in Frappé.
