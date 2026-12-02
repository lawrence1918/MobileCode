//go:build linux

package sysinit

import (
	"fmt"
	"log"
	"mobilecode/guest/pid1/internal/reaper"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// Config controls early PID 1 guest bootstrap behavior.
type Config struct {
	WorkspaceMountTag  string
	WorkspaceMountPath string
	ZramFraction       float64 // Default 0.50 (50% of VM RAM)
	Hostname           string
	SlirpGuestIP       string // Default 10.0.2.15/24
	SlirpGateway       string // Default 10.0.2.2
	SlirpDNS           string // Default 10.0.2.3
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

// Bootstrap initializes virtual filesystems, zram swap, Virtio-9P workspace, and Slirp network.
// Only runs full mount/reaper actions when running as PID 1 (or explicitly forced).
func Bootstrap(cfg Config) (*BootSummary, error) {
	start := time.Now()
	summary := &BootSummary{}

	if os.Getpid() == 1 {
		mountVirtualFS()
		setupHostname(cfg.Hostname)
		startZombieReaper()
	}

	summary.KernelRelease = readKernelRelease()
	summary.MemTotalKB = readMemTotalKB()

	if os.Getpid() == 1 {
		zramKB, err := setupZramSwap(summary.MemTotalKB, cfg.ZramFraction)
		if err != nil {
			log.Printf("[sysinit] zram setup warning: %v", err)
		} else {
			summary.ZramSizeKB = zramKB
		}

		if err := mountWorkspace9P(cfg.WorkspaceMountTag, cfg.WorkspaceMountPath); err != nil {
			log.Printf("[sysinit] virtio-9p workspace mount warning: %v", err)
		} else {
			summary.WorkspaceReady = true
		}

		configureSlirpNetwork(cfg)
	}

	summary.BootDurationMs = time.Since(start).Milliseconds()
	return summary, nil
}

// PowerOff cleanly flushes filesystems and halts the VM.
func PowerOff() {
	syscall.Sync()
	if os.Getpid() == 1 {
		_ = syscall.Reboot(syscall.LINUX_REBOOT_CMD_POWER_OFF)
	}
}

func mountVirtualFS() {
	mounts := []struct {
		source string
		target string
		fstype string
		flags  uintptr
		data   string
	}{
		{"proc", "/proc", "proc", syscall.MS_NOSUID | syscall.MS_NOEXEC | syscall.MS_NODEV, ""},
		{"sysfs", "/sys", "sysfs", syscall.MS_NOSUID | syscall.MS_NOEXEC | syscall.MS_NODEV, ""},
		{"devtmpfs", "/dev", "devtmpfs", syscall.MS_NOSUID, "mode=0755"},
		{"devpts", "/dev/pts", "devpts", syscall.MS_NOSUID | syscall.MS_NOEXEC, "gid=5,mode=0620"},
		{"tmpfs", "/run", "tmpfs", syscall.MS_NOSUID | syscall.MS_NODEV, "mode=0755,size=32m"},
		{"tmpfs", "/tmp", "tmpfs", syscall.MS_NOSUID | syscall.MS_NODEV, "mode=1777,size=64m"},
	}

	for _, m := range mounts {
		_ = os.MkdirAll(m.target, 0o755)
		if err := syscall.Mount(m.source, m.target, m.fstype, m.flags, m.data); err != nil {
			// Ignore EBUSY when already mounted by kernel or initramfs.
			if err != syscall.EBUSY {
				log.Printf("[sysinit] mount %s -> %s failed: %v", m.source, m.target, err)
			}
		}
	}
}

func setupHostname(hostname string) {
	if hostname == "" {
		hostname = "mobilecode-vm"
	}
	_ = syscall.Sethostname([]byte(hostname))
}

func startZombieReaper() {
	reaper.Loop()
}

// setupZramSwap configures /dev/zram0 at fraction (50%) of VM RAM to absorb build/npm spikes.
func setupZramSwap(memTotalKB uint64, fraction float64) (uint64, error) {
	if memTotalKB == 0 {
		return 0, fmt.Errorf("cannot determine MemTotal")
	}
	if fraction <= 0 || fraction > 0.8 {
		fraction = 0.50
	}
	zramKB := uint64(float64(memTotalKB) * fraction)
	zramBytes := zramKB * 1024

	// Load zram module if built as module; ignore failure if built-in.
	_ = reaper.Run(exec.Command("modprobe", "zram"))

	// Prefer zstd compression, fall back to lz4 or lzo.
	for _, algo := range []string{"zstd", "lz4", "lzo"} {
		if err := os.WriteFile("/sys/block/zram0/comp_algorithm", []byte(algo), 0o644); err == nil {
			break
		}
	}
	if err := os.WriteFile("/sys/block/zram0/disksize", []byte(strconv.FormatUint(zramBytes, 10)), 0o644); err != nil {
		return 0, fmt.Errorf("set zram0 disksize: %w", err)
	}
	if out, err := reaper.CombinedOutput(exec.Command("mkswap", "/dev/zram0")); err != nil {
		return 0, fmt.Errorf("mkswap zram0: %v (%s)", err, strings.TrimSpace(string(out)))
	}
	if out, err := reaper.CombinedOutput(exec.Command("swapon", "-p", "100", "/dev/zram0")); err != nil {
		return 0, fmt.Errorf("swapon zram0: %v (%s)", err, strings.TrimSpace(string(out)))
	}
	// Encourage swapping cold anonymous pages into zram before OOM.
	_ = os.WriteFile("/proc/sys/vm/swappiness", []byte("100"), 0o644)
	return zramKB, nil
}

func mountWorkspace9P(tag, target string) error {
	if tag == "" {
		tag = "workspace"
	}
	if target == "" {
		target = "/workspace"
	}
	if err := os.MkdirAll(target, 0o755); err != nil {
		return err
	}
	opts := "trans=virtio,version=9p2000.L,cache=mmap,msize=131072"
	if err := syscall.Mount(tag, target, "9p", 0, opts); err != nil && err != syscall.EBUSY {
		// Retry with loose cache if mmap fails on older host 9p implementation.
		if err2 := syscall.Mount(tag, target, "9p", 0, "trans=virtio,version=9p2000.L,cache=loose"); err2 != nil && err2 != syscall.EBUSY {
			return fmt.Errorf("9p mount failed: %v (fallback: %v)", err, err2)
		}
	}
	return nil
}

func configureSlirpNetwork(cfg Config) {
	// Bring up loopback and virtio-net eth0 with QEMU Slirp default subnet (10.0.2.0/24).
	_ = reaper.Run(exec.Command("ip", "link", "set", "lo", "up"))
	_ = reaper.Run(exec.Command("ip", "link", "set", "eth0", "up"))
	_ = reaper.Run(exec.Command("ip", "addr", "add", cfg.SlirpGuestIP, "dev", "eth0"))
	_ = reaper.Run(exec.Command("ip", "route", "add", "default", "via", cfg.SlirpGateway))

	if cfg.SlirpDNS != "" {
		resolv := fmt.Sprintf("nameserver %s\n", cfg.SlirpDNS)
		_ = os.WriteFile("/etc/resolv.conf", []byte(resolv), 0o644)
	}
}

func readKernelRelease() string {
	var uts syscall.Utsname
	if err := syscall.Uname(&uts); err != nil {
		return "unknown"
	}
	buf := make([]byte, 0, len(uts.Release))
	for _, c := range uts.Release {
		if c == 0 {
			break
		}
		buf = append(buf, byte(c))
	}
	return string(buf)
}

func readMemTotalKB() uint64 {
	b, err := os.ReadFile("/proc/meminfo")
	if err != nil {
		return 0
	}
	for _, line := range strings.Split(string(b), "\n") {
		if strings.HasPrefix(line, "MemTotal:") {
			fields := strings.Fields(line)
			if len(fields) >= 2 {
				v, _ := strconv.ParseUint(fields[1], 10, 64)
				return v
			}
		}
	}
	return 0
}
