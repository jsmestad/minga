package main

/*
#cgo pkg-config: gtk4
#include "accessible.h"
*/
import "C"

import (
	"runtime"
	"unsafe"

	"github.com/diamondburned/gotk4/pkg/cairo"
	"github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/diamondburned/gotk4/pkg/pangocairo"
)

const pangoScale = int(C.PANGO_SCALE)

func newAccessibleEditor() *gtk.DrawingArea {
	return glib.Take(unsafe.Pointer(C.minga_accessible_editor_new())).CastType(gtk.GTypeDrawingArea).(*gtk.DrawingArea)
}

func updateAccessibleEditor(view *gtk.DrawingArea, name, text string, caret, first, last int) {
	C.minga_accessible_editor_update(C.uintptr_t(view.Object.Native()), (*C.char)(unsafe.Pointer(unsafe.StringData(name))), C.size_t(len(name)), (*C.char)(unsafe.Pointer(unsafe.StringData(text))), C.size_t(len(text)), C.uint(caret), C.int(first), C.int(last))
	runtime.KeepAlive(view)
}

// GdkEvent is not a GObject. Pass the borrowed event directly from the controller to the input method.
func filterInputMethod(im *gtk.IMMulticontext, keys *gtk.EventControllerKey) bool {
	handled := C.minga_filter_input_method(C.uintptr_t(im.Object.Native()), C.uintptr_t(keys.Object.Native()))
	runtime.KeepAlive(im)
	runtime.KeepAlive(keys)
	return handled != 0
}

func showLayout(cr *cairo.Context, layout *pango.Layout) { pangocairo.ShowLayout(cr, layout) }
