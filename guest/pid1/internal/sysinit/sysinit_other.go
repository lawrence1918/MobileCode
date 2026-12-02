//go:build !linux

package sysinit

import (
	"runtime"
	"time"
)

// Config controls early PID 1 guest bootstrap behavior.
type Config struct {
	WorkspaceMountTag  string
	WorkspaceMountPath string
	ZramFraction       float64
	Hostname           string
	SlirpGuestIP       string
	SlirpGateway       string
	SlirpDNS           string
}

// DefaultConfig returns the standard MobileCode Debian guest init config.
func DefaultConfig() Config {
	return Config{
		WorkspaceMountTag:  "workspace",
		WorkspaceMountPath: "/workspace",
		ZramFraction:       0.50,
		Hostname:           "mobilecode-vm",
		SlirpGuestIP:       "10.0.2.15/24",
		SlirpGateway:       "10.0.2.2",
		SlirpDNS:           "10.0.2.3",
	}
}

// BootSummary records early init timing and status for the guest.ready event.
type BootSummary struct {
	BootDurationMs int64
	KernelRelease  string
	MemTotalKB     uint64
	ZramSizeKB     uint64
	WorkspaceReady bool
}

// Bootstrap is a safe host-OS no-op for local development and testing on macOS.
func Bootstrap(cfg Config) (*BootSummary, error) {
	start := time.Now()
	memKB := uint64(512 * 1024)
	zramKB := uint64(float64(memKB) * cfg.ZramFraction)
	return &BootSummary{
		BootDurationMs: time.Since(start).Milliseconds(),
		KernelRelease:  runtime.GOOS + "-" + runtime.GOARCH,
		MemTotalKB:     memKB,
		ZramSizeKB:     zramKB,
		WorkspaceReady: true,
	}, nil
}

// PowerOff is a no-op outside Linux PID 1.
func PowerOff() {}
