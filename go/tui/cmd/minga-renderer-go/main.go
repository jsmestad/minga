package main

import (
	"context"
	"fmt"
	"io"
	"log"
	"os"
	"os/signal"
	"strings"
	"syscall"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/colorprofile"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/port"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/getminga/minga/go/tui/internal/terminal"
	"github.com/getminga/minga/go/tui/internal/ui"
)

func main() {
	log.SetOutput(os.Stderr)
	if err := run(); err != nil {
		log.Printf("[GO_TUI/error] %v", err)
		os.Exit(1)
	}
}

func run() error {
	tty, err := terminal.OpenTTY()
	if err != nil {
		return err
	}
	defer tty.Close()

	width, height := terminal.Size(tty)

	done := make(chan struct{})
	out := make(chan []byte, 128)

	filter := ui.NewInputFilter()
	// What the user forced is read once and taken out of the environment, so nothing this process starts inherits it.
	overrides := os.Getenv(terminal.OverridesVariable)
	_ = os.Unsetenv(terminal.OverridesVariable)
	model, problems := ui.NewWithTransport(width, height, out, done).WithTerminalOverrides(overrides)
	if len(problems) > 0 {
		log.Printf("[GO_TUI/warn] %s: ignored entries: %s", terminal.OverridesVariable, strings.Join(problems, "; "))
	}
	model = model.WithTerminalEnvironment(os.Getenv)
	if err := protocol.WritePacket(os.Stdout, model.ReadyPacket()); err != nil {
		return err
	}
	if err := protocol.WritePacket(os.Stdout, model.TerminalReportPacket()); err != nil {
		return err
	}
	ctx, stop := context.WithCancel(context.Background())
	defer stop()
	options := []tea.ProgramOption{
		tea.WithContext(ctx),
		tea.WithInput(terminal.NewKeyInput(tty)),
		tea.WithOutput(filter.TrackOutput(tty)),
		tea.WithFilter(filter.Filter),
		tea.WithPresentedInput(),
	}
	if profile, forced := model.ForcedColorProfile(colorprofile.Detect(tty, os.Environ())); forced {
		options = append(options, tea.WithColorProfile(profile))
	}
	program := tea.NewProgram(model, options...)
	stopHangup := quitOnHangup(program)
	defer stopHangup()
	if err := runSession(program, os.Stdin, os.Stdout, out, done, stop); err != nil {
		return err
	}
	sayFarewell(tty, model)
	return nil
}

// sayFarewell prints "Ciao." after Bubble Tea has restored the terminal, so it stays in the scrollback.
// Only a quit the BEAM ended in order says it; a hangup or a lost connection does not.
func sayFarewell(tty io.Writer, model ui.Model) {
	if model.FarewellRequested() {
		_, _ = fmt.Fprint(tty, generated.VoiceFarewell+"\r\n")
	}
}

// quitOnHangup quits the program gracefully on SIGHUP so Bubble Tea restores
// the terminal. Bubble Tea handles SIGINT and SIGTERM itself; without this,
// SIGHUP's default action kills the process with the terminal still in the
// alternate screen. A SIGHUP that was ignored at startup (nohup) stays ignored.
func quitOnHangup(program *tea.Program) (stop func()) {
	if signal.Ignored(syscall.SIGHUP) {
		return func() {}
	}
	hangup := make(chan os.Signal, 1)
	stopped := make(chan struct{})
	signal.Notify(hangup, syscall.SIGHUP)
	go func() {
		select {
		case <-hangup:
			program.Quit()
		case <-stopped:
		}
	}()
	return func() {
		signal.Stop(hangup)
		close(stopped)
	}
}

type programResult struct {
	err error
}

type workerResult struct {
	name string
	err  error
}

func runSession(program *tea.Program, reader io.ReadCloser, writer io.Writer, out chan []byte, done chan struct{}, stop func()) error {
	ended := make(chan workerResult, 3)
	programDone := make(chan programResult, 1)
	go func() {
		_, err := program.Run()
		programDone <- programResult{err: err}
		ended <- workerResult{name: "ui", err: err}
	}()

	readerJoined := make(chan error, 1)
	go func() {
		err := port.ReadPackets(reader,
			func(packet port.PacketMsg) { program.Send(packet) },
			func(log port.LogMsg) { program.Send(log) },
		)
		readerJoined <- err
		ended <- workerResult{name: "input", err: err}
	}()
	writerDone := make(chan error, 1)
	go func() {
		err := writePackets(writer, out)
		writerDone <- err
		close(writerDone)
		ended <- workerResult{name: "output", err: err}
	}()

	first := <-ended
	close(done)

	if first.name != "ui" {
		stop()
		<-programDone
	}

	close(out)
	_ = reader.Close()
	if closer, ok := writer.(io.Closer); ok {
		_ = closer.Close()
	}
	// After the UI quits, the terminal is already restored. The input worker can
	// still be blocked reading the BEAM's pipe, and closing a blocking pipe does
	// not interrupt that read. The BEAM keeps the pipe open until this process
	// exits (it waits for the exit after renderer_shutdown), so joining here
	// would deadlock. Process exit releases the worker.
	if first.name != "input" && first.name != "ui" {
		<-readerJoined
	}
	if first.name != "output" {
		<-writerDone
	}

	if first.err == nil {
		return nil
	}
	if first.name == "ui" {
		return first.err
	}
	return fmt.Errorf("%s transport failed: %w", first.name, first.err)
}

func writePackets(writer io.Writer, packets <-chan []byte) error {
	for packet := range packets {
		if err := protocol.WritePacket(writer, packet); err != nil {
			return err
		}
	}
	return nil
}
