package ui

import (
	"encoding/binary"
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"testing"
	"time"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/port"
)

// TestOpenFileReplay replays the frontend packets `bench/open_file_pipeline.exs` captured for the Go TUI and reports,
// for every packet of the open, the time to decode it, to apply it to the model, and to render the model's view.
//
// It runs only when MINGA_OPEN_REPLAY_DIR names the benchmark's `captures` directory. Results go to
// MINGA_OPEN_REPLAY_OUT, or to `go_replay.json` in that directory. Times are information only: they vary with load.
//
//	MINGA_OPEN_REPLAY_DIR=/tmp/open_file/captures go test ./internal/ui -run TestOpenFileReplay -count=1
func TestOpenFileReplay(t *testing.T) {
	dir := os.Getenv("MINGA_OPEN_REPLAY_DIR")
	if dir == "" {
		t.Skip("MINGA_OPEN_REPLAY_DIR is not set")
	}
	manifests, err := filepath.Glob(filepath.Join(dir, "tui_*.json"))
	if err != nil || len(manifests) == 0 {
		t.Fatalf("no tui_*.json manifests in %s (%v)", dir, err)
	}
	sort.Strings(manifests)

	results := make([]openReplayResult, 0, len(manifests))
	for _, manifestPath := range manifests {
		results = append(results, replayOpenCapture(t, manifestPath))
	}

	out := os.Getenv("MINGA_OPEN_REPLAY_OUT")
	if out == "" {
		out = filepath.Join(dir, "go_replay.json")
	}
	encoded, err := json.MarshalIndent(results, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(out, append(encoded, '\n'), 0o644); err != nil {
		t.Fatal(err)
	}
	for _, r := range results {
		t.Logf("%s: %d packets, %d bytes, decode %.2f ms, update %.2f ms, view %.2f ms, slowest packet %.2f ms",
			r.Workload, len(r.Packets), r.Bytes, r.DecodeMs, r.UpdateMs, r.ViewMs, r.SlowestPacketMs)
	}
	t.Logf("wrote %s", out)
}

type openReplayManifest struct {
	Workload          string `json:"workload"`
	Viewport          string `json:"viewport"`
	MeasureFromPacket int    `json:"measure_from_packet"`
}

type openReplayPacket struct {
	Index    int     `json:"index"`
	Bytes    int     `json:"bytes"`
	Commands int     `json:"commands"`
	DecodeMs float64 `json:"decode_ms"`
	UpdateMs float64 `json:"update_ms"`
	ViewMs   float64 `json:"view_ms"`
	// CacheHits and CacheMisses count the body lines this packet's compose reused or composed again.
	CacheHits   uint64 `json:"cache_hits"`
	CacheMisses uint64 `json:"cache_misses"`
}

type openReplayResult struct {
	Workload        string             `json:"workload"`
	Bytes           int                `json:"bytes"`
	DecodeMs        float64            `json:"decode_ms"`
	UpdateMs        float64            `json:"update_ms"`
	ViewMs          float64            `json:"view_ms"`
	SlowestPacketMs float64            `json:"slowest_packet_ms"`
	Packets         []openReplayPacket `json:"packets"`
}

func replayOpenCapture(t *testing.T, manifestPath string) openReplayResult {
	t.Helper()
	var manifest openReplayManifest
	raw, err := os.ReadFile(manifestPath)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw, &manifest); err != nil {
		t.Fatalf("%s: %v", manifestPath, err)
	}
	cols, rows := parseViewport(t, manifest.Viewport)
	packets := readOpenCapturePackets(t, strings.TrimSuffix(manifestPath, ".json")+".packets")

	// Motion would add frames that depend on the wall clock; the replay measures committed frames.
	model := withoutMotion(New(cols, rows, nil))
	warn := func(_ byte, text string) { t.Errorf("%s: decoder warning: %s", manifest.Workload, text) }
	result := openReplayResult{Workload: manifest.Workload}

	for i, packet := range packets {
		decodeStart := time.Now()
		commands := port.DecodePacket(packet, warn)
		decoded := time.Since(decodeStart)

		updateStart := time.Now()
		next, _ := model.Update(port.PacketMsg{Commands: commands})
		model = next.(Model)
		updated := time.Since(updateStart)

		// Bubble Tea renders the view after every message it handles.
		viewStart := time.Now()
		view := model.View()
		viewed := time.Since(viewStart)

		// The frame View returns must paint the same cells as composing it with the background layer.
		frameFastPath = false
		composed := model.View()
		frameFastPath = true
		if !sameCells(view.Content, composed.Content, int(cols), int(rows)) {
			t.Fatalf("%s packet %d: the frame without the compositor paints different cells", manifest.Workload, i)
		}

		// A cached body line must equal what composing it from scratch gives, frame by frame.
		fresh := model
		fresh.lineCache = newLineCache()
		if got, want := model.content(), fresh.content(); got != want {
			t.Fatalf("%s packet %d: the cached body differs from a fresh compose", manifest.Workload, i)
		}

		if i < manifest.MeasureFromPacket {
			continue
		}
		p := openReplayPacket{
			Index:       i,
			Bytes:       len(packet),
			Commands:    len(commands),
			DecodeMs:    replayMs(decoded),
			UpdateMs:    replayMs(updated),
			ViewMs:      replayMs(viewed),
			CacheHits:   model.lineCache.hits,
			CacheMisses: model.lineCache.misses,
		}
		result.Packets = append(result.Packets, p)
		result.Bytes += p.Bytes
		result.DecodeMs += p.DecodeMs
		result.UpdateMs += p.UpdateMs
		result.ViewMs += p.ViewMs
		if total := p.DecodeMs + p.UpdateMs + p.ViewMs; total > result.SlowestPacketMs {
			result.SlowestPacketMs = total
		}
	}
	if model.protocolError != "" {
		t.Fatalf("%s: protocol error: %s", manifest.Workload, model.protocolError)
	}
	return result
}

func readOpenCapturePackets(t *testing.T, path string) [][]byte {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var packets [][]byte
	for offset := 0; offset < len(raw); {
		if len(raw)-offset < 4 {
			t.Fatalf("%s: truncated packet length at %d", path, offset)
		}
		length := int(binary.BigEndian.Uint32(raw[offset:]))
		start := offset + 4
		if len(raw)-start < length {
			t.Fatalf("%s: truncated packet at %d", path, offset)
		}
		packets = append(packets, raw[start:start+length])
		offset = start + length
	}
	return packets
}

func parseViewport(t *testing.T, viewport string) (uint16, uint16) {
	t.Helper()
	parts := strings.Split(viewport, "x")
	if len(parts) != 2 {
		t.Fatalf("viewport %q is not COLSxROWS", viewport)
	}
	cols, err1 := strconv.Atoi(parts[0])
	rows, err2 := strconv.Atoi(parts[1])
	if err1 != nil || err2 != nil {
		t.Fatalf("viewport %q is not COLSxROWS", viewport)
	}
	return uint16(cols), uint16(rows)
}

func replayMs(d time.Duration) float64 { return float64(d.Microseconds()) / 1000 }

// BenchmarkOpenFileSmallFrame replays a Go TUI capture from `bench/open_file_pipeline.exs` and then measures one small
// frame, the last packet of the open, applied and rendered again and again. It runs only when MINGA_OPEN_REPLAY_DIR
// names a captures directory; MINGA_OPEN_REPLAY_WORKLOAD picks the capture (default tui_elixir_7000_cold_rep1).
func BenchmarkOpenFileSmallFrame(b *testing.B) {
	dir := os.Getenv("MINGA_OPEN_REPLAY_DIR")
	if dir == "" {
		b.Skip("MINGA_OPEN_REPLAY_DIR is not set")
	}
	workload := os.Getenv("MINGA_OPEN_REPLAY_WORKLOAD")
	if workload == "" {
		workload = "tui_elixir_7000_cold_rep1"
	}
	raw, err := os.ReadFile(filepath.Join(dir, workload+".json"))
	if err != nil {
		b.Fatal(err)
	}
	var manifest openReplayManifest
	if err := json.Unmarshal(raw, &manifest); err != nil {
		b.Fatal(err)
	}
	packets, err := readCapture(filepath.Join(dir, workload+".packets"))
	if err != nil {
		b.Fatal(err)
	}
	parts := strings.Split(manifest.Viewport, "x")
	cols, _ := strconv.Atoi(parts[0])
	rows, _ := strconv.Atoi(parts[1])
	model := withoutMotion(New(uint16(cols), uint16(rows), nil))
	warn := func(byte, string) {}
	for _, packet := range packets {
		next, _ := model.Update(port.PacketMsg{Commands: port.DecodePacket(packet, warn)})
		model = next.(Model)
	}
	last := packets[len(packets)-1]
	b.ResetTimer()
	for b.Loop() {
		next, _ := model.Update(port.PacketMsg{Commands: port.DecodePacket(last, warn)})
		model = next.(Model)
		_ = model.View()
	}
}

func readCapture(path string) ([][]byte, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var packets [][]byte
	for offset := 0; offset+4 <= len(raw); {
		length := int(binary.BigEndian.Uint32(raw[offset:]))
		start := offset + 4
		if start+length > len(raw) {
			break
		}
		packets = append(packets, raw[start:start+length])
		offset = start + length
	}
	return packets, nil
}

// sameCells reports whether two frames paint the same cells: the same text and style in every cell.
func sameCells(a, b string, cols, rows int) bool {
	draw := func(content string) *uv.ScreenBuffer {
		buffer := uv.NewScreenBuffer(cols, rows)
		buffer.Method = ansi.GraphemeWidth
		uv.NewStyledString(content).Draw(buffer, buffer.Bounds())
		return &buffer
	}
	left, right := draw(a), draw(b)
	for y := 0; y < rows; y++ {
		for x := 0; x < cols; x++ {
			l, r := left.CellAt(x, y), right.CellAt(x, y)
			if (l == nil) != (r == nil) || (l != nil && !l.Equal(r)) {
				return false
			}
		}
	}
	return true
}
