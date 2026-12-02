// Package reaper reaps orphaned zombies for PID 1 without stealing exit statuses from
// children that Go code started with os/exec and will Wait() on itself.
//
// A blind Wait4(-1) loop races with exec.Cmd.Wait and makes it fail with ECHILD
// ("wait: no child processes"). Instead, children started through Start/Run/CombinedOutput
// are registered while a lock is held, and the reaper only waits for zombie PIDs that are
// not registered.
package reaper

import (
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

var (
	mu      sync.Mutex
	tracked = map[int]struct{}{}
)

// Start starts cmd and registers its PID so the reaper leaves it alone until Forget.
func Start(cmd *exec.Cmd) error {
	mu.Lock()
	defer mu.Unlock()
	if err := cmd.Start(); err != nil {
		return err
	}
	tracked[cmd.Process.Pid] = struct{}{}
	return nil
}

// Forget unregisters a PID after its owner has waited for it.
func Forget(cmd *exec.Cmd) {
	if cmd == nil || cmd.Process == nil {
		return
	}
	mu.Lock()
	delete(tracked, cmd.Process.Pid)
	mu.Unlock()
}

// Wait waits for a command started with Start and unregisters it.
func Wait(cmd *exec.Cmd) error {
	err := cmd.Wait()
	Forget(cmd)
	return err
}

// Run is exec.Cmd.Run with registration.
func Run(cmd *exec.Cmd) error {
	if err := Start(cmd); err != nil {
		return err
	}
	return Wait(cmd)
}

// CombinedOutput is exec.Cmd.CombinedOutput with registration.
func CombinedOutput(cmd *exec.Cmd) ([]byte, error) {
	var b strings.Builder
	cmd.Stdout = &b
	cmd.Stderr = &b
	err := Run(cmd)
	return []byte(b.String()), err
}

// Loop reaps untracked zombies on every SIGCHLD (and periodically, in case signals coalesce).
func Loop() {
	ch := make(chan os.Signal, 32)
	signal.Notify(ch, syscall.SIGCHLD)
	go func() {
		tick := time.NewTicker(5 * time.Second)
		defer tick.Stop()
		for {
			select {
			case <-ch:
			case <-tick.C:
			}
			reapOrphans()
		}
	}()
}

func reapOrphans() {
	mu.Lock()
	defer mu.Unlock()
	self := os.Getpid()
	stats, _ := filepath.Glob("/proc/[0-9]*/stat")
	for _, p := range stats {
		b, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		// Format: pid (comm) state ppid ...; comm may contain spaces, so split after the last ')'.
		s := string(b)
		i := strings.LastIndexByte(s, ')')
		if i < 0 {
			continue
		}
		f := strings.Fields(s[i+1:])
		if len(f) < 2 || f[0] != "Z" {
			continue
		}
		ppid, _ := strconv.Atoi(f[1])
		pid, _ := strconv.Atoi(strings.Fields(s)[0])
		if ppid != self || pid <= 0 {
			continue
		}
		if _, ok := tracked[pid]; ok {
			continue
		}
		var ws syscall.WaitStatus
		_, _ = syscall.Wait4(pid, &ws, syscall.WNOHANG, nil)
	}
}
