//go:build !unix

package sandbox

import (
	"fmt"
	"os"
	"path/filepath"
)

func openRegularNoFollow(filePath string) (*os.File, os.FileInfo, error) {
	linfo, err := os.Lstat(filePath)
	if err != nil {
		return nil, nil, err
	}
	if linfo.Mode()&os.ModeSymlink != 0 {
		return nil, nil, fmt.Errorf("%w: %s", ErrSymlinkForbidden, filepath.Base(filePath))
	}
	f, err := os.Open(filePath)
	if err != nil {
		return nil, nil, err
	}
	info, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return nil, nil, err
	}
	if !info.Mode().IsRegular() {
		_ = f.Close()
		return nil, nil, fmt.Errorf("%w: %s is not a regular file", ErrInvalidDevcontainer, filepath.Base(filePath))
	}
	return f, info, nil
}
