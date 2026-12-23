//go:build windows

package netd

import "os"

// Windows locks a running executable, so size and mtime suffice there.
func fileIdentity(os.FileInfo) (dev, ino uint64) { return 0, 0 }
