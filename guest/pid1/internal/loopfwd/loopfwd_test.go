package loopfwd

import (
	"testing"

	"mobilecode/guest/pid1/internal/protocol"
)

func TestDesired(t *testing.T) {
	socks := []protocol.ListeningPort{
		{Port: 1455, Address: "127.0.0.1", Protocol: "tcp"}, // codex login: relay
		{Port: 3000, Address: "0.0.0.0", Protocol: "tcp"},   // already reachable
		{Port: 3080, Address: "::1", Protocol: "tcp6"},      // dsh web on ::1 only
		{Port: 3080, Address: "127.0.0.1", Protocol: "tcp"}, // ...and 127.0.0.1: prefer v4
		{Port: 5173, Address: "127.0.0.1", Protocol: "tcp"}, // vite on localhost...
		{Port: 5173, Address: "10.0.2.15", Protocol: "tcp"}, // ...with our own relay
		{Port: 8080, Address: "127.0.0.1", Protocol: "tcp"}, // loopback +
		{Port: 8080, Address: "10.0.2.15", Protocol: "tcp"}, // someone else's eth0 bind
		{Port: 22, Address: "127.0.0.1", Protocol: "tcp"},   // privileged: skip
	}
	got := Desired(socks, "10.0.2.15", map[uint16]bool{5173: true})
	want := map[uint16]string{1455: "127.0.0.1", 3080: "127.0.0.1", 5173: "127.0.0.1"}
	if len(got) != len(want) {
		t.Fatalf("got %v, want %v", got, want)
	}
	for p, a := range want {
		if got[p] != a {
			t.Fatalf("port %d: got %q want %q (all: %v)", p, got[p], a, got)
		}
	}
}
