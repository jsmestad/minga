package protocol

import (
	"fmt"

	"github.com/getminga/minga/go/tui/internal/generated"
)

const (
	OutputLevelCount     = 4
	OutputSubsystemCount = 8
)

func decodeOutputDrawer(payload []byte) (generated.GuiOutputDrawerFields, int, error) {
	size := payloadLen32Size(payload)
	if size == 0 {
		return generated.GuiOutputDrawerFields{}, 0, fmt.Errorf("malformed output drawer: truncated payload")
	}
	drawer, end, err := generated.DecodeGuiOutputDrawerFields(payload, 5, size)
	if err != nil {
		return generated.GuiOutputDrawerFields{}, 0, fmt.Errorf("malformed output drawer: %w", err)
	}
	if end != size || drawer.Focused > 1 || drawer.Follow > 1 || drawer.ReplaceRows > 1 ||
		drawer.HeightPercent > 100 || drawer.LevelMask>>OutputLevelCount != 0 ||
		(drawer.Offer != 0 && drawer.StreamInstance == 0) ||
		(drawer.AnchorID != 0 && (drawer.Follow != 0 || drawer.AnchorID < drawer.FirstRetainedID)) ||
		(drawer.Offer == 0 && (drawer.Focused != 0 || len(drawer.Rows) != 0 || drawer.AnchorID != 0 ||
			drawer.ResumeGeneration != 0 || drawer.ScrollSequence != 0)) {
		return generated.GuiOutputDrawerFields{}, 0, fmt.Errorf("malformed output drawer: invalid offer or metadata")
	}
	var last uint32
	for _, row := range drawer.Rows {
		if row.ID <= last || row.ID < drawer.FirstRetainedID || row.Level >= OutputLevelCount ||
			row.Subsystem >= OutputSubsystemCount || row.HasSource > 1 {
			return generated.GuiOutputDrawerFields{}, 0, fmt.Errorf("malformed output drawer: invalid row")
		}
		last = row.ID
	}
	return drawer, size, nil
}
