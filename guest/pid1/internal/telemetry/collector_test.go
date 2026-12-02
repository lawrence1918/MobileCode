package telemetry_test

import (
	"testing"

	"mobilecode/guest/pid1/internal/telemetry"
)

func TestParseMemInfoAndZram(t *testing.T) {
	meminfo := `MemTotal:         524288 kB
MemFree:          112000 kB
MemAvailable:     380000 kB
Buffers:           12000 kB
Cached:           150000 kB
`
	total, avail := telemetry.ParseMemInfo(meminfo)
	if total != 524288 || avail != 380000 {
		t.Fatalf("unexpected meminfo: total=%d avail=%d", total, avail)
	}

	mmStat := "67108864 20971520 22000000 0 22000000 0 0 0"
	origKB, compKB := telemetry.ParseZramMMStat(mmStat)
	if origKB != 65536 || compKB != 20480 {
		t.Fatalf("unexpected zram stats: orig=%d comp=%d", origKB, compKB)
	}
}

func TestParseProcNetTCP(t *testing.T) {
	// 0100007F:0BB8 => 127.0.0.1:3000 (state 0A = LISTEN)
	// 00000000:1435 => 0.0.0.0:5173 (state 0A = LISTEN)
	// 0100007F:1F90 => 127.0.0.1:8080 (state 01 = ESTABLISHED, should ignore)
	procTCP := `  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
   0: 0100007F:0BB8 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 12345
   1: 00000000:1435 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 12346
   2: 0100007F:1F90 0100007F:C000 01 00000000:00000000 00:00000000 00000000     0        0 12347
`
	ports := telemetry.ParseProcNetTCP(procTCP, false)
	if len(ports) != 2 {
		t.Fatalf("expected 2 listening ports, got %d: %+v", len(ports), ports)
	}
	if ports[0].Port != 3000 || ports[0].Address != "127.0.0.1" {
		t.Fatalf("unexpected port[0]: %+v", ports[0])
	}
	if ports[1].Port != 5173 || ports[1].Address != "0.0.0.0" {
		t.Fatalf("unexpected port[1]: %+v", ports[1])
	}
}
