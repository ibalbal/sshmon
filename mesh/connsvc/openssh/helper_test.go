//go:build (darwin && !ios) || linux

package openssh

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/conn"
)

func startHelperSocket(t *testing.T, h http.Handler) {
	t.Helper()
	tmp, err := os.MkdirTemp("/tmp", "at-ipc-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(tmp) })
	path := filepath.Join(tmp, "control")
	listener, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	server := &http.Server{Handler: h}
	t.Cleanup(func() { _ = server.Close() })
	go server.Serve(listener)
	t.Setenv(helperTokenEnv, "helper-token")
	t.Setenv(controlSocketEnv, path)
	t.Setenv(serverPIDEnv, strconv.Itoa(os.Getpid()))
}

func TestHelperRejectsWrongServerPID(t *testing.T) {
	var called atomic.Bool
	startHelperSocket(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		called.Store(true)
		w.WriteHeader(http.StatusNoContent)
	}))
	t.Setenv(serverPIDEnv, strconv.Itoa(os.Getpid()+1))
	var reply bytes.Buffer
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	err := RunAskpass(ctx, "prompt", &reply)
	if err == nil || !strings.Contains(err.Error(), "unexpected peer") || called.Load() || reply.Len() != 0 {
		t.Fatalf("fake peer check err=%v, called=%v, reply=%q", err, called.Load(), reply.String())
	}
}

func TestDialHelperHalfClosesAndDrainsUpgradeBuffer(t *testing.T) {
	startHelperSocket(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get(HelperTokenHeader) != "helper-token" || r.Header.Get("X-SSHMon-Control-Token") != "" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		wire, buf, err := http.NewResponseController(w).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer wire.Close()
		_ = wire.SetDeadline(time.Now().Add(5 * time.Second))
		_, _ = io.WriteString(wire, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: sshmon-bridge\r\n\r\nready:")
		request, err := io.ReadAll(buf)
		if err != nil {
			t.Error(err)
			return
		}
		_, _ = fmt.Fprintf(wire, "after EOF: %s", request)
	}))
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var out bytes.Buffer
	if err := RunDial(ctx, strings.NewReader("input"), &out); err != nil {
		t.Fatal(err)
	}
	if got := out.String(); got != "ready:after EOF: input" {
		t.Fatalf("dial helper output = %q", got)
	}
}

func TestManagedProcessDrainsAndReaps(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	inv := Invocation{Owner: testProcessOwner(t), Executable: "/bin/sh", Args: []string{"-c", "printf 'auth detail secret\\n' >&2; exit 255"}}
	proc, err := inv.Start(ctx, func() []string { return []string{"secret"} })
	if err != nil {
		t.Fatal(err)
	}
	defer proc.Close()
	if diagnostic, err := io.ReadAll(proc.Stderr()); err != nil {
		t.Fatal(err)
	} else if string(diagnostic) != "[REDACTED]\n" {
		t.Fatal("authentication stderr was not withheld")
	}
	code, err := proc.Wait()
	var api conn.APIError
	if code != 255 || !errors.As(err, &api) || api.Code != conn.ErrCodeInternal || api.Message != "OpenSSH exited with status 255 (internal)" {
		t.Fatalf("process exit = %d, %v", code, err)
	}
	if err := proc.cmd.Process.Kill(); !errors.Is(err, os.ErrProcessDone) {
		t.Fatalf("SSH command not reaped: %v", err)
	}
}

func TestDialHelperJoinsClosableInputOnRemoteEOF(t *testing.T) {
	startHelperSocket(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		wire, _, err := http.NewResponseController(w).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer wire.Close()
		_, _ = io.WriteString(wire, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: sshmon-bridge\r\n\r\nremote EOF")
	}))
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	input, writer := io.Pipe()
	defer writer.Close()
	var out bytes.Buffer
	if err := RunDial(ctx, input, &out); err != nil || out.String() != "remote EOF" {
		t.Fatalf("dial helper response = %q, %v", out.String(), err)
	}
	if _, err := writer.Write([]byte("closed input")); !errors.Is(err, io.ErrClosedPipe) {
		t.Fatalf("helper did not stop stdin reader: %v", err)
	}
}
