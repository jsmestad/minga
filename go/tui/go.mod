module github.com/getminga/minga/go/tui

go 1.27.4

require (
	charm.land/bubbles/v2 v2.2.1
	charm.land/bubbletea/v2 v2.1.2
	charm.land/lipgloss/v2 v2.1.1
	github.com/charmbracelet/colorprofile v0.4.3
	github.com/charmbracelet/harmonica v0.2.0
	github.com/charmbracelet/ultraviolet v0.0.0-20261119151026-8ecbcf0e188c
	github.com/charmbracelet/x/ansi v0.11.10
	github.com/charmbracelet/x/cellbuf v0.0.15
	github.com/charmbracelet/x/term v0.2.2
	github.com/clipperhouse/displaywidth v0.11.0
	github.com/epilande/go-devicons v0.0.0-20250505162540-0661cab71a28
	github.com/rivo/uniseg v0.4.7
	golang.org/x/sys v0.50.0
)

require (
	github.com/atotto/clipboard v0.1.4 // indirect
	github.com/aymanbagabas/go-udiff v0.4.2 // indirect
	github.com/charmbracelet/x/exp/golden v0.1.0 // indirect
	github.com/charmbracelet/x/termios v0.1.1 // indirect
	github.com/charmbracelet/x/windows v0.2.2 // indirect
	github.com/clipperhouse/uax29/v2 v2.7.0 // indirect
	github.com/lucasb-eyer/go-colorful v1.4.1 // indirect
	github.com/mattn/go-runewidth v0.0.31 // indirect
	github.com/muesli/cancelreader v0.2.2 // indirect
	github.com/xo/terminfo v1.3.1 // indirect
	golang.org/x/sync v0.25.0 // indirect
)

// Capture terminal input against the view that was successfully written, including the start of bracketed paste.
replace (
	charm.land/bubbletea/v2 => github.com/getminga/bubbletea/v2 v2.0.0-20261205000815-b586d4eb96f9
	github.com/charmbracelet/ultraviolet => github.com/getminga/ultraviolet v0.0.0-20261205000029-56bedd8a5edf
)
