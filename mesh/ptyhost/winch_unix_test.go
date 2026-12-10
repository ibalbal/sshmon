//go:build !windows

package ptyhost

import (
	"bytes"
	"os/exec"
	"strings"
	"testing"
	"time"

	"github.com/creack/pty"
)

func TestUnixPTYRefreshSizeDeliversSIGWINCHWhenUnchanged(t *testing.T) {
	// Use background sleep + wait so POSIX /bin/sh dispatches the WINCH trap immediately
	// rather than deferring trap execution until a foreground sleep exits.
	cmd := exec.Command("/bin/sh", "-c", `trap 'printf "GOT_WINCH_OK\n"' WINCH; printf "READY\n"; sleep 10 & wait $!`)
	ptmx, err := pty.StartWithSize(cmd, &pty.Winsize{Cols: 80, Rows: 24})
	if err != nil {
		t.Fatalf("pty.StartWithSize: %v", err)
	}
	h := &unixPTYHandle{cmd: cmd, ptmx: ptmx}
	defer func() {
		h.Terminate()
		_ = h.Close()
		_ = h.Wait()
	}()

	outCh := make(chan string, 32)
	go func() {
		buf := make([]byte, 1024)
		for {
			n, rerr := h.Read(buf)
			if n > 0 {
				outCh <- string(buf[:n])
			}
			if rerr != nil {
				return
			}
		}
	}()

	var seen bytes.Buffer
	waitSubstr := func(sub string, timeout time.Duration) bool {
		deadline := time.After(timeout)
		for !strings.Contains(seen.String(), sub) {
			select {
			case chunk := <-outCh:
				seen.WriteString(chunk)
			case <-deadline:
				return false
			}
		}
		return true
	}

	if !waitSubstr("READY", 3*time.Second) {
		t.Fatalf("shell did not emit READY; got %q", seen.String())
	}

	// Same dimensions (80x24): kernel TIOCSWINSZ alone suppresses SIGWINCH,
	// so RefreshSize MUST explicitly deliver SIGWINCH to the foreground process group.
	if err := h.RefreshSize(80, 24); err != nil {
		t.Fatalf("RefreshSize(80, 24): %v", err)
	}

	if !waitSubstr("GOT_WINCH_OK", 3*time.Second) {
		t.Fatalf("expected RefreshSize with unchanged (80,24) to deliver SIGWINCH; output=%q", seen.String())
	}
}
