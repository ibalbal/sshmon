package connsvc

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"testing"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/sshcore"
)

func TestSSHStreamPoolInvalidation(t *testing.T) {
	noInvalidate := []error{
		nil,
		&ssh.OpenChannelError{Reason: ssh.Prohibited, Message: "open failed"},
		&ssh.OpenChannelError{Reason: ssh.ResourceShortage, Message: "MaxSessions exceeded"},
		fmt.Errorf("wrapped: %w", &ssh.OpenChannelError{Reason: ssh.ResourceShortage, Message: "no more sessions"}),
		errors.New("ssh: rejected: administratively prohibited (open failed)"),
		errors.New("ssh: command LC_ALL=C sh -s failed"),
		context.Canceled,
		context.DeadlineExceeded,
	}
	for _, err := range noInvalidate {
		if shouldInvalidateSSHPoolOnSessionError(nil, err) {
			t.Errorf("shouldInvalidateSSHPoolOnSessionError(%v) = true, want false", err)
		}
	}

	mustInvalidate := []error{
		io.EOF,
		io.ErrUnexpectedEOF,
		io.ErrClosedPipe,
		net.ErrClosed,
		&net.OpError{Op: "write", Net: "tcp", Err: errors.New("broken pipe")},
		errors.New("ssh: disconnect, reason 11: disconnected by user"),
		errors.New("write tcp: connection reset by peer"),
		errors.New("use of closed network connection"),
	}
	for _, err := range mustInvalidate {
		if !shouldInvalidateSSHPoolOnSessionError(nil, err) {
			t.Errorf("shouldInvalidateSSHPoolOnSessionError(%v) = false, want true", err)
		}
	}

	// An already-dead PooledClient (nil entry -> IsAlive() == false) must always invalidate on error.
	deadPC := &sshcore.PooledClient{}
	if !shouldInvalidateSSHPoolOnSessionError(deadPC, &ssh.OpenChannelError{Reason: ssh.Prohibited, Message: "open failed"}) {
		t.Fatal("expected dead PooledClient (!IsAlive) to return true")
	}
}
