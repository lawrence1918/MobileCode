package ptymgr

import (
	"io"
	"sync"
)

// Channel0Router multiplexes multiple session PTYs onto Virtio-Serial Channel 0 (/dev/vport0p1).
// Only one session is actively attached to Channel 0 at a time; inactive sessions keep draining
// into a ring buffer so background processes never block on full PTY buffers and recent output
// can be replayed when switched back.
type Channel0Router struct {
	mu          sync.RWMutex
	ch0Writer   io.Writer
	activeID    string
	sessions    map[string]*sessionStream
	ringMaxSize int
}

type sessionStream struct {
	id      string
	writer  io.Writer // writes user input into process PTY master
	ring    []byte
	ringCap int
	mu      sync.Mutex
}

// NewChannel0Router creates a Channel 0 router with a default 64KB scrollback replay buffer per session.
func NewChannel0Router(ch0Writer io.Writer) *Channel0Router {
	return &Channel0Router{
		ch0Writer:   ch0Writer,
		sessions:    make(map[string]*sessionStream),
		ringMaxSize: 64 * 1024,
	}
}

// Register attaches a session's PTY I/O to the router.
func (r *Channel0Router) Register(sessionID string, ptyInput io.Writer, ptyOutput io.Reader, attach bool) {
	ss := &sessionStream{
		id:      sessionID,
		writer:  ptyInput,
		ringCap: r.ringMaxSize,
	}
	r.mu.Lock()
	r.sessions[sessionID] = ss
	if attach || r.activeID == "" {
		r.activeID = sessionID
	}
	r.mu.Unlock()

	go r.pumpOutput(sessionID, ss, ptyOutput)
}

// Unregister removes a session from the router.
func (r *Channel0Router) Unregister(sessionID string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	delete(r.sessions, sessionID)
	if r.activeID == sessionID {
		r.activeID = ""
	}
}

// SwitchActive switches Channel 0 to target sessionID and replays buffered scrollback.
func (r *Channel0Router) SwitchActive(sessionID string) bool {
	r.mu.Lock()
	ss, ok := r.sessions[sessionID]
	if !ok {
		r.mu.Unlock()
		return false
	}
	r.activeID = sessionID
	w := r.ch0Writer
	r.mu.Unlock()

	if w != nil {
		ss.mu.Lock()
		replay := append([]byte(nil), ss.ring...)
		ss.mu.Unlock()
		if len(replay) > 0 {
			_, _ = w.Write(replay)
		}
	}
	return true
}

// ActiveSessionID returns the currently attached Channel 0 session ID.
func (r *Channel0Router) ActiveSessionID() string {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.activeID
}

// ForwardHostInput reads raw bytes from Virtio-Serial Channel 0 and writes them to the active PTY.
func (r *Channel0Router) ForwardHostInput(ch0Reader io.Reader) error {
	buf := make([]byte, 4096)
	for {
		n, err := ch0Reader.Read(buf)
		if n > 0 {
			r.WriteToActive(buf[:n])
		}
		if err != nil {
			return err
		}
	}
}

// WriteToActive sends input bytes to the active session's PTY master.
func (r *Channel0Router) WriteToActive(data []byte) {
	r.mu.RLock()
	ss := r.sessions[r.activeID]
	r.mu.RUnlock()
	if ss != nil && ss.writer != nil {
		_, _ = ss.writer.Write(data)
	}
}

func (r *Channel0Router) pumpOutput(sessionID string, ss *sessionStream, src io.Reader) {
	buf := make([]byte, 4096)
	for {
		n, err := src.Read(buf)
		if n > 0 {
			chunk := buf[:n]
			ss.appendRing(chunk)

			r.mu.RLock()
			isActive := r.activeID == sessionID
			w := r.ch0Writer
			r.mu.RUnlock()

			if isActive && w != nil {
				_, _ = w.Write(chunk)
			}
		}
		if err != nil {
			return
		}
	}
}

func (s *sessionStream) appendRing(data []byte) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(data) >= s.ringCap {
		s.ring = append([]byte(nil), data[len(data)-s.ringCap:]...)
		return
	}
	s.ring = append(s.ring, data...)
	if len(s.ring) > s.ringCap {
		s.ring = s.ring[len(s.ring)-s.ringCap:]
	}
}
