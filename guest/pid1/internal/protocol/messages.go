package protocol

// Method constants for Virtio-Serial Channel 1 (JSON-RPC 2.0 / ACP).
const (
	// Guest -> Host notifications
	MethodGuestReady          = "guest.ready"
	MethodGuestTelemetry      = "guest.telemetry"
	MethodProcessExited       = "process.exited"
	MethodNetworkPortsChanged = "network.ports_changed"
	MethodGuestOpenURL        = "guest.open_url"

	// Guest -> Host requests (expects response)
	MethodApprovalRequest = "approval.request"

	// Host -> Guest requests (expects response)
	MethodGuestPing       = "guest.ping"
	MethodGuestShutdown   = "guest.shutdown"
	MethodProcessSpawn    = "process.spawn"
	MethodProcessFreeze   = "process.freeze"
	MethodProcessResume   = "process.resume"
	MethodProcessKill     = "process.kill"
	MethodProcessList     = "process.list"
	MethodProcessResize   = "process.resize_pty"
	MethodProcessSwitch   = "process.switch_pty"
	MethodExecRun         = "exec.run"
	MethodExecCancel      = "exec.cancel"
	MethodTelemetryGet    = "telemetry.get"
	MethodNetworkGetPorts = "network.get_ports"
)

// GuestReadyParams is emitted once PID 1 finishes early init.
type GuestReadyParams struct {
	BootDurationMs int64  `json:"boot_duration_ms"`
	KernelRelease  string `json:"kernel_release"`
	MemTotalKB     uint64 `json:"mem_total_kb"`
	ZramSizeKB     uint64 `json:"zram_size_kb"`
	WorkspacePath  string `json:"workspace_path"`
	WorkspaceReady bool   `json:"workspace_ready"`
	ProtocolVer    string `json:"protocol_version"`
}

// GuestOpenURLParams is sent when a guest process asks for a browser ($BROWSER / xdg-open shim),
// typically with an OAuth authorization URL during a CLI login.
type GuestOpenURLParams struct {
	SessionID string `json:"session_id,omitempty"`
	URL       string `json:"url"`
}

// ProcessSpawnParams requests launching a harness or interactive shell attached to a PTY.
type ProcessSpawnParams struct {
	SessionID string            `json:"session_id"`
	Harness   string            `json:"harness"` // claude-code | codex | opencode | shell | custom
	Command   string            `json:"command"`
	Args      []string          `json:"args,omitempty"`
	Cwd       string            `json:"cwd"`
	Env       map[string]string `json:"env,omitempty"`
	Rows      uint16            `json:"rows"`
	Cols      uint16            `json:"cols"`
	AttachPTY bool              `json:"attach_pty"`
}

// ProcessSpawnResult returns spawned process metadata.
type ProcessSpawnResult struct {
	SessionID string `json:"session_id"`
	PID       int    `json:"pid"`
	State     string `json:"state"` // running | frozen | exited
}

// ProcessControlParams targets an existing managed session process.
type ProcessControlParams struct {
	SessionID string `json:"session_id"`
	Signal    string `json:"signal,omitempty"` // SIGTERM | SIGKILL | SIGINT
}

// ProcessResizeParams updates PTY dimensions.
type ProcessResizeParams struct {
	SessionID string `json:"session_id"`
	Rows      uint16 `json:"rows"`
	Cols      uint16 `json:"cols"`
}

// ProcessInfo describes a managed process for telemetry and scheduler tracking.
type ProcessInfo struct {
	SessionID string `json:"session_id"`
	Harness   string `json:"harness"`
	PID       int    `json:"pid"`
	State     string `json:"state"`
	RSSKB     uint64 `json:"rss_kb"`
	Cwd       string `json:"cwd"`
	StartedAt int64  `json:"started_at"`
}

// ProcessExitedParams notifies host when a managed process terminates.
type ProcessExitedParams struct {
	SessionID string `json:"session_id"`
	PID       int    `json:"pid"`
	ExitCode  int    `json:"exit_code"`
	Signal    string `json:"signal,omitempty"`
}

// ExecRunParams runs a one-shot non-interactive command (used by Swift API fallback engine).
type ExecRunParams struct {
	ExecID    string            `json:"exec_id"`
	Command   string            `json:"command"`
	Args      []string          `json:"args,omitempty"`
	Shell     bool              `json:"shell"`
	Cwd       string            `json:"cwd"`
	Env       map[string]string `json:"env,omitempty"`
	TimeoutMs int64             `json:"timeout_ms"`
}

// ExecRunResult returns captured output of a one-shot command.
type ExecRunResult struct {
	ExecID     string `json:"exec_id"`
	ExitCode   int    `json:"exit_code"`
	Stdout     string `json:"stdout"`
	Stderr     string `json:"stderr"`
	DurationMs int64  `json:"duration_ms"`
	TimedOut   bool   `json:"timed_out"`
}

// ExecCancelParams cancels an in-flight exec.run invocation.
type ExecCancelParams struct {
	ExecID string `json:"exec_id"`
}

// TelemetrySnapshot reports guest memory, zram, load, and managed processes.
type TelemetrySnapshot struct {
	TimestampUnix int64         `json:"timestamp_unix"`
	MemTotalKB    uint64        `json:"mem_total_kb"`
	MemAvailKB    uint64        `json:"mem_avail_kb"`
	MemUsedKB     uint64        `json:"mem_used_kb"`
	ZramTotalKB   uint64        `json:"zram_total_kb"`
	ZramUsedKB    uint64        `json:"zram_used_kb"`
	ZramCompKB    uint64        `json:"zram_comp_kb"`
	Load1         float64       `json:"load_1"`
	Processes     []ProcessInfo `json:"processes"`
}

// ListeningPort represents a TCP port open inside the guest for Slirp forwarding discovery.
type ListeningPort struct {
	Port     uint16 `json:"port"`
	Address  string `json:"address"`
	Protocol string `json:"protocol"` // tcp | tcp6
}

// NetworkPortsPayload lists currently bound listening ports inside the guest.
type NetworkPortsPayload struct {
	Ports []ListeningPort `json:"ports"`
}

// ApprovalRequestParams is sent from Guest -> Host when an agent attempts a sensitive action.
type ApprovalRequestParams struct {
	RequestID  string            `json:"request_id"`
	SessionID  string            `json:"session_id"`
	ActionType string            `json:"action_type"` // shell_exec | file_write | file_delete | git_push | network
	Command    string            `json:"command,omitempty"`
	FilePath   string            `json:"file_path,omitempty"`
	Cwd        string            `json:"cwd,omitempty"`
	Metadata   map[string]string `json:"metadata,omitempty"`
}

// ApprovalDecisionResult is returned by Host -> Guest.
type ApprovalDecisionResult struct {
	RequestID string `json:"request_id"`
	Approved  bool   `json:"approved"`
	Reason    string `json:"reason,omitempty"`
}
