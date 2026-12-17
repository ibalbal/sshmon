package connsvc

import (
	"context"
	"errors"
	"net"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/sshcore"
)

// Retire the business between the subsystem acknowledgement and publication.
// This context is otherwise live, so checking ctx.Err() alone cannot pass.
type retireAfterSubsystem struct {
	context.Context
	requested <-chan struct{}
	retire    func()
}

func (c retireAfterSubsystem) Err() error {
	select {
	case <-c.requested:
		c.retire()
	default:
	}
	return c.Context.Err()
}

func TestLateSFTPSubsystemCommit(t *testing.T) {
	requested := make(chan struct{})
	addr, _, _ := startAuxiliarySSHServerWithHandler(t, func(ch ssh.Channel, requests <-chan *ssh.Request) {
		defer ch.Close()
		for r := range requests {
			if r.Type != "subsystem" {
				_ = r.Reply(false, nil)
				continue
			}
			close(requested)
			_ = r.Reply(true, nil)
		}
	})
	pool := sshcore.NewPool()
	defer pool.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	pc, err := pool.Authenticate(ctx, sshcore.ConnectionRequest{ServerID: "server", Host: "host", Port: 22, Username: "user"}, sshcore.DialOptions{
		HostKeyCallback: func(context.Context, sshcore.HostKeyCheckInfo) error { return nil },
		Transport: func(ctx context.Context, _ string, _ sshcore.TransportHint) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, "tcp", addr)
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer pc.Release()
	process, err := openSSHCoreProcess(retireAfterSubsystem{ctx, requested, pc.Release}, pc, true)
	if process != nil || !errors.Is(err, sshcore.ErrScopeInvalidated) {
		t.Fatalf("late SFTP published: process=%T err=%v", process, err)
	}
}
