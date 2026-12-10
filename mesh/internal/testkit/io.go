package testkit

import (
	"os"
	"testing"
)

func ShortSocketTempDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp(ShortTestBaseDir(), "sm-pty-*")
	if err != nil {
		t.Fatalf("MkdirTemp: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
}
