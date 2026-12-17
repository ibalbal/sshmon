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
		clear(b.data[:cap(b.data)])
		b.data = append(b.data[:0], p[len(p)-maxStderrSize:]...)
	} else {
		drop := max(0, len(b.data)+len(p)-maxStderrSize)
		if drop > 0 {
			oldLen := len(b.data)
			copy(b.data, b.data[drop:])
			clear(b.data[oldLen-drop : oldLen])
			b.data = b.data[:oldLen-drop]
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

// Sanitize redacts secrets from all currently buffered stderr bytes in place and
// zeroes the full backing buffer before writing the sanitized bytes back (S4).
func (b *StderrBuffer) Sanitize(secrets ...string) {
	if len(secrets) == 0 {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(b.data) == 0 {
		return
	}
	cleaned := conn.SanitizeErrorMessage(string(b.data), secrets...)
	clear(b.data[:cap(b.data)])
	if len(cleaned) <= cap(b.data) {
		b.data = append(b.data[:0], cleaned...)
	} else {
		b.data = []byte(cleaned)
	}
}

func ClassifyExit(code int, stderr string) error {
	if code != 255 {
		return nil
	}
	codeValue, stage := classifyDiagnostic(strings.ToLower(stderr))
	// A remote banner or local module can include secrets the provider
	// never saw. Only the classified code may cross the API boundary.
	return conn.APIError{
		Code:      codeValue,
		Stage:     stage,
		Retryable: codeValue.Retryable(),
		Message:   "OpenSSH exited with status 255 (" + string(codeValue) + ")",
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
