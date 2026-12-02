package main

import (
	"context"
	"flag"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"mobilecode/guest/pid1/internal/agent"
	"mobilecode/guest/pid1/internal/browsershim"
	"mobilecode/guest/pid1/internal/sysinit"
)

// Port names assigned by the host (`virtserialport,name=...`). The kernel names the device nodes
// /dev/vport<virtio-index>p<port>, where the virtio index depends on PCI enumeration order, so the
// default lookup goes through /sys/class/virtio-ports/*/name instead of a fixed path.
const (
	ch0PortName = "org.mobilecode.pty"
	ch1PortName = "org.mobilecode.acp"
)

func main() {
	// The kernel starts init with only HOME and TERM; tools such as mkswap/swapon/ip need a PATH.
	// ~/.local/bin holds user-installed CLIs such as Antigravity's agy.
	if os.Getenv("PATH") == "" {
		os.Setenv("PATH", "/root/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
	}
	if h := os.Getenv("HOME"); h == "" || h == "/" {
		os.Setenv("HOME", "/root")
	}
	if os.Getenv("LANG") == "" {
		os.Setenv("LANG", "C.UTF-8")
	}
	ch0Path := flag.String("ch0", "name:"+ch0PortName, "Virtio-Serial Channel 0 device path or name:<port name> (raw PTY stream)")
	ch1Path := flag.String("ch1", "name:"+ch1PortName, "Virtio-Serial Channel 1 device path or name:<port name> (JSON-RPC/ACP control bus)")
	approvalSock := flag.String("approval-sock", agent.DefaultApprovalSocket, "Unix socket path for guest approval hooks")
	zramFraction := flag.Float64("zram-fraction", 0.50, "Fraction of VM RAM allocated to zram swap")
	flag.Parse()

	cfg := sysinit.DefaultConfig()
	cfg.ZramFraction = *zramFraction

	bootSummary, err := sysinit.Bootstrap(cfg)
	if err != nil {
		log.Fatalf("[mobilecode-init] bootstrap failed: %v", err)
	}
	log.Printf("[mobilecode-init] boot ready in %dms (kernel=%s, mem=%dKB, zram=%dKB, ws=%v)",
		bootSummary.BootDurationMs, bootSummary.KernelRelease, bootSummary.MemTotalKB, bootSummary.ZramSizeKB, bootSummary.WorkspaceReady)

	if err := browsershim.Install(); err != nil {
		log.Printf("[mobilecode-init] browser shim: %v", err)
	}

	// Wait briefly for virtio-console char devices to appear if devtmpfs is still settling.
	ch0File := openDeviceWithRetry(*ch0Path, 5*time.Second)
	ch1File := openDeviceWithRetry(*ch1Path, 5*time.Second)
	if ch1File == nil {
		log.Fatalf("[mobilecode-init] failed to open control channel %s", *ch1Path)
	}
	defer ch1File.Close()
	if ch0File != nil {
		defer ch0File.Close()
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		<-sigCh
		cancel()
	}()

	daemon := agent.NewDaemon(agent.Config{
		Channel0Reader:    ch0File,
		Channel0Writer:    ch0File,
		Channel1Reader:    ch1File,
		Channel1Writer:    ch1File,
		ApprovalSockPath:  *approvalSock,
		TelemetryInterval: 2 * time.Second,
		PortScanInterval:  2 * time.Second,
		GuestIP:           strings.Split(cfg.SlirpGuestIP, "/")[0],
		WatchOpenURL:      true,
		BootSummary:       bootSummary,
		OnShutdown: func() {
			cancel()
			sysinit.PowerOff()
		},
	})

	if err := daemon.Run(ctx); err != nil && err != context.Canceled {
		log.Printf("[mobilecode-init] daemon exited with error: %v", err)
	}

	if os.Getpid() == 1 {
		sysinit.PowerOff()
	}
}

// resolveVirtioPort maps "name:<port name>" to its /dev/vportNpM node via sysfs.
func resolveVirtioPort(spec string) (string, bool) {
	name, ok := strings.CutPrefix(spec, "name:")
	if !ok {
		return spec, true
	}
	entries, _ := filepath.Glob("/sys/class/virtio-ports/*/name")
	for _, e := range entries {
		b, err := os.ReadFile(e)
		if err == nil && strings.TrimSpace(string(b)) == name {
			return "/dev/" + filepath.Base(filepath.Dir(e)), true
		}
	}
	return "", false
}

func openDeviceWithRetry(spec string, maxWait time.Duration) *os.File {
	deadline := time.Now().Add(maxWait)
	for {
		path, found := resolveVirtioPort(spec)
		if !found {
			if time.Now().After(deadline) {
				log.Printf("[mobilecode-init] virtio port %s not found", spec)
				return nil
			}
			time.Sleep(50 * time.Millisecond)
			continue
		}
		f, err := os.OpenFile(path, os.O_RDWR, 0)
		if err == nil {
			log.Printf("[mobilecode-init] opened %s (%s)", path, spec)
			return f
		}
		if time.Now().After(deadline) {
			log.Printf("[mobilecode-init] could not open %s: %v", path, err)
			return nil
		}
		time.Sleep(50 * time.Millisecond)
	}
}
