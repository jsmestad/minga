package terminal

import (
	"bytes"
	"testing"

	"github.com/getminga/minga/go/internal/generated"
)

// decodeReport reads a terminal_report the way the BEAM does: opcode, body length, count, then feature and status pairs.
func decodeReport(t *testing.T, packet []byte) map[Feature]Status {
	t.Helper()
	if len(packet) < 4 || packet[0] != generated.OPTerminalReport {
		t.Fatalf("not a terminal_report: % x", packet)
	}
	bodyLen := int(packet[1])<<8 | int(packet[2])
	body := packet[3:]
	if len(body) != bodyLen || len(body) != 1+3*int(body[0]) {
		t.Fatalf("lengths disagree: body_len %d, body %d, count %d", bodyLen, len(body), body[0])
	}
	out := map[Feature]Status{}
	for i := 1; i+2 < len(body); i += 3 {
		out[Feature(body[i])] = Status(body[i+1])
	}
	return out
}

func TestTheReportIsExactlyTheCapabilitiesValue(t *testing.T) {
	caps := NewCapabilities()
	steps := []func(*Capabilities){
		func(*Capabilities) {},
		func(c *Capabilities) { c.Resolve(generated.TerminalFeatureTrueColor, true) },
		func(c *Capabilities) { c.Resolve(generated.TerminalFeatureKittyKeyboard, false) },
		func(c *Capabilities) { c.Resolve(generated.TerminalFeatureFocusReporting, true) },
		func(c *Capabilities) { c.Expire() },
	}
	for step, change := range steps {
		change(&caps)
		report := decodeReport(t, EncodeTerminalReport(caps))

		// Every entry of the value is in the report with its status, and the report holds nothing else:
		// what the BEAM lists is what the frontend's own choices read.
		entries := caps.Entries()
		if len(report) != len(entries) {
			t.Fatalf("step %d: the report has %d entries, the capabilities %d", step, len(report), len(entries))
		}
		for _, entry := range entries {
			if got, ok := report[entry.Feature]; !ok || got != entry.Status || got != caps.Status(entry.Feature) {
				t.Fatalf("step %d: feature %d reported as %d, the frontend acts on %d", step, entry.Feature, got, caps.Status(entry.Feature))
			}
		}
		// The third byte of each entry is how the frontend settled it.
		packet := EncodeTerminalReport(caps)
		for i, entry := range entries {
			if got := Source(packet[4+3*i+2]); got != caps.Source(entry.Feature) {
				t.Fatalf("step %d: feature %d source reported as %d, held as %d", step, entry.Feature, got, caps.Source(entry.Feature))
			}
		}
	}
}

func TestEqualCapabilitiesEncodeToEqualReports(t *testing.T) {
	first, second := NewCapabilities(), NewCapabilities()
	first.Resolve(generated.TerminalFeatureTrueColor, true)
	second.Resolve(generated.TerminalFeatureTrueColor, true)
	if !bytes.Equal(EncodeTerminalReport(first), EncodeTerminalReport(second)) {
		t.Fatal("the report must depend on the capabilities value alone")
	}
	// Each entry is feature, status, source. true_color (1) detected (2), answered by the terminal (1); then
	// styled_underlines (2), underline_color (3), kitty_keyboard (5), synchronized_output (10) and focus_reporting (11),
	// all pending (1) and unsettled (0).
	want := []byte{0x62, 0, 19, 6, 1, 2, 1, 2, 1, 0, 3, 1, 0, 5, 1, 0, 10, 1, 0, 11, 1, 0}
	if got := EncodeTerminalReport(first); !bytes.Equal(got, want) {
		t.Fatalf("report = % x, want % x", got, want)
	}
}
