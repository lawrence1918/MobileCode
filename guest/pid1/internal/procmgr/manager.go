package procmgr

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"mobilecode/guest/pid1/internal/reaper"
	"os"
	"os/exec"
	"sync"
	"syscall"
	"time"

	"mobilecode/guest/pid1/internal/protocol"
	"mobilecode/guest/pid1/internal/ptymgr"
)

// ExitCallback is invoked when a managed PTY process exits.
type ExitCallback func(protocol.ProcessExitedParams)

type managedProc struct {
	sessionID string
	harness   string
	cwd       string
	cmd       *exec.Cmd
	pty       *ptymgr.PTYPair
	state     string // running | frozen | exited
	startedAt int64
}

// Manager supervises interactive harness processes and one-shot exec commands.
type Manager struct {
	mu           sync.RWMutex
	procs        map[string]*managedProc
	execCancels  map[string]context.CancelFunc
	router       *ptymgr.Channel0Router
	onExit       ExitCallback
	approvalSock string
}

// NewManager creates a process manager wired to a Channel 0 PTY router.
func NewManager(router *ptymgr.Channel0Router, approvalSock string, onExit ExitCallback) *Manager {
	return &Manager{
		procs:        make(map[string]*managedProc),
		execCancels:  make(map[string]context.CancelFunc),
		router:       router,
		onExit:       onExit,
		approvalSock: approvalSock,
	}
}

// Spawn launches a new managed process attached to a dedicated PTY.
func (m *Manager) Spawn(p protocol.ProcessSpawnParams) (*protocol.ProcessSpawnResult, error) {
	if p.SessionID == "" {
		return nil, errors.New("session_id is required")
	}
	if p.Command == "" {
		return nil, errors.New("command is required")
	}

	m.mu.Lock()
	if existing, ok := m.procs[p.SessionID]; ok && existing.state != "exited" {
		m.mu.Unlock()
		return nil, fmt.Errorf("session %s already has active process (pid %d)", p.SessionID, existing.cmd.Process.Pid)
	}
	m.mu.Unlock()

	rows, cols := p.Rows, p.Cols
	if rows == 0 {
		rows = 24
	}
	if cols == 0 {
		cols = 80
	}

	pair, err := ptymgr.Open(rows, cols)
	if err != nil {
		return nil, fmt.Errorf("open pty: %w", err)
	}

	cmd := exec.Command(p.Command, p.Args...)
	if p.Cwd != "" {
		cmd.Dir = p.Cwd
	}

	env := os.Environ()
	env = append(env,
		"TERM=xterm-256color",
		"COLORTERM=truecolor",
		"MOBILECODE_SESSION_ID="+p.SessionID,
		"MOBILECODE_APPROVAL_SOCK="+m.approvalSock,
	)
	for k, v := range p.Env {
		env = append(env, k+"="+v)
	}
	cmd.Env = env

	ptyReader := attachPTYStreams(cmd, pair)
	// Place each harness in its own process group so SIGSTOP/SIGCONT/SIGTERM
	// affect the harness and all child processes (e.g. node -> subshells).
	configureSysProcAttr(cmd)

	if err := reaper.Start(cmd); err != nil {
		pair.Close()
		return nil, fmt.Errorf("start command %q: %w", p.Command, err)
	}

	// Close slave FDs in parent after fork so EOF propagates cleanly on exit.
	closeSlaveAfterStart(pair)

	mp := &managedProc{
		sessionID: p.SessionID,
		harness:   p.Harness,
		cwd:       p.Cwd,
		cmd:       cmd,
		pty:       pair,
		state:     "running",
		startedAt: time.Now().Unix(),
	}

	m.mu.Lock()
	m.procs[p.SessionID] = mp
	m.mu.Unlock()

	if m.router != nil {
		m.router.Register(p.SessionID, pair.Master, ptyReader, p.AttachPTY)
	}

	go m.waitProcess(mp)

	return &protocol.ProcessSpawnResult{
		SessionID: p.SessionID,
		PID:       cmd.Process.Pid,
		State:     mp.state,
	}, nil
}

// Freeze sends SIGSTOP to the entire process group of sessionID.
func (m *Manager) Freeze(sessionID string) error {
	m.mu.Lock()
	mp, ok := m.procs[sessionID]
	if !ok || mp.state == "exited" {
		m.mu.Unlock()
		return fmt.Errorf("session %s not found or exited", sessionID)
	}
	pid := mp.cmd.Process.Pid
	m.mu.Unlock()

	if err := syscall.Kill(-pid, syscall.SIGSTOP); err != nil {
		// Fallback to direct pid if process group signaling fails.
		if err2 := syscall.Kill(pid, syscall.SIGSTOP); err2 != nil {
			return fmt.Errorf("SIGSTOP failed: %w", err)
		}
	}

	m.mu.Lock()
	if mp.state != "exited" {
		mp.state = "frozen"
	}
	m.mu.Unlock()
	return nil
}

// Resume sends SIGCONT to the entire process group of sessionID.
func (m *Manager) Resume(sessionID string) error {
	m.mu.Lock()
	mp, ok := m.procs[sessionID]
	if !ok || mp.state == "exited" {
		m.mu.Unlock()
		return fmt.Errorf("session %s not found or exited", sessionID)
	}
	pid := mp.cmd.Process.Pid
	m.mu.Unlock()

	if err := syscall.Kill(-pid, syscall.SIGCONT); err != nil {
		if err2 := syscall.Kill(pid, syscall.SIGCONT); err2 != nil {
			return fmt.Errorf("SIGCONT failed: %w", err)
		}
	}

	m.mu.Lock()
	if mp.state != "exited" {
		mp.state = "running"
	}
	m.mu.Unlock()
	return nil
}

// Kill terminates the process group using SIGTERM (default), SIGINT, or SIGKILL.
func (m *Manager) Kill(sessionID string, sigName string) error {
	m.mu.RLock()
	mp, ok := m.procs[sessionID]
	if !ok || mp.state == "exited" {
		m.mu.RUnlock()
		return fmt.Errorf("session %s not found or exited", sessionID)
	}
	pid := mp.cmd.Process.Pid
	wasFrozen := mp.state == "frozen"
	m.mu.RUnlock()

	sig := syscall.SIGTERM
	switch sigName {
	case "SIGKILL":
		sig = syscall.SIGKILL
	case "SIGINT":
		sig = syscall.SIGINT
	}

	// If frozen, send SIGCONT first so SIGTERM can be delivered cleanly.
	if wasFrozen && sig != syscall.SIGKILL {
		_ = syscall.Kill(-pid, syscall.SIGCONT)
	}
	if err := syscall.Kill(-pid, sig); err != nil {
		return syscall.Kill(pid, sig)
	}
	return nil
}

// Resize updates PTY window size for sessionID.
func (m *Manager) Resize(sessionID string, rows, cols uint16) error {
	m.mu.RLock()
	mp, ok := m.procs[sessionID]
	m.mu.RUnlock()
	if !ok || mp.state == "exited" {
		return fmt.Errorf("session %s not found or exited", sessionID)
	}
	return mp.pty.Resize(rows, cols)
}

// SwitchPTY attaches Channel 0 to sessionID.
func (m *Manager) SwitchPTY(sessionID string) error {
	if m.router == nil {
		return errors.New("pty router unavailable")
	}
	if !m.router.SwitchActive(sessionID) {
		return fmt.Errorf("session %s not registered on channel 0", sessionID)
	}
	return nil
}

// List returns metadata for all tracked non-exited processes.
func (m *Manager) List() []protocol.ProcessInfo {
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := make([]protocol.ProcessInfo, 0, len(m.procs))
	for _, mp := range m.procs {
		if mp.state == "exited" {
			continue
		}
		out = append(out, protocol.ProcessInfo{
			SessionID: mp.sessionID,
			Harness:   mp.harness,
			PID:       mp.cmd.Process.Pid,
			State:     mp.state,
			Cwd:       mp.cwd,
			StartedAt: mp.startedAt,
		})
	}
	return out
}

// ExecRun runs a lightweight one-shot command without launching a Node.js harness.
func (m *Manager) ExecRun(parentCtx context.Context, p protocol.ExecRunParams) (*protocol.ExecRunResult, error) {
	if p.Command == "" {
		return nil, errors.New("command is required")
	}
	timeout := 60 * time.Second
	if p.TimeoutMs > 0 {
		timeout = time.Duration(p.TimeoutMs) * time.Millisecond
	}
	ctx, cancel := context.WithTimeout(parentCtx, timeout)
	defer cancel()

	if p.ExecID != "" {
		m.mu.Lock()
		m.execCancels[p.ExecID] = cancel
		m.mu.Unlock()
		defer func() {
			m.mu.Lock()
			delete(m.execCancels, p.ExecID)
			m.mu.Unlock()
		}()
	}

	var cmd *exec.Cmd
	if p.Shell {
		cmd = exec.CommandContext(ctx, "/bin/sh", "-c", p.Command)
	} else {
		cmd = exec.CommandContext(ctx, p.Command, p.Args...)
	}
	if p.Cwd != "" {
		cmd.Dir = p.Cwd
	}
	if len(p.Env) > 0 {
		env := os.Environ()
		for k, v := range p.Env {
			env = append(env, k+"="+v)
		}
		cmd.Env = env
	}

	var stdout, stderr bytes.Buffer
	cmd.Stdout = &limitedWriter{w: &stdout, max: 512 * 1024}
	cmd.Stderr = &limitedWriter{w: &stderr, max: 256 * 1024}

	start := time.Now()
	err := reaper.Run(cmd)
	dur := time.Since(start).Milliseconds()

	exitCode := 0
	timedOut := errors.Is(ctx.Err(), context.DeadlineExceeded)
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			exitCode = exitErr.ExitCode()
		} else {
			exitCode = -1
		}
	}

	return &protocol.ExecRunResult{
		ExecID:     p.ExecID,
		ExitCode:   exitCode,
		Stdout:     stdout.String(),
		Stderr:     stderr.String(),
		DurationMs: dur,
		TimedOut:   timedOut,
	}, nil
}

// ExecCancel cancels an active ExecRun by exec_id.
func (m *Manager) ExecCancel(execID string) bool {
	m.mu.Lock()
	cancel, ok := m.execCancels[execID]
	m.mu.Unlock()
	if ok {
		cancel()
	}
	return ok
}

func (m *Manager) waitProcess(mp *managedProc) {
	err := reaper.Wait(mp.cmd)
	exitCode := 0
	sigStr := ""
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			exitCode = exitErr.ExitCode()
			if ws, ok := exitErr.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
				sigStr = ws.Signal().String()
			}
		} else {
			exitCode = -1
		}
	}

	m.mu.Lock()
	mp.state = "exited"
	m.mu.Unlock()

	if m.router != nil {
		m.router.Unregister(mp.sessionID)
	}
	mp.pty.Close()

	if m.onExit != nil {
		m.onExit(protocol.ProcessExitedParams{
			SessionID: mp.sessionID,
			PID:       mp.cmd.Process.Pid,
			ExitCode:  exitCode,
			Signal:    sigStr,
		})
	}
}

type limitedWriter struct {
	w       *bytes.Buffer
	max     int
	written int
}

func (l *limitedWriter) Write(p []byte) (int, error) {
	remaining := l.max - l.written
	if remaining <= 0 {
		return len(p), nil
	}
	if len(p) > remaining {
		_, _ = l.w.Write(p[:remaining])
		l.written += remaining
		return len(p), nil
	}
	n, err := l.w.Write(p)
	l.written += n
	return n, err
}

// ensure io import stays used across build tags
var _ io.Reader
