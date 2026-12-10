package connsvc

import (
	"context"
	"errors"
	"io"
	"net"
	"strings"

	"golang.org/x/crypto/ssh"
	"sshmon/mesh/sshcore"
)

// shouldInvalidateSSHPoolOnSessionError returns true only when err indicates the underlying
// multiplexed SSH transport is broken or already closed. Channel/session-open rejections such as
// OpenSSH MaxSessions (*ssh.OpenChannelError) or rejected exec requests travel over a healthy
// encrypted transport and must NOT evict live sibling sessions sharing the pooled connection.
func shouldInvalidateSSHPoolOnSessionError(pc *sshcore.PooledClient, err error) bool {
	if err == nil {
		return false
	}
	if pc != nil && !pc.IsAlive() {
		return true
	}
	var openErr *ssh.OpenChannelError
	if errors.As(err, &openErr) {
		return false
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return false
	}
	if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, io.ErrClosedPipe) || errors.Is(err, net.ErrClosed) {
		return true
	}
	var netErr net.Error
	if errors.As(err, &netErr) {
		return true
	}
	lower := strings.ToLower(err.Error())
	if strings.Contains(lower, "ssh: rejected:") ||
		strings.Contains(lower, "maxsessions") ||
		strings.Contains(lower, "resource shortage") ||
		strings.Contains(lower, "channel open failed") ||
		strings.Contains(lower, "administratively prohibited") ||
		strings.Contains(lower, "ssh: command ") ||
		strings.Contains(lower, "could not start command") ||
		strings.Contains(lower, "request failed") {
		return false
	}
	if strings.Contains(lower, "eof") ||
		strings.Contains(lower, "closed network connection") ||
		strings.Contains(lower, "broken pipe") ||
		strings.Contains(lower, "connection reset") ||
		strings.Contains(lower, "connection aborted") ||
		strings.Contains(lower, "ssh: disconnect") ||
		strings.Contains(lower, "handshake failed") ||
		strings.Contains(lower, "connection lost") ||
		strings.Contains(lower, "not connected") ||
		strings.Contains(lower, "mac error") ||
		strings.Contains(lower, "packet too large") {
		return true
	}
	return false
}
