//go:build darwin

package worktree

import (
	"context"
	"os"
	"os/exec"
)

// cloneDirectory attempts a zero-copy APFS clone via macOS `/bin/cp -cR`
// (which invokes libSystem's clonefile(2) without requiring cgo or raw syscall
// numbers). If APFS cloning is unsupported (e.g. cross-volume or non-APFS FS),
// any partial destination is removed and cloning falls back to safeCopyDir.
func cloneDirectory(ctx context.Context, src, dst string) (string, error) {
	if err := verifyCloneSourceTree(src); err != nil {
		return "", err
	}
	if err := ensureParentDir(dst); err != nil {
		return "", err
	}
	cmd := exec.CommandContext(ctx, "/bin/cp", "-cRP", "--", src, dst)
	if err := cmd.Run(); err == nil {
		if cerr := clampDotEnvFilesInTree(dst); cerr != nil {
			_ = os.RemoveAll(dst)
			return "", cerr
		}
		return CloneMethodAPFS, nil
	}
	if ctx.Err() != nil {
		_ = os.RemoveAll(dst)
		return "", ctx.Err()
	}
	// Clean up any partial output created before cp -cR failed, then fall back.
	_ = os.RemoveAll(dst)
	if err := safeCopyDir(ctx, src, dst, true); err != nil {
		_ = os.RemoveAll(dst)
		return "", err
	}
	return CloneMethodCopyFallback, nil
}
