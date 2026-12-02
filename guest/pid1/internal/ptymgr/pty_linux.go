//go:build linux

package ptymgr

import (
	"fmt"
	"os"
	"syscall"
	"unsafe"
)

const (
	ioctlTIOCGPTN   = 0x80045430
	ioctlTIOCSPTLCK = 0x40045431
	ioctlTIOCSWINSZ = 0x5414
)

type winsize struct {
	Rows uint16
	Cols uint16
	X    uint16
	Y    uint16
}

// PTYPair holds the master and slave ends of a Linux pseudo-terminal.
type PTYPair struct {
	Master *os.File
	Slave  *os.File
	Path   string
}

// Open allocates a new PTY master/slave pair via /dev/ptmx using zero third-party deps.
func Open(rows, cols uint16) (*PTYPair, error) {
	master, err := os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("open /dev/ptmx: %w", err)
	}

	var ptn uint32
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, master.Fd(), ioctlTIOCGPTN, uintptr(unsafe.Pointer(&ptn))); errno != 0 {
		master.Close()
		return nil, fmt.Errorf("TIOCGPTN failed: %w", errno)
	}

	var unlock int32 = 0
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, master.Fd(), ioctlTIOCSPTLCK, uintptr(unsafe.Pointer(&unlock))); errno != 0 {
		master.Close()
		return nil, fmt.Errorf("TIOCSPTLCK failed: %w", errno)
	}

	slavePath := fmt.Sprintf("/dev/pts/%d", ptn)
	slave, err := os.OpenFile(slavePath, os.O_RDWR|syscall.O_NOCTTY|syscall.O_CLOEXEC, 0)
	if err != nil {
		master.Close()
		return nil, fmt.Errorf("open %s: %w", slavePath, err)
	}

	pair := &PTYPair{
		Master: master,
		Slave:  slave,
		Path:   slavePath,
	}
	if rows > 0 && cols > 0 {
		_ = pair.Resize(rows, cols)
	}
	return pair, nil
}

// Resize updates the PTY window dimensions via TIOCSWINSZ.
func (p *PTYPair) Resize(rows, cols uint16) error {
	if p == nil || p.Master == nil {
		return nil
	}
	ws := winsize{Rows: rows, Cols: cols}
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, p.Master.Fd(), ioctlTIOCSWINSZ, uintptr(unsafe.Pointer(&ws)))
	if errno != 0 {
		return errno
	}
	return nil
}

// Close closes both master and slave descriptors.
func (p *PTYPair) Close() {
	if p.Slave != nil {
		_ = p.Slave.Close()
	}
	if p.Master != nil {
		_ = p.Master.Close()
	}
}
