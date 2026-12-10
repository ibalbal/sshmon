package openssh

import (
	"strings"
	"sync"

	"sshmon/mesh/conn"
)

const maxStderrSize = 32 * 1024

// StderrBuffer retains the end of the SSH diagnostic stream even when command
// stdout and stderr are being forwarded to the client.
type StderrBuffer struct {
	mu   sync.Mutex
	data []byte
}

func (b *StderrBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(p) >= maxStderrSize {
		b.data = append(b.data[:0], p[len(p)-maxStderrSize:]...)
	} else {
		drop := max(0, len(b.data)+len(p)-maxStderrSize)
		if drop > 0 {
			copy(b.data, b.data[drop:])
			b.data = b.data[:len(b.data)-drop]
		}
		b.data = append(b.data, p...)
	}
	return len(p), nil
}

func (b *StderrBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return string(b.data)
}

func ClassifyExit(code int, stderr string, secrets ...string) error {
	if code != 255 {
		return nil
	}
	codeValue, stage := classifyDiagnostic(strings.ToLower(stderr))
	message := strings.TrimSpace(stderr)
	if message == "" {
		message = "OpenSSH exited with status 255"
	}
	return conn.APIError{
		Code:      codeValue,
		Stage:     stage,
		Retryable: codeValue.Retryable(),
		Message:   conn.SanitizeErrorMessage(message, secrets...),
	}
}

func classifyDiagnostic(stderr string) (conn.ErrorCode, conn.ErrorStage) {
	has := func(markers ...string) bool {
		for _, marker := range markers {
			if strings.Contains(stderr, marker) {
				return true
			}
		}
		return false
	}
	switch {
	case has("revoked host key", "host key is revoked"):
		return conn.ErrCodeHostKeyRevoked, conn.StageHostIdentity
	case has("remote host identification has changed") || has("host key for ") && has("has changed"):
		return conn.ErrCodeHostKeyChanged, conn.StageHostIdentity
	case has("host key verification failed", "no host key is known", "authenticity of host"):
		return conn.ErrCodeHostKeyUnknown, conn.StageHostIdentity
	case has("permission denied", "authentication failed", "no more authentication methods"):
		return conn.ErrCodeAuthFailed, conn.StageAuth
	case has("connection timed out", "operation timed out", "connect timeout", "timeout before authentication"):
		return conn.ErrCodeTimedOut, conn.StageTCP
	case has("connection refused", "network is unreachable", "no route to host", "could not resolve hostname",
		"connection reset", "connection closed", "connection aborted"):
		return conn.ErrCodeUnreachable, conn.StageTCP
	case has("administratively prohibited"):
		return conn.ErrCodePolicyDenied, conn.StageChannel
	case has("maxsessions", "resource shortage"):
		return conn.ErrCodeMaxSessions, conn.StageChannel
	default:
		return conn.ErrCodeInternal, ""
	}
}
