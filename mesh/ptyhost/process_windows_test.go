package ptyhost

import (
	"bytes"
	"os"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/internal/winshell"
	"strings"
	"testing"
	"time"
)

func TestWindowsConPTYRunResizeAndExitCode(t *testing.T) {
	exe, _ := winshell.Resolve()
	if exe == "" {
		t.Fatal("winshell.Resolve returned empty executable path")
	}
	if _, err := os.Stat(exe); err != nil {
		t.Fatalf("resolved Windows shell %q does not exist: %v", exe, err)
	}

	h, err := Start(80, 24, "xterm-256color")
	if err != nil {
		t.Fatalf("Start failed: %v", err)
	}
	defer func() {
		h.Terminate()
		_ = h.Close()
	}()

	if err := h.Resize(120, 40); err != nil {
		t.Fatalf("Resize failed: %v", err)
	}

	if _, err := h.Write([]byte(testkit.EchoExitCmd("conpty-native-ok", 7))); err != nil {
		t.Fatalf("Write to ConPTY failed: %v", err)
	}

	var out bytes.Buffer
	done := make(chan struct{})
	go func() {
		defer close(done)
		buf := make([]byte, 4096)
		for {
			n, rerr := h.Read(buf)
			if n > 0 {
				out.Write(buf[:n])
			}
			if rerr != nil {
				return
			}
		}
	}()

	select {
	case <-done:
	case <-time.After(12 * time.Second):
		h.Terminate()
		t.Fatalf("ConPTY read loop timed out; captured output=%q", out.String())
	}

	code := h.Wait()
	if code != 7 {
		t.Fatalf("expected ConPTY exit code 7, got %d (output=%q)", code, out.String())
	}
	if !strings.Contains(out.String(), "conpty-native-ok") {
		t.Fatalf("expected ConPTY output to contain 'conpty-native-ok', got %q", out.String())
	}
}

func TestWindowsConPTYTerminateCleansProcessTree(t *testing.T) {
	h, err := Start(80, 24, "xterm-256color")
	if err != nil {
		t.Fatalf("Start failed: %v", err)
	}

	// Start a long sleep inside the shell so it would never exit on its own.
	if testkit.IsWindowsPowerShell() {
		_, _ = h.Write([]byte("Start-Sleep -Seconds 60\r\n"))
	} else {
		_, _ = h.Write([]byte("ping -n 60 127.0.0.1 >nul\r\n"))
	}
	time.Sleep(250 * time.Millisecond)

	waitDone := make(chan int, 1)
	go func() {
		waitDone <- h.Wait()
	}()

	h.Terminate()
	_ = h.Close()

	select {
	case <-waitDone:
	case <-time.After(5 * time.Second):
		t.Fatal("ConPTY Terminate() failed to stop child process tree within 5s")
	}
}
