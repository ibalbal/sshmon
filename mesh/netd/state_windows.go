//go:build windows

package netd

import (
	"fmt"
	"os"
	"time"

	"golang.org/x/sys/windows"
)

func secureDirPermissions(_ string) error {
	// Windows user profile / AppData directories inherit current-user NTFS ACLs;
	// POSIX chmod 0700 does not apply to NTFS directories.
	return nil
}

func secureFilePermissions(_ string) error {
	// POSIX 0600 mode bits are not enforced via os.Chmod on Windows.
	return nil
}

func secureTempFilePermissions(_ *os.File) error {
	return nil
}

func replaceFileAtomic(tmpName, dstPath string) error {
	srcPtr, err := windows.UTF16PtrFromString(tmpName)
	if err != nil {
		return fmt.Errorf("encode temp path %s: %w", tmpName, err)
	}
	dstPtr, err := windows.UTF16PtrFromString(dstPath)
	if err != nil {
		return fmt.Errorf("encode dest path %s: %w", dstPath, err)
	}

	flags := uint32(windows.MOVEFILE_REPLACE_EXISTING | windows.MOVEFILE_WRITE_THROUGH)
	var lastErr error
	for attempt := 0; attempt < 5; attempt++ {
		if err := windows.MoveFileEx(srcPtr, dstPtr, flags); err == nil {
			return nil
		} else {
			lastErr = err
		}
		// If destination exists with read-only attribute, clear it and retry.
		if attrs, aerr := windows.GetFileAttributes(dstPtr); aerr == nil && attrs&windows.FILE_ATTRIBUTE_READONLY != 0 {
			_ = windows.SetFileAttributes(dstPtr, attrs&^windows.FILE_ATTRIBUTE_READONLY)
		}
		time.Sleep(time.Duration(attempt+1) * 15 * time.Millisecond)
	}

	// Final fallback: remove destination and rename.
	_ = os.Remove(dstPath)
	if err := os.Rename(tmpName, dstPath); err == nil {
		return nil
	}
	return fmt.Errorf("rename %s -> %s: %w", tmpName, dstPath, lastErr)
}
