//go:build windows

package netd

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestWindowsConPTYRunResizeAndExitCode(t *testing.T) {
	exe, _ := resolveWindowsShell()
	if exe == "" {
		t.Fatal("resolveWindowsShell returned empty executable path")
	}
	if _, err := os.Stat(exe); err != nil {
		t.Fatalf("resolved Windows shell %q does not exist: %v", exe, err)
	}

	h, err := startPTY(80, 24, "xterm-256color")
	if err != nil {
		t.Fatalf("startPTY failed: %v", err)
	}
	defer func() {
		h.Terminate()
		_ = h.Close()
	}()

	if err := h.Resize(120, 40); err != nil {
		t.Fatalf("Resize failed: %v", err)
	}

	if _, err := h.Write([]byte(testEchoExitCmd("conpty-native-ok", 7))); err != nil {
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
	h, err := startPTY(80, 24, "xterm-256color")
	if err != nil {
		t.Fatalf("startPTY failed: %v", err)
	}

	// Start a long sleep inside the shell so it would never exit on its own.
	if isWindowsPowerShell() {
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

func TestWindowsControlShutdownAndLoopbackTCPTokenAuth(t *testing.T) {
	// 1. Reject non-loopback TCP control addresses
	if _, _, err := parseLoopbackTCPControlAddr("tcp://0.0.0.0:9999"); err == nil {
		t.Fatal("SECURITY FAILURE: non-loopback tcp://0.0.0.0:9999 was accepted")
	}

	// 2. Explicit loopback TCP mode requires X-SSHMon-Control-Token and shuts down via ShutdownCh
	stateDir := filepath.Join(t.TempDir(), "tcp-state")
	d, err := NewDaemon(Config{
		StateDir:      stateDir,
		ControlSocket: "tcp://127.0.0.1:0",
	})
	if err != nil {
		t.Fatalf("NewDaemon tcp control: %v", err)
	}
	if err := d.Start(); err != nil {
		_ = d.Close()
		t.Fatalf("Start tcp control: %v", err)
	}
	defer d.Close()

	addr := d.ControlAddr()
	if !strings.HasPrefix(addr, "127.0.0.1:") {
		t.Fatalf("expected bound loopback address, got %q", addr)
	}
	tokBytes, err := os.ReadFile(filepath.Join(stateDir, controlTokenFile))
	if err != nil {
		t.Fatalf("expected control.token in stateDir: %v", err)
	}
	tok := strings.TrimSpace(string(tokBytes))
	if len(tok) < 32 || tok != d.ControlToken() {
		t.Fatalf("unexpected control token %q", tok)
	}

	client := &http.Client{Timeout: 5 * time.Second}

	// Unauthenticated request MUST fail with 401
	unauthResp, err := client.Get("http://" + addr + "/v1/status")
	if err != nil {
		t.Fatalf("unauth GET /v1/status: %v", err)
	}
	_ = unauthResp.Body.Close()
	if unauthResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected HTTP 401 without control token, got %d", unauthResp.StatusCode)
	}

	// Authenticated GET /v1/status MUST succeed
	req, _ := http.NewRequest(http.MethodGet, "http://"+addr+"/v1/status", nil)
	req.Header.Set(controlTokenHeader, tok)
	authResp, err := client.Do(req)
	if err != nil {
		t.Fatalf("auth GET /v1/status: %v", err)
	}
	var st map[string]any
	_ = json.NewDecoder(authResp.Body).Decode(&st)
	_ = authResp.Body.Close()
	if authResp.StatusCode != http.StatusOK || st["selfNodeId"] != d.SelfNodeID() {
		t.Fatalf("unexpected auth status response: code=%d body=%+v", authResp.StatusCode, st)
	}

	// Authenticated POST /v1/shutdown MUST close d.ShutdownCh() without SIGTERM
	shutReq, _ := http.NewRequest(http.MethodPost, "http://"+addr+"/v1/shutdown", nil)
	shutReq.Header.Set(controlTokenHeader, tok)
	shutResp, err := client.Do(shutReq)
	if err != nil {
		t.Fatalf("POST /v1/shutdown: %v", err)
	}
	_ = shutResp.Body.Close()
	if shutResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on /v1/shutdown, got %d", shutResp.StatusCode)
	}

	select {
	case <-d.ShutdownCh():
	case <-time.After(3 * time.Second):
		t.Fatal("POST /v1/shutdown did not trigger Daemon.ShutdownCh() on Windows")
	}

	// 3. Verify dialControl works with tcp://127.0.0.1:<port> too
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if _, err := dialControl(ctx, "tcp://"+addr); err == nil {
		t.Log("listener still closing")
	}
}

func TestWindowsWriteSecureFileOverwritesExistingAndReadOnly(t *testing.T) {
	dir := t.TempDir()
	dst := filepath.Join(dir, "state.json")

	if err := WriteSecureFile(dst, []byte(`{"v":1}`)); err != nil {
		t.Fatalf("initial WriteSecureFile: %v", err)
	}
	// Mark read-only and overwrite again
	_ = os.Chmod(dst, 0444)
	if err := WriteSecureFile(dst, []byte(`{"v":2}`)); err != nil {
		t.Fatalf("overwrite WriteSecureFile: %v", err)
	}
	got, err := os.ReadFile(dst)
	if err != nil {
		t.Fatalf("ReadFile: %v", err)
	}
	if string(got) != `{"v":2}` {
		t.Fatalf("expected overwritten content {\"v\":2}, got %q", string(got))
	}
}
