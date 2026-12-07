//go:build !darwin

package worktree

import (
	"context"
	"os"
)

// cloneDirectory falls back to a safe symlink-checked recursive copy on
// non-Darwin platforms where APFS clonefile(2) is unavailable.
func cloneDirectory(ctx context.Context, src, dst string) (string, error) {
	if err := verifyCloneSourceTree(src); err != nil {
		return "", err
	}
	if err := ensureParentDir(dst); err != nil {
		return "", err
	}
	if err := safeCopyDir(ctx, src, dst, true); err != nil {
		_ = os.RemoveAll(dst)
		return "", err
	}
	return CloneMethodCopyFallback, nil
}
