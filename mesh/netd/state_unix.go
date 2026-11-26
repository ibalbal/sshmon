//go:build !windows

package netd

import (
	"fmt"
	"os"
)

func secureDirPermissions(dir string) error {
	if err := os.Chmod(dir, 0700); err != nil {
		return fmt.Errorf("chmod 0700 %s: %w", dir, err)
	}
	return nil
}

func secureFilePermissions(path string) error {
	if err := os.Chmod(path, 0600); err != nil {
		return fmt.Errorf("chmod 0600 %s: %w", path, err)
	}
	return nil
}

func secureTempFilePermissions(f *os.File) error {
	if err := f.Chmod(0600); err != nil {
		return fmt.Errorf("chmod temp: %w", err)
	}
	return nil
}

func replaceFileAtomic(tmpName, dstPath string) error {
	if err := os.Rename(tmpName, dstPath); err != nil {
		return fmt.Errorf("rename %s -> %s: %w", tmpName, dstPath, err)
	}
	return secureFilePermissions(dstPath)
}
