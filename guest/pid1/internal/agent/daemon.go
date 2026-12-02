package agent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"reflect"
	"sync"
	"sync/atomic"
	"time"

	"mobilecode/guest/pid1/internal/browsershim"
	"mobilecode/guest/pid1/internal/loopfwd"
	"mobilecode/guest/pid1/internal/procmgr"
	"mobilecode/guest/pid1/internal/protocol"
	"mobilecode/guest/pid1/internal/ptymgr"
	"mobilecode/guest/pid1/internal/sysinit"
	"mobilecode/guest/pid1/internal/telemetry"
)

const (
	// ProtocolVersion is advertised in guest.ready.
	ProtocolVersion = "1.0.0"
	// DefaultApprovalSocket is the local Unix socket used by mobilecode-hook to request host approvals.
	DefaultApprovalSocket = "/run/mobilecode-approval.sock"
)

// Config configures the guest PID 1 agent daemon.
type Config struct {
	Channel0Reader    io.Reader
	Channel0Writer    io.Writer
	Channel1Reader    io.Reader
	Channel1Writer    io.Writer
	ApprovalSockPath  string
	TelemetryInterval time.Duration
	PortScanInterval  time.Duration
	// GuestIP is the eth0 address Slirp hostfwd delivers to; loopback-only listeners are relayed
	// onto it. Empty disables the relay.
	GuestIP string
	// WatchOpenURL forwards browser-shim requests (see package browsershim) as guest.open_url.
	WatchOpenURL bool
	BootSummary  *sysinit.BootSummary
	OnShutdown   func()
}

// Daemon coordinates Channel 0 (PTY), Channel 1 (JSON-RPC/ACP), Telemetry, and Approval forwarding.
type Daemon struct {
	cfg       Config
	codec     *protocol.FrameCodec
	router    *ptymgr.Channel0Router
	procs     *procmgr.Manager
	telemetry *telemetry.Collector

	pendingMu  sync.Mutex
	pendingRPC map[string]chan *protocol.Message
	reqCounter atomic.Uint64

	lastPorts []protocol.ListeningPort
	relay     *loopfwd.Relay
}

// NewDaemon constructs a ready-to-run guest agent daemon.
func NewDaemon(cfg Config) *Daemon {
	if cfg.TelemetryInterval <= 0 {
		cfg.TelemetryInterval = 2 * time.Second
	}
	if cfg.PortScanInterval <= 0 {
		cfg.PortScanInterval = 2 * time.Second
	}
	if cfg.ApprovalSockPath == "" {
		cfg.ApprovalSockPath = DefaultApprovalSocket
	}

	d := &Daemon{
		cfg:        cfg,
		codec:      protocol.NewFrameCodec(cfg.Channel1Reader, cfg.Channel1Writer),
		router:     ptymgr.NewChannel0Router(cfg.Channel0Writer),
		telemetry:  telemetry.NewCollector(),
		pendingRPC: make(map[string]chan *protocol.Message),
	}

	if cfg.GuestIP != "" {
		d.relay = loopfwd.New(cfg.GuestIP)
	}
	d.procs = procmgr.NewManager(d.router, cfg.ApprovalSockPath, func(evt protocol.ProcessExitedParams) {
		d.sendNotification(protocol.MethodProcessExited, evt)
	})
	return d
}

// Run starts Channel 0 forwarding, approval hook listener, periodic telemetry, and Channel 1 RPC loop.
func (d *Daemon) Run(ctx context.Context) error {
	// Emit guest.ready immediately to signal Layer 2 host that VM boot completed.
	boot := d.cfg.BootSummary
	if boot == nil {
		boot = &sysinit.BootSummary{}
	}
	d.sendNotification(protocol.MethodGuestReady, protocol.GuestReadyParams{
		BootDurationMs: boot.BootDurationMs,
		KernelRelease:  boot.KernelRelease,
		MemTotalKB:     boot.MemTotalKB,
		ZramSizeKB:     boot.ZramSizeKB,
		WorkspacePath:  "/workspace",
		WorkspaceReady: boot.WorkspaceReady,
		ProtocolVer:    ProtocolVersion,
	})

	// Start Channel 0 host->PTY forwarding goroutine.
	if d.cfg.Channel0Reader != nil {
		go func() {
			if err := d.router.ForwardHostInput(d.cfg.Channel0Reader); err != nil && !errors.Is(err, io.EOF) {
				log.Printf("[agent] channel 0 reader stopped: %v", err)
			}
		}()
	}

	// Start local approval Unix domain socket for guest-side agent hooks (mobilecode-hook).
	go d.serveApprovalSocket(ctx)

	// Start periodic telemetry + listening port discovery.
	go d.runBackgroundLoops(ctx)

	if d.cfg.WatchOpenURL {
		go browsershim.Watch(ctx, 500*time.Millisecond, func(r browsershim.Request) {
			d.sendNotification(protocol.MethodGuestOpenURL, protocol.GuestOpenURLParams{SessionID: r.SessionID, URL: r.URL})
		})
	}

	// Main Channel 1 read loop.
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		default:
		}

		msg, err := d.codec.ReadMessage()
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return fmt.Errorf("channel 1 read error: %w", err)
		}

		if msg.IsResponse() {
			d.deliverResponse(msg)
			continue
		}
		if msg.IsRequest() {
			go d.handleRequest(ctx, msg)
		}
	}
}

// RequestHostApproval sends an approval.request RPC over Channel 1 and blocks until the iOS host decides.
func (d *Daemon) RequestHostApproval(ctx context.Context, req protocol.ApprovalRequestParams) (*protocol.ApprovalDecisionResult, error) {
	id := fmt.Sprintf("g-%d", d.reqCounter.Add(1))
	if req.RequestID == "" {
		req.RequestID = id
	}
	msg, err := protocol.NewRequest(id, protocol.MethodApprovalRequest, req)
	if err != nil {
		return nil, err
	}

	respCh := make(chan *protocol.Message, 1)
	d.pendingMu.Lock()
	d.pendingRPC[id] = respCh
	d.pendingMu.Unlock()
	defer func() {
		d.pendingMu.Lock()
		delete(d.pendingRPC, id)
		d.pendingMu.Unlock()
	}()

	if err := d.codec.WriteMessage(msg); err != nil {
		return nil, err
	}

	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case resp := <-respCh:
		if resp.Error != nil {
			return nil, resp.Error
		}
		var decision protocol.ApprovalDecisionResult
		if err := json.Unmarshal(resp.Result, &decision); err != nil {
			return nil, err
		}
		return &decision, nil
	}
}

func (d *Daemon) deliverResponse(msg *protocol.Message) {
	if msg.ID == nil {
		return
	}
	d.pendingMu.Lock()
	ch, ok := d.pendingRPC[*msg.ID]
	d.pendingMu.Unlock()
	if ok {
		select {
		case ch <- msg:
		default:
		}
	}
}

func (d *Daemon) handleRequest(ctx context.Context, msg *protocol.Message) {
	id := *msg.ID
	var (
		res     any
		err     error
		errCode = protocol.ErrCodeInternal
	)

	switch msg.Method {
	case protocol.MethodGuestPing:
		res = map[string]any{
			"pong":             true,
			"timestamp_unix":   time.Now().Unix(),
			"protocol_version": ProtocolVersion,
		}

	case protocol.MethodGuestShutdown:
		res = map[string]any{"shutting_down": true}
		d.sendResult(id, res)
		if d.cfg.OnShutdown != nil {
			go func() {
				time.Sleep(100 * time.Millisecond)
				d.cfg.OnShutdown()
			}()
		}
		return

	case protocol.MethodProcessSpawn:
		var p protocol.ProcessSpawnParams
		if err = json.Unmarshal(msg.Params, &p); err != nil {
			errCode = protocol.ErrCodeInvalidParams
			break
		}
		res, err = d.procs.Spawn(p)
		if err != nil {
			errCode = protocol.ErrCodeSpawnFailed
		}

	case protocol.MethodProcessFreeze:
		var p protocol.ProcessControlParams
		if err = json.Unmarshal(msg.Params, &p); err != nil {
			errCode = protocol.ErrCodeInvalidParams
			break
		}
		err = d.procs.Freeze(p.SessionID)
		if err != nil {
			errCode = protocol.ErrCodeProcessNotFound
		} else {
			res = map[string]any{"session_id": p.SessionID, "state": "frozen"}
		}

	case protocol.MethodProcessResume:
		var p protocol.ProcessControlParams
		if err = json.Unmarshal(msg.Params, &p); err != nil {
			errCode = protocol.ErrCodeInvalidParams
			break
		}
		err = d.procs.Resume(p.SessionID)
		if err != nil {
			errCode = protocol.ErrCodeProcessNotFound
		} else {
			res = map[string]any{"session_id": p.SessionID, "state": "running"}
		}

	case protocol.MethodProcessKill:
		var p protocol.ProcessControlParams
		if err = json.Unmarshal(msg.Params, &p); err != nil {
			errCode = protocol.ErrCodeInvalidParams
			break
		}
		err = d.procs.Kill(p.SessionID, p.Signal)
		if err != nil {
			errCode = protocol.ErrCodeProcessNotFound
		} else {
			res = map[string]any{"session_id": p.SessionID, "killed": true}
		}

	case protocol.MethodProcessList:
		res = map[string]any{"processes": d.procs.List()}

	case protocol.MethodProcessResize:
		var p protocol.ProcessResizeParams
		if err = json.Unmarshal(msg.Params, &p); err != nil {
			errCode = protocol.ErrCodeInvalidParams
			break
		}
		err = d.procs.Resize(p.SessionID, p.Rows, p.Cols)
		if err != nil {
			errCode = protocol.ErrCodeProcessNotFound
		} else {
			res = map[string]any{"resized": true}
		}

	case protocol.MethodProcessSwitch:
		var p protocol.ProcessControlParams
		if err = json.Unmarshal(msg.Params, &p); err != nil {
			errCode = protocol.ErrCodeInvalidParams
			break
		}
		err = d.procs.SwitchPTY(p.SessionID)
		if err != nil {
			errCode = protocol.ErrCodeProcessNotFound
		} else {
			res = map[string]any{"active_session_id": p.SessionID}
		}

	case protocol.MethodExecRun:
		var p protocol.ExecRunParams
		if err = json.Unmarshal(msg.Params, &p); err != nil {
			errCode = protocol.ErrCodeInvalidParams
			break
		}
		res, err = d.procs.ExecRun(ctx, p)

	case protocol.MethodExecCancel:
		var p protocol.ExecCancelParams
		if err = json.Unmarshal(msg.Params, &p); err != nil {
			errCode = protocol.ErrCodeInvalidParams
			break
		}
		cancelled := d.procs.ExecCancel(p.ExecID)
		res = map[string]any{"exec_id": p.ExecID, "cancelled": cancelled}

	case protocol.MethodTelemetryGet:
		res = d.telemetry.Snapshot(d.procs.List())

	case protocol.MethodNetworkGetPorts:
		res = protocol.NetworkPortsPayload{Ports: d.telemetry.ListeningPorts()}

	default:
		errCode = protocol.ErrCodeMethodNotFound
		err = fmt.Errorf("unknown method: %s", msg.Method)
	}

	if err != nil {
		_ = d.codec.WriteMessage(protocol.NewErrorResponse(id, errCode, err.Error()))
		return
	}
	d.sendResult(id, res)
}

func (d *Daemon) sendResult(id string, result any) {
	resp, err := protocol.NewResultResponse(id, result)
	if err != nil {
		_ = d.codec.WriteMessage(protocol.NewErrorResponse(id, protocol.ErrCodeInternal, err.Error()))
		return
	}
	_ = d.codec.WriteMessage(resp)
}

func (d *Daemon) sendNotification(method string, params any) {
	msg, err := protocol.NewNotification(method, params)
	if err != nil {
		return
	}
	_ = d.codec.WriteMessage(msg)
}

func (d *Daemon) runBackgroundLoops(ctx context.Context) {
	telTicker := time.NewTicker(d.cfg.TelemetryInterval)
	portTicker := time.NewTicker(d.cfg.PortScanInterval)
	defer telTicker.Stop()
	defer portTicker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-telTicker.C:
			snap := d.telemetry.Snapshot(d.procs.List())
			d.sendNotification(protocol.MethodGuestTelemetry, snap)
		case <-portTicker.C:
			sockets := d.telemetry.ListeningSockets()
			if d.relay != nil {
				d.relay.Sync(sockets)
			}
			ports := telemetry.DedupePorts(sockets)
			if !reflect.DeepEqual(ports, d.lastPorts) {
				d.lastPorts = ports
				d.sendNotification(protocol.MethodNetworkPortsChanged, protocol.NetworkPortsPayload{Ports: ports})
			}
		}
	}
}

// serveApprovalSocket exposes a local Unix socket so guest CLI hooks (e.g. Claude Code PreToolUse
// or Codex approval wrapper) can block synchronously until the iOS Host ApprovalGateway decides.
func (d *Daemon) serveApprovalSocket(ctx context.Context) {
	_ = os.Remove(d.cfg.ApprovalSockPath)
	ln, err := net.Listen("unix", d.cfg.ApprovalSockPath)
	if err != nil {
		log.Printf("[agent] approval socket listen failed (%s): %v", d.cfg.ApprovalSockPath, err)
		return
	}
	_ = os.Chmod(d.cfg.ApprovalSockPath, 0o666)
	defer func() {
		ln.Close()
		_ = os.Remove(d.cfg.ApprovalSockPath)
	}()

	go func() {
		<-ctx.Done()
		ln.Close()
	}()

	for {
		conn, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			continue
		}
		go d.handleApprovalConn(ctx, conn)
	}
}

func (d *Daemon) handleApprovalConn(ctx context.Context, conn net.Conn) {
	defer conn.Close()
	var req protocol.ApprovalRequestParams
	if err := json.NewDecoder(conn).Decode(&req); err != nil {
		_ = json.NewEncoder(conn).Encode(protocol.ApprovalDecisionResult{
			Approved: false,
			Reason:   "invalid approval request payload",
		})
		return
	}

	reqCtx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()

	decision, err := d.RequestHostApproval(reqCtx, req)
	if err != nil {
		_ = json.NewEncoder(conn).Encode(protocol.ApprovalDecisionResult{
			RequestID: req.RequestID,
			Approved:  false,
			Reason:    err.Error(),
		})
		return
	}
	_ = json.NewEncoder(conn).Encode(decision)
}
