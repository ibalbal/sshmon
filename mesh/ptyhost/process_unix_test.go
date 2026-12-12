//go:build !windows

package ptyhost

import (
	"context"
	"errors"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
	"sshmon/mesh/proto"
)

func TestHostedPTYControllingTTYCtrlCSIGINTAndReap(t *testing.T) {
	m := NewHost()
	defer m.CloseAll()
	caller := Caller{Local: true, DeviceName: "Mac"}
	s, _, err := m.GetOrCreate("ctrl-c", caller, CreateOptions{Spec: LaunchSpec{
		Command: "/bin/sh", Args: []string{"-c", `stty -echo && printf 'READY\n' && exec /bin/cat /dev/tty`},
	}})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	client := attachTestClient(t, ctx, s, caller, proto.StreamOpenRequest{ClientInstanceID: "test"}, false)
	defer client.conn.Close()
	client.readDataContaining(t, "READY", 3*time.Second)
	// Local echo is disabled, so only cat reading the controlling terminal
	// can produce this line. This also synchronizes with the exec above.
	if err := client.fw.WriteData([]byte("DEV_TTY_OK\n")); err != nil {
		t.Fatal(err)
	}
	client.readDataContaining(t, "DEV_TTY_OK", 3*time.Second)
	h := s.pty.(*unixPTYHandle)
	pid := h.cmd.Process.Pid
	pgrp, err := unix.IoctlGetInt(int(h.ptmx.Fd()), unix.TIOCGPGRP)
	if err != nil || pgrp != pid {
		t.Fatalf("foreground process group %v, pid %d, err %v", pgrp, pid, err)
	}
	if err := client.fw.WriteData([]byte{3}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-s.Done():
	case <-ctx.Done():
		t.Fatal("Ctrl-C did not terminate foreground process")
	}
	status := h.cmd.ProcessState.Sys().(syscall.WaitStatus)
	if !status.Signaled() || status.Signal() != syscall.SIGINT || s.WaitExit() != 130 {
		t.Fatalf("status=%v, exit=%d", status, s.WaitExit())
	}
	if err := syscall.Kill(pid, 0); !errors.Is(err, syscall.ESRCH) {
		t.Fatalf("process not reaped, kill(%d, 0) = %v", pid, err)
	}
}
