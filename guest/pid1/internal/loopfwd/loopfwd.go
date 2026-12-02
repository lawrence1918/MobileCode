// Package loopfwd makes guest services that only listen on loopback reachable through QEMU's
// user-mode network. Slirp `hostfwd` rules deliver connections to the guest's eth0 address
// (10.0.2.15), so an OAuth callback server on 127.0.0.1:1455 (codex login), `dsh web` on
// 127.0.0.1:3080 or a Vite dev server on localhost would never see them. For every port that is
// listening on loopback only, the relay listens on the eth0 address and pipes each connection to
// the loopback socket.
package loopfwd

import (
	"io"
	"log"
	"net"
	"strconv"
	"sync"
	"time"

	"mobilecode/guest/pid1/internal/protocol"
)

// MinPort skips privileged ports; nothing in the guest that needs relaying binds below it.
const MinPort = 1024

type Relay struct {
	bindIP    string
	mu        sync.Mutex
	listeners map[uint16]net.Listener
	failed    map[uint16]bool
}

// New returns a relay that listens on bindIP (the guest's eth0 IPv4 address).
func New(bindIP string) *Relay {
	return &Relay{bindIP: bindIP, listeners: map[uint16]net.Listener{}, failed: map[uint16]bool{}}
}

// Desired computes, from every listening socket in the guest, the ports to relay and the loopback
// address to dial for each. Pure so it can be unit-tested.
func Desired(sockets []protocol.ListeningPort, bindIP string, owned map[uint16]bool) map[uint16]string {
	loop := map[uint16]string{}
	exposed := map[uint16]bool{}
	for _, s := range sockets {
		ip := net.ParseIP(s.Address)
		if ip == nil || s.Port < MinPort {
			continue
		}
		switch {
		case ip.IsLoopback():
			// Prefer the IPv4 loopback when a server listens on both.
			if cur, ok := loop[s.Port]; !ok || (net.ParseIP(cur).To4() == nil && ip.To4() != nil) {
				loop[s.Port] = ip.String()
			}
		case ip.IsUnspecified():
			exposed[s.Port] = true
		case ip.String() == bindIP:
			if !owned[s.Port] {
				exposed[s.Port] = true
			}
		}
	}
	out := map[uint16]string{}
	for port, addr := range loop {
		if !exposed[port] {
			out[port] = addr
		}
	}
	return out
}

// Sync opens relays for newly loopback-only ports and closes relays whose target went away.
func (r *Relay) Sync(sockets []protocol.ListeningPort) {
	r.mu.Lock()
	defer r.mu.Unlock()
	owned := map[uint16]bool{}
	for p := range r.listeners {
		owned[p] = true
	}
	want := Desired(sockets, r.bindIP, owned)
	for port, l := range r.listeners {
		if _, ok := want[port]; !ok {
			l.Close()
			delete(r.listeners, port)
		}
	}
	for port := range r.failed {
		if _, ok := want[port]; !ok {
			delete(r.failed, port)
		}
	}
	for port, target := range want {
		if _, ok := r.listeners[port]; ok || r.failed[port] {
			continue
		}
		p := strconv.Itoa(int(port))
		l, err := net.Listen("tcp4", net.JoinHostPort(r.bindIP, p))
		if err != nil {
			log.Printf("[loopfwd] cannot relay %s:%s: %v", r.bindIP, p, err)
			r.failed[port] = true
			continue
		}
		r.listeners[port] = l
		go serve(l, net.JoinHostPort(target, p))
	}
}

// Close stops every relay listener.
func (r *Relay) Close() {
	r.mu.Lock()
	defer r.mu.Unlock()
	for port, l := range r.listeners {
		l.Close()
		delete(r.listeners, port)
	}
}

func serve(l net.Listener, target string) {
	for {
		c, err := l.Accept()
		if err != nil {
			return
		}
		go pipe(c, target)
	}
}

func pipe(c net.Conn, target string) {
	defer c.Close()
	up, err := net.DialTimeout("tcp", target, 5*time.Second)
	if err != nil {
		return
	}
	defer up.Close()
	done := make(chan struct{}, 2)
	half := func(dst, src net.Conn) {
		io.Copy(dst, src)
		if tc, ok := dst.(*net.TCPConn); ok {
			tc.CloseWrite()
		}
		done <- struct{}{}
	}
	go half(up, c)
	go half(c, up)
	<-done
	<-done
}
