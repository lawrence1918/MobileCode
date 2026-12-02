package protocol_test

import (
	"bytes"
	"encoding/json"
	"testing"

	"mobilecode/guest/pid1/internal/protocol"
)

func TestFrameCodecRoundTrip(t *testing.T) {
	var wire bytes.Buffer
	codec := protocol.NewFrameCodec(&wire, &wire)

	req, err := protocol.NewRequest("req-1", protocol.MethodProcessSpawn, protocol.ProcessSpawnParams{
		SessionID: "sess-a",
		Harness:   "claude-code",
		Command:   "claude",
		Cwd:       "/workspace/demo",
		Rows:      40,
		Cols:      120,
		AttachPTY: true,
	})
	if err != nil {
		t.Fatalf("NewRequest failed: %v", err)
	}
	if err := codec.WriteMessage(req); err != nil {
		t.Fatalf("WriteMessage failed: %v", err)
	}

	notif, err := protocol.NewNotification(protocol.MethodGuestReady, protocol.GuestReadyParams{
		BootDurationMs: 850,
		KernelRelease:  "6.6.14-arm64",
		MemTotalKB:     524288,
		ZramSizeKB:     262144,
		WorkspacePath:  "/workspace",
		WorkspaceReady: true,
		ProtocolVer:    "1.0.0",
	})
	if err != nil {
		t.Fatalf("NewNotification failed: %v", err)
	}
	if err := codec.WriteMessage(notif); err != nil {
		t.Fatalf("WriteMessage notif failed: %v", err)
	}

	got1, err := codec.ReadMessage()
	if err != nil {
		t.Fatalf("ReadMessage 1 failed: %v", err)
	}
	if !got1.IsRequest() || *got1.ID != "req-1" || got1.Method != protocol.MethodProcessSpawn {
		t.Fatalf("unexpected msg 1: %+v", got1)
	}
	var spawnParams protocol.ProcessSpawnParams
	if err := json.Unmarshal(got1.Params, &spawnParams); err != nil {
		t.Fatalf("unmarshal params: %v", err)
	}
	if spawnParams.SessionID != "sess-a" || spawnParams.Cols != 120 {
		t.Fatalf("unexpected spawn params: %+v", spawnParams)
	}

	got2, err := codec.ReadMessage()
	if err != nil {
		t.Fatalf("ReadMessage 2 failed: %v", err)
	}
	if !got2.IsNotification() || got2.Method != protocol.MethodGuestReady {
		t.Fatalf("unexpected msg 2: %+v", got2)
	}
}
