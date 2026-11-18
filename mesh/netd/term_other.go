//go:build !darwin && !linux

package netd

import "os"

func makeTerminalRaw(_ *os.File) (func(), error) {
	return func() {}, nil
}
