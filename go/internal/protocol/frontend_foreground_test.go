package protocol

import (
	"bytes"
	"testing"
)

func TestEncodeFrontendForeground(t *testing.T) {
	if got := EncodeFrontendForeground(true); !bytes.Equal(got, []byte{0x13, 1}) {
		t.Fatalf("foreground = % x", got)
	}
	if got := EncodeFrontendForeground(false); !bytes.Equal(got, []byte{0x13, 0}) {
		t.Fatalf("background = % x", got)
	}
}
