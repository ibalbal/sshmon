//go:build !darwin && !linux && !windows

package netd

import "os"

func makeTerminalRaw(_ *os.File) (func(), error) {
	return func() {}, nil
}
