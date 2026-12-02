//go:build !linux

package ptymgr

import (
	"os"
)

// PTYPair holds a portable pipe-backed fallback for macOS/non-Linux testing.
type PTYPair struct {
	Master      *os.File
	Slave       *os.File
	SlaveWriter *os.File
	MasterRead  *os.File
	Path        string
	LastRows    uint16
	LastCols    uint16
}

// Open creates a pipe pair for testing process I/O on non-Linux hosts.
func Open(rows, cols uint16) (*PTYPair, error) {
	// Pipe for stdin (Master -> Slave)
	slaveIn, masterOut, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	// Pipe for stdout/stderr (SlaveWriter -> MasterRead)
	masterIn, slaveOut, err := os.Pipe()
	if err != nil {
		slaveIn.Close()
		masterOut.Close()
		return nil, err
	}
	return &PTYPair{
		Master:      masterOut,
		Slave:       slaveIn,
		SlaveWriter: slaveOut,
		MasterRead:  masterIn,
		Path:        "mock-pty",
		LastRows:    rows,
		LastCols:    cols,
	}, nil
}

// Resize stores dimensions in non-Linux test mode.
func (p *PTYPair) Resize(rows, cols uint16) error {
	p.LastRows = rows
	p.LastCols = cols
	return nil
}

// Close closes all pipe ends.
func (p *PTYPair) Close() {
	for _, f := range []*os.File{p.Slave, p.Master, p.SlaveWriter, p.MasterRead} {
		if f != nil {
			_ = f.Close()
		}
	}
}
