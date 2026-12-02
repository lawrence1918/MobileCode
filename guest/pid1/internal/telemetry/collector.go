package telemetry

import (
	"encoding/hex"
	"fmt"
	"net"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"

	"mobilecode/guest/pid1/internal/protocol"
)

// Collector gathers guest RAM, zram, loadavg, process RSS, and listening TCP ports.
type Collector struct {
	ProcRoot string // Defaults to "/proc"
	SysRoot  string // Defaults to "/sys"
}

// NewCollector creates a telemetry collector pointing to standard Linux procfs/sysfs.
func NewCollector() *Collector {
	return &Collector{
		ProcRoot: "/proc",
		SysRoot:  "/sys",
	}
}

// Snapshot collects current guest memory, zram, load, and combines with active managed processes.
func (c *Collector) Snapshot(processes []protocol.ProcessInfo) protocol.TelemetrySnapshot {
	snap := protocol.TelemetrySnapshot{
		TimestampUnix: time.Now().Unix(),
		Processes:     make([]protocol.ProcessInfo, len(processes)),
	}

	if b, err := os.ReadFile(c.ProcRoot + "/meminfo"); err == nil {
		snap.MemTotalKB, snap.MemAvailKB = ParseMemInfo(string(b))
		if snap.MemTotalKB >= snap.MemAvailKB {
			snap.MemUsedKB = snap.MemTotalKB - snap.MemAvailKB
		}
	}

	if b, err := os.ReadFile(c.SysRoot + "/block/zram0/disksize"); err == nil {
		if bytes, err := strconv.ParseUint(strings.TrimSpace(string(b)), 10, 64); err == nil {
			snap.ZramTotalKB = bytes / 1024
		}
	}
	if b, err := os.ReadFile(c.SysRoot + "/block/zram0/mm_stat"); err == nil {
		origKB, compKB := ParseZramMMStat(string(b))
		snap.ZramUsedKB = origKB
		snap.ZramCompKB = compKB
	}

	if b, err := os.ReadFile(c.ProcRoot + "/loadavg"); err == nil {
		fields := strings.Fields(string(b))
		if len(fields) > 0 {
			snap.Load1, _ = strconv.ParseFloat(fields[0], 64)
		}
	}

	for i, p := range processes {
		if p.PID > 0 {
			p.RSSKB = c.ReadProcessRSSKB(p.PID)
		}
		snap.Processes[i] = p
	}
	return snap
}

// ReadProcessRSSKB reads VmRSS in KB from /proc/<pid>/status.
func (c *Collector) ReadProcessRSSKB(pid int) uint64 {
	b, err := os.ReadFile(fmt.Sprintf("%s/%d/status", c.ProcRoot, pid))
	if err != nil {
		return 0
	}
	return ParseProcessRSSKB(string(b))
}

// ListeningSockets returns every listening TCP/TCP6 socket (one entry per bound address).
func (c *Collector) ListeningSockets() []protocol.ListeningPort {
	var out []protocol.ListeningPort
	if b, err := os.ReadFile(c.ProcRoot + "/net/tcp"); err == nil {
		out = append(out, ParseProcNetTCP(string(b), false)...)
	}
	if b, err := os.ReadFile(c.ProcRoot + "/net/tcp6"); err == nil {
		out = append(out, ParseProcNetTCP(string(b), true)...)
	}
	return out
}

// ListeningPorts returns all TCP/TCP6 listening ports bound inside the guest, one per protocol+port.
// When a port is bound on several addresses (e.g. loopback plus the loopfwd relay on eth0) the
// loopback entry wins so the reported list stays stable.
func (c *Collector) ListeningPorts() []protocol.ListeningPort {
	return DedupePorts(c.ListeningSockets())
}

// DedupePorts collapses sockets to one entry per protocol+port, preferring loopback addresses.
func DedupePorts(sockets []protocol.ListeningPort) []protocol.ListeningPort {
	seen := make(map[string]protocol.ListeningPort)
	for _, p := range sockets {
		key := fmt.Sprintf("%s:%d", p.Protocol, p.Port)
		if cur, ok := seen[key]; ok {
			if ip := net.ParseIP(cur.Address); ip != nil && ip.IsLoopback() {
				continue
			}
		}
		seen[key] = p
	}
	out := make([]protocol.ListeningPort, 0, len(seen))
	for _, p := range seen {
		out = append(out, p)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Port == out[j].Port {
			return out[i].Protocol < out[j].Protocol
		}
		return out[i].Port < out[j].Port
	})
	return out
}

// ParseMemInfo extracts MemTotal and MemAvailable in KB from /proc/meminfo text.
func ParseMemInfo(content string) (totalKB, availKB uint64) {
	var memFree, buffers, cached uint64
	var hasAvail bool
	for _, line := range strings.Split(content, "\n") {
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		val, err := strconv.ParseUint(fields[1], 10, 64)
		if err != nil {
			continue
		}
		switch fields[0] {
		case "MemTotal:":
			totalKB = val
		case "MemAvailable:":
			availKB = val
			hasAvail = true
		case "MemFree:":
			memFree = val
		case "Buffers:":
			buffers = val
		case "Cached:":
			cached = val
		}
	}
	if !hasAvail {
		availKB = memFree + buffers + cached
	}
	return totalKB, availKB
}

// ParseZramMMStat parses /sys/block/zram0/mm_stat:
// field 0 = orig_data_size (bytes), field 1 = compr_data_size (bytes).
func ParseZramMMStat(content string) (origKB, compKB uint64) {
	fields := strings.Fields(content)
	if len(fields) < 2 {
		return 0, 0
	}
	origBytes, _ := strconv.ParseUint(fields[0], 10, 64)
	compBytes, _ := strconv.ParseUint(fields[1], 10, 64)
	return origBytes / 1024, compBytes / 1024
}

// ParseProcessRSSKB extracts VmRSS from /proc/<pid>/status content.
func ParseProcessRSSKB(content string) uint64 {
	for _, line := range strings.Split(content, "\n") {
		if strings.HasPrefix(line, "VmRSS:") {
			fields := strings.Fields(line)
			if len(fields) >= 2 {
				v, _ := strconv.ParseUint(fields[1], 10, 64)
				return v
			}
		}
	}
	return 0
}

// ParseProcNetTCP extracts sockets in TCP_LISTEN state ("0A") from /proc/net/tcp or tcp6.
func ParseProcNetTCP(content string, ipv6 bool) []protocol.ListeningPort {
	lines := strings.Split(content, "\n")
	var ports []protocol.ListeningPort
	proto := "tcp"
	if ipv6 {
		proto = "tcp6"
	}
	for i, line := range lines {
		if i == 0 {
			continue // header
		}
		fields := strings.Fields(line)
		if len(fields) < 4 {
			continue
		}
		// Column 3 is socket state; 0A == TCP_LISTEN
		if strings.ToUpper(fields[3]) != "0A" {
			continue
		}
		addrPort := strings.Split(fields[1], ":")
		if len(addrPort) != 2 {
			continue
		}
		portNum, err := strconv.ParseUint(addrPort[1], 16, 16)
		if err != nil || portNum == 0 {
			continue
		}
		addrStr := decodeProcIP(addrPort[0], ipv6)
		ports = append(ports, protocol.ListeningPort{
			Port:     uint16(portNum),
			Address:  addrStr,
			Protocol: proto,
		})
	}
	return ports
}

func decodeProcIP(hexAddr string, ipv6 bool) string {
	b, err := hex.DecodeString(hexAddr)
	if err != nil {
		return hexAddr
	}
	if !ipv6 && len(b) == 4 {
		// Linux /proc/net/tcp stores IPv4 in little-endian 32-bit word on little-endian CPUs (ARM64).
		ip := net.IPv4(b[3], b[2], b[1], b[0])
		return ip.String()
	}
	if ipv6 && len(b) == 16 {
		// Each 4-byte word is little-endian.
		out := make([]byte, 16)
		for w := 0; w < 4; w++ {
			out[w*4+0] = b[w*4+3]
			out[w*4+1] = b[w*4+2]
			out[w*4+2] = b[w*4+1]
			out[w*4+3] = b[w*4+0]
		}
		return net.IP(out).String()
	}
	return hexAddr
}
