//go:build linux

package procmgr

import (
	"io"
	"os/exec"
	"syscall"

	"mobilecode/guest/pid1/internal/ptymgr"
)

func attachPTYStreams(cmd *exec.Cmd, pair *ptymgr.PTYPair) io.Reader {
	cmd.Stdin = pair.Slave
	cmd.Stdout = pair.Slave
	cmd.Stderr = pair.Slave
	return pair.Master
}

func configureSysProcAttr(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Setsid:  true,
		Setctty: true,
		Ctty:    0,
	}
}

func closeSlaveAfterStart(pair *ptymgr.PTYPair) {
	if pair.Slave != nil {
		_ = pair.Slave.Close()
		pair.Slave = nil
	}
}
