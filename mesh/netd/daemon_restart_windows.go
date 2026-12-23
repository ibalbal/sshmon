//go:build windows

package netd

import "os"

// executableByThisProcess: Windows has no execute permission bit, so any
// regular file counts.
func executableByThisProcess(string) bool { return true }

// Windows locks a running executable, so size and mtime suffice there.
func fileIdentity(os.FileInfo) (dev, ino uint64) { return 0, 0 }
