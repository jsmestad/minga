package main

import (
	"fmt"
	"io"
	"os"
	"runtime"

	"github.com/diamondburned/gotk4/pkg/gio/v2"
	"github.com/diamondburned/gotk4/pkg/glib/v2"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/tui/internal/port"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func main() {
	runtime.LockOSThread()
	if !gtk.InitCheck() {
		fmt.Fprintln(os.Stderr, "Minga GTK4 could not open a display. Check WAYLAND_DISPLAY or DISPLAY, or run minga --tui from a terminal.")
		os.Exit(1)
	}
	os.Exit(run(os.Stdin, os.Stdout))
}

func run(input io.Reader, output io.Writer) int {
	app := gtk.NewApplication("dev.mingacode.Minga", gio.ApplicationNonUnique)
	app.ConnectActivate(func() {
		done := make(chan struct{})
		out := make(chan []byte, 256)
		stop := func() { app.Quit() }
		app.ConnectShutdown(func() { close(done) })

		// A slow or closed output pipe never blocks the GTK main context. A full queue ends the session rather than dropping ordered input or acknowledgements.
		var closed bool
		send := func(packet []byte) bool {
			if closed || len(packet) == 0 {
				return false
			}
			select {
			case out <- packet:
				return true
			default:
				closed = true
				fmt.Fprintln(os.Stderr, "Minga GTK4: frontend output queue is full")
				stop()
				return false
			}
		}
		go func() {
			for {
				select {
				case <-done:
					return
				case packet := <-out:
					if err := protocol.WritePacket(output, packet); err != nil {
						glib.IdleAdd(stop)
						return
					}
				}
			}
		}()

		frontend := newFrontend(app, send, stop)
		go func() {
			// At most one packet is queued to GTK. The reader never touches widgets and cannot run ahead of publication.
			deliver := func(fn func()) {
				applied := make(chan struct{})
				glib.IdleAdd(func() {
					fn()
					close(applied)
				})
				select {
				case <-applied:
				case <-done:
				}
			}
			err := port.ReadPackets(input, func(msg port.PacketMsg) {
				deliver(func() { frontend.accept(msg.Commands) })
			}, func(msg port.LogMsg) {
				deliver(func() { send(protocol.EncodeLogMessage(msg.Level, msg.Text)) })
			})
			if err != nil {
				fmt.Fprintf(os.Stderr, "Minga GTK4: reading from editor: %v\n", err)
			}
			glib.IdleAdd(stop)
		}()
		frontend.window.Present()
	})
	return app.Run([]string{"minga-renderer-gtk"})
}
