package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"net"
	"os"

	"mobilecode/guest/pid1/internal/agent"
	"mobilecode/guest/pid1/internal/protocol"
)

// mobilecode-hook is a lightweight CLI helper invoked by guest Agent hooks (e.g. Claude Code
// PreToolUse hook or Codex shell wrapper). It connects to PID 1 over /run/mobilecode-approval.sock,
// forwards the action over Virtio-Serial Channel 1 to the iOS Host ApprovalGateway, and exits 0
// if approved or exit code 2 (blocked) if denied.
func main() {
	actionType := flag.String("action", "shell_exec", "Action type: shell_exec|file_write|file_delete|git_push|network")
	command := flag.String("command", "", "Shell command to approve")
	filePath := flag.String("file", "", "Target file path to approve")
	cwd := flag.String("cwd", "", "Working directory")
	sockPath := flag.String("sock", "", "Approval Unix socket path (defaults to MOBILECODE_APPROVAL_SOCK)")
	flag.Parse()

	if *sockPath == "" {
		*sockPath = os.Getenv("MOBILECODE_APPROVAL_SOCK")
		if *sockPath == "" {
			*sockPath = agent.DefaultApprovalSocket
		}
	}
	if *cwd == "" {
		*cwd, _ = os.Getwd()
	}
	sessionID := os.Getenv("MOBILECODE_SESSION_ID")

	conn, err := net.Dial("unix", *sockPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[mobilecode-hook] failed to connect to approval daemon: %v\n", err)
		os.Exit(2)
	}
	defer conn.Close()

	req := protocol.ApprovalRequestParams{
		SessionID:  sessionID,
		ActionType: *actionType,
		Command:    *command,
		FilePath:   *filePath,
		Cwd:        *cwd,
	}
	if err := json.NewEncoder(conn).Encode(req); err != nil {
		fmt.Fprintf(os.Stderr, "[mobilecode-hook] failed to send approval request: %v\n", err)
		os.Exit(2)
	}

	var decision protocol.ApprovalDecisionResult
	if err := json.NewDecoder(conn).Decode(&decision); err != nil {
		fmt.Fprintf(os.Stderr, "[mobilecode-hook] failed to read approval decision: %v\n", err)
		os.Exit(2)
	}

	if !decision.Approved {
		fmt.Fprintf(os.Stderr, "[mobilecode-hook] action denied by iOS host: %s\n", decision.Reason)
		os.Exit(2)
	}
	os.Exit(0)
}
