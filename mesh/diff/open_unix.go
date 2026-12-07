//go:build unix

package diff

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"syscall"
)

func openRegularNoFollow(filePath string) (*os.File, os.FileInfo, error) {
	f, err := os.OpenFile(filePath, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		if errors.Is(err, syscall.ELOOP) || errors.Is(err, syscall.EMLINK) {
			return nil, nil, fmt.Errorf("%w: %s", ErrSymlinkForbidden, filepath.Base(filePath))
		}
		return nil, nil, err
	}
	info, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return nil, nil, err
	}
	if !info.Mode().IsRegular() {
		_ = f.Close()
		return nil, nil, fmt.Errorf("%w: store target is not a regular file", ErrInvalidComment)
	}
	return f, info, nil
}
