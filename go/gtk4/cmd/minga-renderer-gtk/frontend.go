package main

import (
	"encoding/binary"
	"fmt"
	"maps"
	"math"
	"slices"
	"strings"

	"github.com/diamondburned/gotk4/pkg/cairo"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const (
	themeEditorBG      = 0x01
	themeEditorFG      = 0x02
	themeGutterFG      = 0x50
	themeGutterCurrent = 0x51
	themeGitAdded      = 0x56
	themeGitModified   = 0x57
	themeGitDeleted    = 0x58
	themeSelectionBG   = 0x5b
	themeModelineBG    = 0x30
	themeModelineFG    = 0x31
	themePopupBG       = 0x20
	themePopupFG       = 0x21
)

type scene struct {
	frame.Snapshot
	chrome        map[byte]protocol.ChromePayload
	presentations map[uint16]uint64
	output        outputState
	background    uint32
	title         string
}

type frontend struct {
	window               *gtk.ApplicationWindow
	fixed                *gtk.Fixed
	overlays             *gtk.Fixed
	backdrop             *gtk.DrawingArea
	font                 *pango.FontDescription
	frames               frame.State
	scene                scene
	panes                map[uint16]*pane
	chromeView           chromeView
	input                inputState
	presentations        map[uint64]uint16
	send                 func([]byte) bool
	stop                 func()
	cellWidth, rowHeight int
	width, height        int
	cols, rows           uint16
	failed               bool
}

func newFrontend(app *gtk.Application, send func([]byte) bool, stop func()) *frontend {
	f := &frontend{
		window: gtk.NewApplicationWindow(app), fixed: gtk.NewFixed(), backdrop: gtk.NewDrawingArea(),
		font: pango.FontDescriptionFromString("Monospace 12"), panes: make(map[uint16]*pane),
		presentations: make(map[uint64]uint16), send: send, stop: stop,
		overlays: gtk.NewFixed(),
	}
	f.window.SetTitle("Minga")
	f.window.SetDefaultSize(1120, 720)
	root := gtk.NewOverlay()
	root.SetChild(f.backdrop)
	// Keep the pane layer and controls in one pickable overlay. A full-sized, non-targetable overlay also hides its controls from pointer picking.
	f.overlays.Put(f.fixed, 0, 0)
	root.AddOverlay(f.overlays)
	root.SetMeasureOverlay(f.overlays, false)
	root.SetClipOverlay(f.overlays, true)
	f.window.SetChild(root)
	f.backdrop.SetFocusable(true)
	f.backdrop.SetDrawFunc(func(_ *gtk.DrawingArea, cr *cairo.Context, _, _ int) { f.drawBackdrop(cr) })
	f.backdrop.ConnectResize(f.resize)
	f.window.ConnectCloseRequest(func() bool {
		if f.failed || f.cols == 0 {
			f.stop()
			return true
		}
		// A renderer has one connection. Repeat its pending attempt; BEAM alone decides when to prompt and when it has shut down.
		f.send([]byte{generated.OPApplicationQuitRequest, 0, 0, 0, 1})
		return true
	})
	f.window.NotifyProperty("is-active", func() {
		if f.cols != 0 {
			f.send(protocol.EncodeFrontendForeground(f.window.IsActive()))
		}
		if f.window.IsActive() {
			f.applyFocus()
		}
	})
	f.installInput()
	return f
}

func (f *frontend) resize(width, height int) {
	if width < 1 || height < 1 {
		return
	}
	f.width, f.height = width, height
	if f.cellWidth == 0 {
		layout := f.backdrop.CreatePangoLayout("M")
		layout.SetFontDescription(f.font)
		f.cellWidth, f.rowHeight = layout.PixelSize()
		f.cellWidth = max(1, f.cellWidth)
		f.rowHeight = max(1, f.rowHeight)
	}
	f.reportGrid()
	f.publishChrome()
}

func (f *frontend) reportGrid() {
	cols := uint16(min(math.MaxUint16, max(1, f.width/f.cellWidth)))
	rows := uint16(min(math.MaxUint16, max(1, (f.height-f.nativeFooterHeight())/f.rowHeight)))
	first := f.cols == 0
	if cols != f.cols || rows != f.rows {
		f.cols, f.rows = cols, rows
		if first {
			f.send(protocol.EncodeNativeReady(cols, rows))
			f.send(protocol.EncodeFrontendForeground(f.window.IsActive()))
		} else {
			f.send(protocol.EncodeResize(cols, rows))
		}
	}
}

func (f *frontend) accept(commands []protocol.Command) {
	for _, command := range commands {
		switch command.Kind {
		case protocol.CommandRendererShutdown:
			f.stop()
			return
		case protocol.CommandProtocolError:
			f.failed = true
			f.window.SetChild(gtk.NewLabel("Minga cannot start: " + command.ProtocolError))
			continue
		}
		if f.failed {
			continue
		}
		result := f.frames.Push(command)
		f.handleResult(result)
		if result.Immediate {
			f.sideChannel(command)
		}
		if candidate := result.Candidate; candidate != nil {
			if result = f.frames.Prepare(candidate); result.Rejection != nil || len(result.Status) != 0 {
				f.handleResult(result)
				continue
			}
			next, err := f.prepareScene(candidate)
			if err != nil {
				f.handleResult(f.frames.Reject(candidate, frame.Rejection{Reason: protocol.RejectDecodeFailure, Description: err.Error()}))
				continue
			}
			if next.chrome[generated.OPGuiFocusOwner].FocusOwner != f.owner() {
				// Unbind the old IM before publishing or removing its client widget.
				f.input.detach()
			}
			f.scene = next
			f.publishScene(candidate)
			f.send(f.frames.Commit(candidate))
			f.reportGrid()
			for _, staged := range candidate.Commands {
				if staged.Kind == protocol.CommandClipboardWrite {
					f.sideChannel(staged)
				}
			}
		}
	}
}

func (f *frontend) handleResult(result frame.Result) {
	f.send(result.Status)
	if result.Rejection != nil {
		reason := result.Rejection.Description
		if result.Rejection.ProtocolError != "" {
			reason = result.Rejection.ProtocolError
		}
		f.send(protocol.EncodeLogMessage(protocol.LogLevelWarn, "GTK frame rejected: "+reason))
	}
	for _, discarded := range result.Discarded {
		if discarded.Kind == protocol.CommandTextPresentation {
			id, token := discarded.TextPresentation.WindowID, discarded.TextPresentation.PresentationID
			f.send(protocol.EncodeTextPresentationState(id, token, protocol.TextPresentationDiscarded))
		}
	}
}

func (f *frontend) sideChannel(command protocol.Command) {
	switch command.Kind {
	case protocol.CommandSetTitle:
		f.scene.title = command.Title
		f.window.SetTitle(command.Title)
	case protocol.CommandSetWindowBg:
		f.scene.background = command.WindowBg
		f.backdrop.QueueDraw()
	case protocol.CommandClipboardWrite:
		f.window.Clipboard().SetText(command.ClipboardText)
	}
}

func (f *frontend) prepareScene(candidate *frame.Candidate) (scene, error) {
	if err := validatePaneGeometry(candidate.Snapshot.Windows); err != nil {
		return scene{}, err
	}
	next := f.scene
	next.Snapshot = candidate.Snapshot
	if candidate.Keyframe {
		next.chrome = make(map[byte]protocol.ChromePayload)
		next.presentations = make(map[uint16]uint64)
	} else {
		next.chrome = maps.Clone(next.chrome)
		next.presentations = maps.Clone(next.presentations)
	}
	outputOffered := false
	for _, command := range candidate.Commands {
		switch command.Kind {
		case protocol.CommandSetWindowBg:
			next.background = command.WindowBg
		case protocol.CommandSetTitle:
			next.title = command.Title
		case protocol.CommandTextPresentation:
			p := command.TextPresentation
			if p.PresentationID == 0 {
				return scene{}, fmt.Errorf("window %d supplied a zero presentation ID", p.WindowID)
			}
			next.presentations[p.WindowID] = p.PresentationID
		case protocol.CommandChrome:
			chrome := command.Chrome
			switch chrome.Opcode {
			case generated.OPGuiTheme, generated.OPGuiFocusOwner, generated.OPGuiStatusBar,
				generated.OPGuiMinibuffer, generated.OPGuiWhichKey, generated.OPGuiPicker,
				generated.OPGuiPickerPreview, generated.OPGuiEmptyState,
				generated.OPGuiSurfaceLayout, generated.OPGuiSplitSeparators:
				next.chrome[chrome.Opcode] = chrome
			case generated.OPGuiPickerSelection:
				applyPickerSelection(next.chrome, chrome.PickerSelection)
			case generated.OPGuiOutputDrawer:
				update := chrome.OutputDrawer
				if candidate.Keyframe && update.Offer != 0 && update.ReplaceRows == 0 {
					return scene{}, fmt.Errorf("GTK output keyframe does not replace rows")
				}
				var err error
				next.output, err = next.output.prepare(update, f.outputFit())
				if err != nil {
					return scene{}, err
				}
				outputOffered = true
			}
		}
	}
	if candidate.Keyframe && !outputOffered && next.output.Offer != 0 {
		next.output = outputState{}
	}
	for id := range next.presentations {
		if _, ok := next.Windows[id]; !ok {
			delete(next.presentations, id)
		}
	}
	return next, nil
}

func (f *frontend) publishScene(candidate *frame.Candidate) {
	for _, command := range candidate.Commands {
		if command.Kind == protocol.CommandTextPresentation {
			p := command.TextPresentation
			f.presentations[p.PresentationID] = p.WindowID
		}
	}
	for id, p := range f.panes {
		if _, ok := f.scene.Windows[id]; !ok {
			p.endDrag()
			f.fixed.Remove(p.view)
			delete(f.panes, id)
		}
	}
	for _, id := range slices.Sorted(maps.Keys(f.scene.Windows)) {
		window := f.scene.Windows[id]
		p := f.panes[id]
		if p == nil {
			p = f.newPane(id)
			f.panes[id] = p
			f.fixed.Put(p.view, 0, 0)
		}
		p.publish(window, f.scene.Rows[id], f.scene.Semantics[id], f.scene.Gutters[id], f.scene.presentations[id], candidate.Updates[id].ScrollReset || candidate.Keyframe)
		if label := window.FileIdentity; label.Flags&protocol.FileIdentityFocused != 0 && label.Basename != "" {
			title := label.Basename
			if label.Flags&protocol.FileIdentityModified != 0 {
				title += " •"
			}
			if label.Directory != "" {
				title += "  " + label.Directory
			}
			f.window.SetTitle(title)
		}
	}
	f.collectPresentations()
	f.publishChrome()
	f.applyFocus()
	f.backdrop.QueueDraw()
}

// Tokens are retired only when no committed pane, displayed row or active drag can use them.
func (f *frontend) collectPresentations() {
	for token, id := range f.presentations {
		p := f.panes[id]
		if p != nil && (p.token == token || p.shown.token == token || p.drag.token == token) {
			continue
		}
		f.send(protocol.EncodeTextPresentationState(id, token, protocol.TextPresentationDiscarded))
		delete(f.presentations, token)
	}
}

func (f *frontend) fixtureColor(slot byte, fallback uint32) uint32 {
	if color, ok := f.scene.chrome[generated.OPGuiTheme].Theme.Colors[slot]; ok {
		return color
	}
	return fallback
}

func (f *frontend) drawBackdrop(cr *cairo.Context) {
	color := f.fixtureColor(themeEditorBG, f.scene.background)
	fill(cr, color, 0, 0, float64(f.width), float64(f.height))
	splits := f.scene.chrome[generated.OPGuiSplitSeparators].Splits
	for _, v := range splits.Verticals {
		fill(cr, splits.Color, float64(int(v.Col)*f.cellWidth), float64(int(v.StartRow)*f.rowHeight), 1, float64(int(v.EndRow-v.StartRow)*f.rowHeight))
	}
	for _, h := range splits.Horizontals {
		fill(cr, splits.Color, float64(int(h.Col)*f.cellWidth), float64(int(h.Row)*f.rowHeight), float64(int(h.Width)*f.cellWidth), 1)
	}
}

func (f *frontend) owner() generated.GuiFocusOwnerFields {
	return f.scene.chrome[generated.OPGuiFocusOwner].FocusOwner
}

func (f *frontend) applyFocus() {
	if f.input.composing || !f.window.IsActive() {
		return
	}
	owner := f.owner()
	target := focusable(f.backdrop)
	if owner.Responder == pickerQueryResponder {
		if f.chromeView.pickerQuery == nil {
			return
		}
		target = f.chromeView.pickerQuery
	} else if output := f.chromeView.output; owner.Surface == 18 && output != nil {
		if focused := f.window.Focus(); focused != nil && gtk.BaseWidget(focused).IsAncestor(output.panel) {
			return
		}
		target = output.title
	} else if pane := f.panes[uint16(owner.WindowID)]; pane != nil {
		target = pane.view
	}
	f.focusInput(target)
}

func gridBounds(rect protocol.Rect, width, height int) (x, y, w, h int) {
	return int(rect.Col) * width, int(rect.Row) * height, int(rect.Width) * width, int(rect.Height) * height
}

func fill(cr *cairo.Context, color uint32, x, y, w, h float64) {
	cr.SetSourceRGB(float64(color>>16&255)/255, float64(color>>8&255)/255, float64(color&255)/255)
	cr.Rectangle(x, y, w, h)
	cr.Fill()
}

func rgb(color uint32) (r, g, b uint16) {
	return uint16(color>>16&255) * 257, uint16(color>>8&255) * 257, uint16(color&255) * 257
}

func markup(text string) string {
	return strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;").Replace(text)
}

func pickerID(id uint32) []byte { return binary.BigEndian.AppendUint32(nil, id) }
