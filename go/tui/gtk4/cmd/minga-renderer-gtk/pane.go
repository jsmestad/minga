package main

import (
	"math"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/diamondburned/gotk4/pkg/cairo"
	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/tui/internal/frame"
	"github.com/getminga/minga/go/tui/internal/protocol"
	"github.com/rivo/uniseg"
)

type pane struct {
	frontend           *frontend
	view               *gtk.DrawingArea
	window             protocol.WindowContent
	rows               frame.Rows
	semantics          *frame.ResidentSemantics
	gutter             protocol.Gutter
	token              uint64
	activeToken        uint64
	shown              presentedPane
	drag               textHit
	dragButton         byte
	pointerX, pointerY float64
	top, anchor        int
	predicting         bool
	wheelX, wheelY     float64
}

type presentedPane struct {
	window                                        protocol.WindowContent
	token                                         uint64
	left, top, gutter, textY, textEnd, horizontal int
	topRank                                       int
	rows                                          []paintedRow
}

type paintedRow struct {
	row     protocol.WindowRow
	index   int
	layout  *pango.Layout
	columns columnOffsets
}

type textHit struct {
	token  uint64
	index  uint32
	id     uint64
	offset uint32
}

func (f *frontend) newPane(id uint16) *pane {
	p := &pane{frontend: f, view: newAccessibleEditor()}
	p.view.SetFocusable(true)
	p.view.SetOverflow(gtk.OverflowHidden)
	p.view.SetDrawFunc(p.draw)
	click := gtk.NewGestureClick()
	click.SetButton(0)
	click.ConnectPressed(func(count int, x, y float64) {
		p.press(byte(min(count, 255)), byte(click.CurrentButton()-1), wireModifiers(click.CurrentEventState()), x, y)
	})
	click.ConnectReleased(func(_ int, x, y float64) {
		if p.drag.token != 0 {
			p.sendHit(p.drag, p.dragButton, wireModifiers(click.CurrentEventState()), protocol.MouseRelease, 1, 0, 0, x, y)
			p.drag = textHit{}
			f.collectPresentations()
		}
	})
	click.ConnectCancel(func(*gdk.EventSequence) { p.endDrag() })
	p.view.AddController(click)
	motion := gtk.NewEventControllerMotion()
	motion.ConnectMotion(func(x, y float64) {
		p.pointerX, p.pointerY = x, y
		mods := wireModifiers(motion.CurrentEventState())
		if p.drag.token != 0 {
			sx, sy := int8(0), int8(0)
			if y < float64(p.shown.textY) {
				sy = -1
			} else if y >= float64(p.shown.textEnd) {
				sy = 1
			}
			if x < float64(p.shown.gutter) {
				sx = -1
			} else if x >= float64(p.view.Width()) {
				sx = 1
			}
			if hit, ok := p.shown.hit(max(x, float64(p.shown.gutter)), y, f.rowHeight); ok {
				p.drag = hit
			}
			p.sendHit(p.drag, p.dragButton, mods, protocol.MouseDrag, 1, sx, sy, x, y)
			f.collectPresentations()
		} else if hit, ok := p.shown.hit(x, y, f.rowHeight); ok && y >= float64(p.shown.textY) && y < float64(p.shown.textEnd) {
			p.sendHit(hit, 3, mods, protocol.MouseMotion, 1, 0, 0, x, y)
		}
	})
	p.view.AddController(motion)
	wheel := gtk.NewEventControllerScroll(gtk.EventControllerScrollBothAxes)
	wheel.ConnectScroll(func(dx, dy float64) bool {
		if p.shown.window.ID != id {
			return false
		}
		// GTK wheel deltas are detents; trackpads report logical pixels.
		if wheel.Unit() == gdk.ScrollUnitSurface {
			dx /= float64(f.cellWidth)
			dy /= float64(f.rowHeight)
		} else {
			dy *= 3
		}
		p.wheelX += dx
		p.wheelY += dy
		x := int(math.Trunc(p.wheelX))
		y := int(math.Trunc(p.wheelY))
		p.wheelX -= float64(x)
		p.wheelY -= float64(y)
		if x != 0 && p.shown.window.Scroll.CanPanHorizontally {
			f.send(protocol.EncodeHorizontalPan(id, int16(clamp(x, -32767, 32767)), f.input.nextSequence()))
		}
		if y != 0 {
			direction := byte(0)
			if y < 0 {
				direction, y = 1, -y
			}
			y = min(y, 32767)
			if f.send(protocol.EncodeScrollBatch(id, int16(y), direction)) && p.rows.Complete() && p.drag.token == 0 && p.token == p.shown.token {
				if direction == 1 {
					y = -y
				}
				p.top = clamp(p.top+y, 0, p.rows.LastTextLineRank())
				p.predicting = true
				p.view.QueueDraw()
			}
		}
		return true
	})
	p.view.AddController(wheel)
	return p
}

func (p *pane) publish(window protocol.WindowContent, rows frame.Rows, semantics *frame.ResidentSemantics, gutter protocol.Gutter, token uint64, reset bool) {
	f := p.frontend
	anchorIndex, ok := rows.AnchorRank(window.Scroll)
	if !ok || !rows.Complete() {
		anchorIndex = rows.LowerBoundBufferLine(window.Geometry.ViewportTop) + int(window.Geometry.VisualRowOffset)
	}
	anchor := rows.Hidden().RankAtOrAfter(anchorIndex)
	previous, next := p.window.Scroll, window.Scroll
	basisChanged := reset || !window.ScrollSet || !p.window.ScrollSet || rows.Mode() != p.rows.Mode() ||
		previous.LayoutGeneration != next.LayoutGeneration || previous.ContentEpoch != next.ContentEpoch || previous.ScrollSeq != next.ScrollSeq
	if !p.predicting || basisChanged || p.drag.token != 0 || !window.WrappedResidentRows && anchor != p.anchor {
		p.top, p.predicting = anchor, false
	}
	p.anchor = anchor
	p.window, p.rows, p.semantics, p.gutter, p.token = window, rows, semantics, gutter, token
	x, y, w, h := gridBounds(window.Geometry.TotalRect, f.cellWidth, f.rowHeight)
	p.view.SetSizeRequest(max(1, w), max(1, h))
	f.fixed.Move(p.view, float64(x), float64(y))
	p.view.QueueDraw()
}

func (p *pane) draw(view *gtk.DrawingArea, cr *cairo.Context, width, height int) {
	f, w, g := p.frontend, p.window, p.window.Geometry
	cw, rh := float64(f.cellWidth), float64(f.rowHeight)
	left, top := int(g.TotalRect.Col)*f.cellWidth, int(g.TotalRect.Row)*f.rowHeight
	textX, textY, textWidth, textHeight := gridBounds(g.TextRect, f.cellWidth, f.rowHeight)
	textX, textY = textX-left, textY-top
	textWidth, textHeight = min(textWidth, width-textX), min(textHeight, height-textY)
	bg := f.fixtureColor(themeEditorBG, f.scene.background)
	fg := f.fixtureColor(themeEditorFG, 0xe5e5e5)
	fill(cr, bg, 0, 0, float64(width), float64(height))
	if w.FileIdentity.Flags&protocol.FileIdentityLabelVisible != 0 {
		name := paneLabel(w)
		fill(cr, f.fixtureColor(themeModelineBG, bg), 0, 0, float64(width), rh)
		p.showLabel(cr, name, f.fixtureColor(themeModelineFG, fg), cw, 0, width-f.cellWidth)
	}
	shown := presentedPane{window: w, token: p.token, left: left, top: top, topRank: p.top, gutter: textX, textY: textY, textEnd: textY + max(0, textHeight), horizontal: int(w.ScrollLeft) * f.cellWidth}
	rows, indices := p.rows.VisibleRows(p.top, max(0, textHeight/f.rowHeight))
	shown.rows = make([]paintedRow, 0, len(rows))
	cursor, cursorCol, showCursor := -1, int(w.CursorCol), w.CursorVisible
	if w.CursorVisible {
		cursor = p.rows.Hidden().IndexOf(p.anchor + int(w.CursorRow))
	}
	if p.semantics != nil {
		c := p.semantics.Cursor
		cursor, cursorCol, showCursor = int(c.Row), int(c.Col), c.Eligible
	}
	var text strings.Builder
	caret, selectedStart, selectedEnd, textChars := 0, -1, -1, 0
	for i, row := range rows {
		index := indices[i]
		y := float64(textY) + float64(i)*rh
		if i != 0 {
			text.WriteByte('\n')
			textChars++
		}
		text.WriteString(row.Text)
		layout, columns := p.rowLayout(row, i)
		cursorline := w.Cursorline.Visible && p.anchor+int(w.Cursorline.Row) == p.top+i
		cursorlineBG := w.Cursorline.BG
		if p.semantics != nil {
			line := p.semantics.Cursorline
			cursorline, cursorlineBG = line.Present && int(line.Row) == index, line.BG
		}
		if cursorline {
			fill(cr, cursorlineBG, 0, y, float64(width), rh)
		}
		p.drawGutter(cr, row, textX, y, cursorline, fg)
		cr.Save()
		cr.Rectangle(float64(textX), float64(textY), float64(textWidth), float64(textHeight))
		cr.Clip()
		x := float64(textX - shown.horizontal)
		for _, span := range row.Spans {
			if span.BG != 0 {
				fillTextRange(cr, layout, columns, span.BG, int(span.StartCol), int(span.EndCol), x, y, cw, rh)
			}
		}
		if start, end, ok := p.selectionAt(index, p.top+i); ok {
			fillTextRange(cr, layout, columns, f.fixtureColor(themeSelectionBG, bg), start, end, x, y, cw, rh)
		}
		for _, selection := range w.AccessibilityRanges {
			if p.anchor+int(selection.Row) == p.top+i {
				if selectedStart < 0 {
					selectedStart = textChars + characterOffset(row.Text, selection.StartUtf16)
				}
				selectedEnd = textChars + characterOffset(row.Text, selection.EndUtf16)
			}
		}
		if w.AccessibilityCursorSet && w.AccessibilityCursorUTF16 != math.MaxUint32 && p.anchor+int(w.AccessibilityCursorRow) == p.top+i {
			caret = textChars + characterOffset(row.Text, w.AccessibilityCursorUTF16)
		}
		for _, match := range w.SearchMatches {
			if p.anchor+int(match.Row) == p.top+i {
				fillTextRange(cr, layout, columns, f.fixtureColor(0x5a, bg), int(match.StartCol), int(match.EndCol), x, y, cw, rh)
			}
		}
		// The layout used for drawing is retained in the displayed hit map.
		var cursorX, cursorWidth float64
		if showCursor && cursor == index {
			cursorX, cursorWidth = textCaret(layout, columns, cursorCol, w.CursorShape, cw)
			cursorX += x
			if !w.AccessibilityCursorSet {
				caret = textChars + utf8.RuneCountInString(row.Text[:columns.byteAt(cursorCol)])
			}
			if w.CursorShape == 0 {
				fill(cr, f.fixtureColor(themeSelectionBG, fg), cursorX, y, cursorWidth, rh)
			}
		}
		setSource(cr, fg)
		cr.MoveTo(x, y)
		showLayout(cr, layout)
		if showCursor && cursor == index {
			switch w.CursorShape {
			case 1:
				fill(cr, fg, cursorX, y, 2, rh)
			case 2:
				fill(cr, fg, cursorX, y+rh-2, cursorWidth, 2)
			}
			if f.owner().WindowID == uint32(w.ID) && f.input.widget == p.view {
				area := gdk.NewRectangle(int(cursorX), int(y), int(cursorWidth), int(rh))
				f.input.im.SetCursorLocation(&area)
				if preedit := f.input.preedit; preedit != "" && f.input.owner == f.owner() {
					p.showLabel(cr, preedit, fg, cursorX, y, width-int(cursorX))
				}
			}
		}
		cr.Restore()
		textChars += utf8.RuneCountInString(row.Text)
		shown.rows = append(shown.rows, paintedRow{row: row, index: index, layout: layout, columns: columns})
	}
	p.shown = shown
	if p.token != 0 && len(rows) != 0 && p.activeToken != p.token {
		// Activate before any input can name the newly displayed token.
		if f.send(protocol.EncodeTextPresentationState(w.ID, p.token, protocol.TextPresentationActive)) {
			p.activeToken = p.token
		}
	}
	name := w.AccessibilityLabel
	if name == "" {
		name = paneLabel(w)
	}
	updateAccessibleEditor(view, name, text.String(), caret, selectedStart, selectedEnd)
	f.collectPresentations()
}

func (p *pane) selectionAt(index, rank int) (start, end int, ok bool) {
	selection := p.window.Selection
	s, e, sc, ec, kind := p.anchor+int(selection.StartRow), p.anchor+int(selection.EndRow), int(selection.StartCol), int(selection.EndCol), selection.Type
	if r := p.semantics; r != nil {
		if !r.Selection.Present {
			return 0, 0, false
		}
		s, e, sc, ec, kind = int(r.Selection.StartRow), int(r.Selection.EndRow), int(r.Selection.StartCol), int(r.Selection.EndCol), r.Selection.Type
		rank = index
	}
	if kind == 0 || rank < s || rank > e {
		return 0, 0, false
	}
	end = int(p.window.Geometry.ViewportCols) + int(p.window.ScrollLeft)
	switch kind {
	case 1:
		if rank == s {
			start = sc
		}
		if rank == e {
			end = ec + 1
		}
	case 3:
		start, end = sc, ec+1
	}
	return start, max(start, end), true
}

func (p *pane) drawGutter(cr *cairo.Context, row protocol.WindowRow, textX int, y float64, cursorline bool, fg uint32) {
	g, f := p.gutter, p.frontend
	if textX <= 0 || row.Kind == protocol.WindowRowWrapContinuation || row.Kind == protocol.WindowRowVirtualLine {
		return
	}
	lineColor := f.fixtureColor(themeGutterFG, fg)
	if cursorline {
		lineColor = f.fixtureColor(themeGutterCurrent, fg)
	}
	if g.LineNumberWidth > 0 && g.LineNumberStyle != 3 {
		label := gutterNumber(g.LineNumberStyle, row.BufferLine, g.CursorLine)
		x := float64(max(int(g.LineNumberWidth)-len(label), 0) * f.cellWidth)
		p.showLabel(cr, label, lineColor, x, y, textX-int(x))
	}
	var entry protocol.GutterEntry
	if g.Resident != nil {
		entry, _ = g.EntryAt(int(row.BufferLine))
	} else {
		for _, candidate := range g.Entries {
			if candidate.BufferLine == row.BufferLine {
				entry = candidate
				break
			}
		}
	}
	mark, color := entry.SignText, entry.SignFG
	switch entry.SignType {
	case 1:
		mark, color = "+", f.fixtureColor(themeGitAdded, lineColor)
	case 2:
		mark, color = "~", f.fixtureColor(themeGitModified, lineColor)
	case 3, 9:
		mark, color = "−", f.fixtureColor(themeGitDeleted, lineColor)
	}
	if mark == "" && row.Kind == protocol.WindowRowFoldStart {
		mark = "▸"
	}
	if mark != "" {
		x := float64(int(g.LineNumberWidth) * f.cellWidth)
		if color == 0 {
			color = lineColor
		}
		p.showLabel(cr, mark, color, x, y, textX-int(x))
	}
}

func gutterNumber(style byte, bufferLine, cursorLine uint32) string {
	if style == 2 || style == 0 && bufferLine != cursorLine {
		return strconv.FormatUint(uint64(max(bufferLine, cursorLine)-min(bufferLine, cursorLine)), 10)
	}
	return strconv.FormatUint(uint64(bufferLine)+1, 10)
}

func (p *pane) showLabel(cr *cairo.Context, text string, color uint32, x, y float64, width int) {
	if width <= 0 {
		return
	}
	l := p.view.CreatePangoLayout(text)
	l.SetFontDescription(p.frontend.font)
	l.SetSingleParagraphMode(true)
	l.SetWidth(width * pangoScale)
	l.SetEllipsize(pango.EllipsizeEnd)
	setSource(cr, color)
	cr.MoveTo(x, y)
	showLayout(cr, l)
}

func paneLabel(w protocol.WindowContent) string {
	file := w.FileIdentity
	if file.Basename == "" {
		return "[no file]"
	}
	if file.Qualifier != "" {
		return file.Qualifier + "/" + file.Basename
	}
	return file.Basename
}

func (p *pane) press(count, button, mods byte, x, y float64) {
	f, shown := p.frontend, p.shown
	if shown.token == 0 || y < 0 {
		return
	}
	if y < float64(shown.textY) && shown.window.FileIdentity.Flags&protocol.FileIdentityLabelVisible != 0 {
		f.send(protocol.EncodeGUIFocusWindow(shown.window.ID, shown.window.AccessibilityGeneration))
		return
	}
	if y >= float64(shown.textEnd) {
		return
	}
	x = max(x, float64(shown.gutter))
	if hit, ok := shown.hit(x, y, f.rowHeight); ok {
		const leftButton = 0
		if p.sendHit(hit, button, mods, protocol.MousePress, count, 0, 0, x, y) && button == leftButton {
			p.drag, p.dragButton = hit, button
		}
	}
}

func (p *pane) endDrag() {
	if p.drag.token != 0 {
		p.sendHit(p.drag, p.dragButton, 0, protocol.MouseRelease, 1, 0, 0, p.pointerX, p.pointerY)
		p.drag = textHit{}
	}
}

func (p *pane) sendHit(hit textHit, button, mods, event, clicks byte, sx, sy int8, x, y float64) bool {
	f, shown := p.frontend, p.shown
	row := uint16(clamp((shown.top+int(y))/f.rowHeight, 0, 65535))
	col := uint16(clamp((shown.left+int(x))/f.cellWidth, 0, 65535))
	return f.send(protocol.EncodeEditorTextEvent(shown.window.ID, hit.token, hit.index, hit.id, hit.offset, button, mods, event, clicks, sx, sy, row, col, protocol.NoTerminalCaretRow))
}

func (p presentedPane) hit(x, y float64, rowHeight int) (textHit, bool) {
	if len(p.rows) == 0 || p.token == 0 || x < float64(p.gutter) {
		return textHit{}, false
	}
	index := clamp(int(math.Floor((y-float64(p.textY))/float64(rowHeight))), 0, len(p.rows)-1)
	row := p.rows[index]
	position := int(math.Round((x - float64(p.gutter) + float64(p.horizontal)) * float64(pangoScale)))
	start, trailing, _ := row.layout.XYToIndex(position, pangoScale)
	if position < 0 {
		start, trailing = 0, 0
	}
	start = clamp(start, 0, len(row.row.Text))
	offset := utf16Length(row.row.Text[:start])
	for range trailing {
		if start >= len(row.row.Text) {
			break
		}
		r, n := utf8.DecodeRuneInString(row.row.Text[start:])
		start += n
		offset++
		if r > 0xffff {
			offset++
		}
	}
	return textHit{p.token, uint32(row.index), row.row.ID, offset}, true
}

func utf16Length(s string) (n uint32) {
	for _, r := range s {
		n++
		if r > 0xffff {
			n++
		}
	}
	return n
}

func characterOffset(s string, units uint32) (n int) {
	for _, r := range s {
		width := uint32(1)
		if r > 0xffff {
			width = 2
		}
		if units < width {
			break
		}
		units -= width
		n++
	}
	return n
}

func (p *pane) rowLayout(row protocol.WindowRow, i int) (*pango.Layout, columnOffsets) {
	if previous := i + p.top - p.shown.topRank; previous >= 0 && previous < len(p.shown.rows) {
		old := p.shown.rows[previous]
		if row.ID == old.row.ID && row.ContentHash == old.row.ContentHash && row.ID != 0 {
			return old.layout, old.columns
		}
	}
	columns := textColumns(row.Text)
	layout := p.view.CreatePangoLayout(row.Text)
	layout.SetFontDescription(p.frontend.font)
	layout.SetSingleParagraphMode(true)
	styleRow(layout, columns, row)
	return layout, columns
}

type columnOffsets []int

func textColumns(s string) columnOffsets {
	columns := make(columnOffsets, 0, len(s)+1)
	g := uniseg.NewGraphemes(s)
	for g.Next() {
		start, _ := g.Positions()
		for range g.Width() {
			columns = append(columns, start)
		}
	}
	return append(columns, len(s))
}

func (o columnOffsets) byteAt(column int) int { return o[clamp(column, 0, len(o)-1)] }

func textCaret(layout *pango.Layout, columns columnOffsets, col int, shape byte, cellWidth float64) (x, width float64) {
	index := columns.byteAt(col)
	if shape == 1 {
		strong, _ := layout.CursorPos(index)
		return float64(strong.X()) / float64(pangoScale), 2
	}
	r := layout.IndexToPos(index)
	left := min(r.X(), r.X()+r.Width())
	advance := math.Abs(float64(r.Width())) / float64(pangoScale)
	if advance == 0 {
		advance = cellWidth
	}
	return float64(left)/float64(pangoScale) + float64(max(0, col-len(columns)+1))*cellWidth, advance
}

func fillTextRange(cr *cairo.Context, layout *pango.Layout, columns columnOffsets, color uint32, start, end int, x, y, cellWidth, height float64) {
	if end <= start {
		return
	}
	first, last := columns.byteAt(start), columns.byteAt(end)
	if last > first {
		setSource(cr, color)
		fillLayoutRange(cr, layout, first, last, x, y, height)
	}
	eol := len(columns) - 1
	if end > eol {
		cursor, _ := textCaret(layout, columns, eol, 0, cellWidth)
		fill(cr, color, x+cursor+float64(max(start, eol)-eol)*cellWidth, y, float64(end-max(start, eol))*cellWidth, height)
	}
}

func styleRow(layout *pango.Layout, columns columnOffsets, row protocol.WindowRow) {
	if len(row.Spans) == 0 {
		return
	}
	attrs := pango.NewAttrList()
	for _, span := range row.Spans {
		start, end := uint(columns.byteAt(int(span.StartCol))), uint(columns.byteAt(int(span.EndCol)))
		if start >= end {
			continue
		}
		add := func(a *pango.Attribute) { a.SetStartIndex(start); a.SetEndIndex(end); attrs.Insert(a) }
		if span.FG != 0 {
			add(pango.NewAttrForeground(rgb(span.FG)))
		}
		if span.Attrs&1 != 0 {
			add(pango.NewAttrWeight(pango.WeightBold))
		}
		if span.Attrs&2 != 0 {
			add(pango.NewAttrStyle(pango.StyleItalic))
		}
		if span.Attrs&4 != 0 {
			add(pango.NewAttrUnderline(pango.UnderlineSingle))
		}
		if span.Attrs&8 != 0 {
			add(pango.NewAttrStrikethrough(true))
		}
		if span.Attrs&16 != 0 {
			add(pango.NewAttrUnderline(pango.UnderlineError))
		}
	}
	layout.SetAttributes(attrs)
}

func setSource(cr *cairo.Context, color uint32) {
	cr.SetSourceRGB(float64(color>>16&255)/255, float64(color>>8&255)/255, float64(color&255)/255)
}

func clamp(n, lo, hi int) int { return min(max(n, lo), hi) }
