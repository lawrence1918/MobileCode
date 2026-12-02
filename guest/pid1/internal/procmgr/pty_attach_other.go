//go:build !linux

package procmgr

import (
	"io"
	"os/exec"
	"syscall"

	"mobilecode/guest/pid1/internal/ptymgr"
)

func attachPTYStreams(cmd *exec.Cmd, pair *ptymgr.PTYPair) io.Reader {
	cmd.Stdin = pair.Slave
	cmd.Stdout = pair.SlaveWriter
	cmd.Stderr = pair.SlaveWriter
	return pair.MasterRead
}

func configureSysProcAttr(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Setpgid: true,
	}
}

func closeSlaveAfterStart(pair *ptymgr.PTYPair) {
	if pair.Slave != nil {
		_ = pair.Slave.Close()
		pair.Slave = nil
	}
	if pair.SlaveWriter != nil {
		_ = pair.SlaveWriter.Close()
		pair.SlaveWriter = nil
	}
}
