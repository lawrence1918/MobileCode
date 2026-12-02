package agent_test

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"mobilecode/guest/pid1/internal/agent"
	"mobilecode/guest/pid1/internal/protocol"
	"mobilecode/guest/pid1/internal/sysinit"
)

func TestDaemonEndToEndRPCAndApprovalHook(t *testing.T) {
	// Pipe pair for Channel 0 (raw PTY)
	ch0HostR, ch0GuestW := io.Pipe()
	ch0GuestR, ch0HostW := io.Pipe()
	defer ch0HostR.Close()
	defer ch0HostW.Close()

	// Pipe pair for Channel 1 (JSON-RPC)
	ch1HostR, ch1GuestW := io.Pipe()
	ch1GuestR, ch1HostW := io.Pipe()
	defer ch1HostR.Close()
	defer ch1HostW.Close()

	tmpDir := t.TempDir()
	// Keep Unix domain socket path short (< 104 bytes on macOS sun_path limit)
	sockPath := filepath.Join("/tmp", "mc-test-apr-"+time.Now().Format("150405.000")+".sock")
	t.Cleanup(func() { _ = os.Remove(sockPath) })

	d := agent.NewDaemon(agent.Config{
		Channel0Reader:    ch0GuestR,
		Channel0Writer:    ch0GuestW,
		Channel1Reader:    ch1GuestR,
		Channel1Writer:    ch1GuestW,
		ApprovalSockPath:  sockPath,
		TelemetryInterval: 5 * time.Second,
		PortScanInterval:  5 * time.Second,
		BootSummary: &sysinit.BootSummary{
			BootDurationMs: 420,
			KernelRelease:  "6.6-test",
			MemTotalKB:     524288,
			ZramSizeKB:     262144,
			WorkspaceReady: true,
		},
	})

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	go func() {
		_ = d.Run(ctx)
	}()

	hostCodec := protocol.NewFrameCodec(ch1HostR, ch1HostW)

	// 1. Expect guest.ready notification immediately
	readyMsg, err := hostCodec.ReadMessage()
	if err != nil {
		t.Fatalf("read guest.ready: %v", err)
	}
	if !readyMsg.IsNotification() || readyMsg.Method != protocol.MethodGuestReady {
		t.Fatalf("expected guest.ready, got %+v", readyMsg)
	}

	// 2. Test exec.run (zero-container-overhead Swift API fallback path)
	execReq, _ := protocol.NewRequest("h-1", protocol.MethodExecRun, protocol.ExecRunParams{
		ExecID:  "e-1",
		Command: "printf 'hello-mobilecode'",
		Shell:   true,
		Cwd:     tmpDir,
	})
	if err := hostCodec.WriteMessage(execReq); err != nil {
		t.Fatalf("write exec.run: %v", err)
	}

	execResp, err := hostCodec.ReadMessage()
	if err != nil {
		t.Fatalf("read exec.run resp: %v", err)
	}
	if execResp.Error != nil {
		t.Fatalf("exec.run returned error: %v", execResp.Error)
	}
	var execRes protocol.ExecRunResult
	if err := json.Unmarshal(execResp.Result, &execRes); err != nil {
		t.Fatalf("unmarshal execRes: %v", err)
	}
	if execRes.ExitCode != 0 || strings.TrimSpace(execRes.Stdout) != "hello-mobilecode" {
		t.Fatalf("unexpected exec result: %+v", execRes)
	}

	// 3. Test process.spawn + freeze (SIGSTOP) + resume (SIGCONT) + kill
	spawnReq, _ := protocol.NewRequest("h-2", protocol.MethodProcessSpawn, protocol.ProcessSpawnParams{
		SessionID: "sess-1",
		Harness:   "shell",
		Command:   "/bin/sh",
		Args:      []string{"-c", "echo READY_PTY; sleep 30"},
		Cwd:       tmpDir,
		Rows:      24,
		Cols:      80,
		AttachPTY: true,
	})
	_ = hostCodec.WriteMessage(spawnReq)
	spawnResp, err := hostCodec.ReadMessage()
	if err != nil || spawnResp.Error != nil {
		t.Fatalf("spawn failed: err=%v resp=%+v", err, spawnResp)
	}

	// Verify PTY output arrived on Channel 0
	buf := make([]byte, 128)
	n, err := ch0HostR.Read(buf)
	if err != nil || !strings.Contains(string(buf[:n]), "READY_PTY") {
		t.Fatalf("expected READY_PTY on Channel 0, got %q (err=%v)", string(buf[:n]), err)
	}

	// Freeze via SIGSTOP
	freezeReq, _ := protocol.NewRequest("h-3", protocol.MethodProcessFreeze, protocol.ProcessControlParams{SessionID: "sess-1"})
	_ = hostCodec.WriteMessage(freezeReq)
	freezeResp, err := hostCodec.ReadMessage()
	if err != nil || freezeResp.Error != nil {
		t.Fatalf("freeze failed: err=%v resp=%+v", err, freezeResp)
	}

	// Resume via SIGCONT
	resumeReq, _ := protocol.NewRequest("h-4", protocol.MethodProcessResume, protocol.ProcessControlParams{SessionID: "sess-1"})
	_ = hostCodec.WriteMessage(resumeReq)
	resumeResp, err := hostCodec.ReadMessage()
	if err != nil || resumeResp.Error != nil {
		t.Fatalf("resume failed: err=%v resp=%+v", err, resumeResp)
	}

	// Kill cleanly
	killReq, _ := protocol.NewRequest("h-5", protocol.MethodProcessKill, protocol.ProcessControlParams{SessionID: "sess-1", Signal: "SIGKILL"})
	_ = hostCodec.WriteMessage(killReq)
	// Drain until response h-5 (skipping any process.exited notification)
	for {
		m, err := hostCodec.ReadMessage()
		if err != nil {
			t.Fatalf("read after kill: %v", err)
		}
		if m.IsResponse() && *m.ID == "h-5" {
			break
		}
	}

	// 4. Test guest-side approval hook Unix socket -> Channel 1 approval.request -> Host decision
	// Wait briefly for approval socket file to be ready
	for i := 0; i < 20; i++ {
		if _, err := os.Stat(sockPath); err == nil {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}

	decisionDone := make(chan protocol.ApprovalDecisionResult, 1)
	go func() {
		conn, err := net.Dial("unix", sockPath)
		if err != nil {
			t.Errorf("dial approval sock: %v", err)
			return
		}
		defer conn.Close()
		_ = json.NewEncoder(conn).Encode(protocol.ApprovalRequestParams{
			RequestID:  "apr-99",
			SessionID:  "sess-1",
			ActionType: "shell_exec",
			Command:    "rm -rf ./build",
			Cwd:        "/workspace",
		})
		var dec protocol.ApprovalDecisionResult
		_ = json.NewDecoder(conn).Decode(&dec)
		decisionDone <- dec
	}()

	// Host receives approval.request on Channel 1 and approves it
	for {
		m, err := hostCodec.ReadMessage()
		if err != nil {
			t.Fatalf("read approval.request: %v", err)
		}
		if m.IsRequest() && m.Method == protocol.MethodApprovalRequest {
			reply, _ := protocol.NewResultResponse(*m.ID, protocol.ApprovalDecisionResult{
				RequestID: "apr-99",
				Approved:  true,
				Reason:    "User tapped Approve on iPhone",
			})
			_ = hostCodec.WriteMessage(reply)
			break
		}
	}

	select {
	case dec := <-decisionDone:
		if !dec.Approved || dec.RequestID != "apr-99" {
			t.Fatalf("unexpected approval decision: %+v", dec)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for approval decision")
	}
}
