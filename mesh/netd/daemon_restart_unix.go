//go:build !windows

package netd

import (
	"os"
	"syscall"

	"golang.org/x/sys/unix"
)

// executableByThisProcess asks the kernel whether this process, with its own
// user and groups, may execute path: mode bits alone do not say whose they are.
func executableByThisProcess(path string) bool {
	return unix.Access(path, unix.X_OK) == nil
}

func fileIdentity(info os.FileInfo) (dev, ino uint64) {
	if st, ok := info.Sys().(*syscall.Stat_t); ok {
		return uint64(st.Dev), uint64(st.Ino)
	}
	return 0, 0
}
