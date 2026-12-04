package terminal

import "github.com/getminga/minga/go/internal/generated"

// EncodeTerminalReport encodes the complete capabilities the terminal renderer acts on.
// The wire body is the count followed by feature, status, and source bytes for each entry.
func EncodeTerminalReport(capabilities Capabilities) []byte {
	entries := capabilities.Entries()
	bodyLen := 1 + 3*len(entries)
	out := make([]byte, 0, 3+bodyLen)
	out = append(out, generated.OPTerminalReport, byte(bodyLen>>8), byte(bodyLen), byte(len(entries)))
	for _, entry := range entries {
		out = append(out, byte(entry.Feature), byte(entry.Status), byte(entry.Source))
	}
	return out
}
