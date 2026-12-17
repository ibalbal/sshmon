//go:build unix && !ios

package sshcore

import (
	"bytes"
	"context"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"
)

// Well-known macOS hardware/vault SSH agent socket paths.
const (
	onePasswordAgentRelPath = "Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"
	secretiveAgentRelPath   = "Library/Containers/com.maxgoedjen.Secretive.SecretAgent/Data/socket.ssh"
)

// AgentSocketCandidate describes a discovered local SSH agent socket.
type AgentSocketCandidate struct {
	Kind string `json:"kind"` // "system" | "1password" | "secretive" | "custom"
	Path string `json:"path"`
}

// DiscoverAgentSockets returns existing local SSH agent Unix sockets in priority order.
func DiscoverAgentSockets() []AgentSocketCandidate {
	var out []AgentSocketCandidate
	seen := make(map[string]struct{})
	addIfSocket := func(kind, rawPath string) {
		expanded := ExpandPath(rawPath)
		if expanded == "" {
			return
		}
		if _, dup := seen[expanded]; dup {
			return
		}
		st, err := os.Stat(expanded)
		if err != nil || st.IsDir() || (st.Mode()&os.ModeSocket) == 0 {
			return
		}
		seen[expanded] = struct{}{}
		out = append(out, AgentSocketCandidate{Kind: kind, Path: expanded})
	}

	if envSock := strings.TrimSpace(os.Getenv("SSH_AUTH_SOCK")); envSock != "" {
		addIfSocket("system", envSock)
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		addIfSocket("1password", filepath.Join(home, onePasswordAgentRelPath))
		addIfSocket("secretive", filepath.Join(home, secretiveAgentRelPath))
	}
	return out
}

func resolveIdentityAgentSocketPaths(identityAgent string) []string {
	spec := strings.TrimSpace(identityAgent)
	if strings.EqualFold(spec, "none") {
		return nil
	}
	if spec != "" && !strings.EqualFold(spec, "SSH_AUTH_SOCK") && !strings.EqualFold(spec, "auto") {
		if strings.EqualFold(spec, "1password") {
			if home, err := os.UserHomeDir(); err == nil && home != "" {
				return []string{filepath.Join(home, onePasswordAgentRelPath)}
			}
		}
		if strings.EqualFold(spec, "secretive") {
			if home, err := os.UserHomeDir(); err == nil && home != "" {
				return []string{filepath.Join(home, secretiveAgentRelPath)}
			}
		}
		expanded := ExpandPath(spec)
		if expanded != "" {
			return []string{expanded}
		}
		return nil
	}
	if strings.EqualFold(spec, "SSH_AUTH_SOCK") {
		if sock := strings.TrimSpace(os.Getenv("SSH_AUTH_SOCK")); sock != "" {
			return []string{sock}
		}
		return nil
	}

	// Automatic discovery: SSH_AUTH_SOCK first, followed by 1Password & Secretive sockets.
	candidates := DiscoverAgentSockets()
	paths := make([]string, 0, len(candidates))
	for _, c := range candidates {
		paths = append(paths, c.Path)
	}
	return paths
}

var agentDialUnix = func(sock string) (net.Conn, error) {
	return net.DialTimeout("unix", sock, 1500*time.Millisecond)
}

// AgentContainsKeys reports whether the configured agents advertise every
// requested public key. The planner bounds this lookup independently of auth.
func AgentContainsKeys(ctx context.Context, identityAgent string, keys []ssh.PublicKey) bool {
	ctx, cancel := context.WithTimeout(ctx, 500*time.Millisecond)
	defer cancel()
	unmatched := make(map[string]struct{}, len(keys))
	for _, key := range keys {
		unmatched[string(key.Marshal())] = struct{}{}
	}
	dialer := &net.Dialer{}
	for _, path := range resolveIdentityAgentSocketPaths(identityAgent) {
		c, err := dialer.DialContext(ctx, "unix", path)
		if err != nil {
			continue
		}
		deadline, _ := ctx.Deadline()
		_ = c.SetDeadline(deadline)
		stop := context.AfterFunc(ctx, func() { _ = c.Close() })
		list, err := agent.NewClient(c).List()
		stop()
		_ = c.Close()
		if err != nil {
			continue
		}
		for _, key := range list {
			delete(unmatched, string(key.Blob))
		}
		if len(unmatched) == 0 {
			break
		}
	}
	return len(unmatched) == 0
}

const (
	agentListTimeout = 5 * time.Second
	agentSignTimeout = 30 * time.Second
)

// deadlineAgentConn bounds every agent request by a per-operation timeout and the caller's
// context. It deliberately exposes only Read and Write: agent.NewClient pipelines requests through
// a background reader goroutine when its transport implements io.Closer, and a per-read deadline
// would then expire on an idle connection and kill the client for later signatures. Without
// Close the client runs fully serialized (request then response on the calling goroutine), so the
// deadline covers exactly one request. Cancellation closes the underlying conn via AfterFunc.
type deadlineAgentConn struct {
	conn         net.Conn
	ctx          context.Context
	perOpTimeout atomic.Int64 // time.Duration
}

func newDeadlineAgentConn(ctx context.Context, conn net.Conn, timeout time.Duration) *deadlineAgentConn {
	c := &deadlineAgentConn{conn: conn, ctx: ctx}
	c.perOpTimeout.Store(int64(timeout))
	return c
}

func (c *deadlineAgentConn) setTimeout(timeout time.Duration) { c.perOpTimeout.Store(int64(timeout)) }

func (c *deadlineAgentConn) applyDeadline() error {
	if err := c.ctx.Err(); err != nil {
		return err
	}
	dl := time.Now().Add(time.Duration(c.perOpTimeout.Load()))
	if ctxDL, ok := c.ctx.Deadline(); ok && ctxDL.Before(dl) {
		dl = ctxDL
	}
	_ = c.conn.SetDeadline(dl)
	return nil
}

func (c *deadlineAgentConn) Read(p []byte) (int, error) {
	if err := c.applyDeadline(); err != nil {
		return 0, err
	}
	return c.conn.Read(p)
}

func (c *deadlineAgentConn) Write(p []byte) (int, error) {
	if err := c.applyDeadline(); err != nil {
		return 0, err
	}
	return c.conn.Write(p)
}

func collectAgentSignersWithConfig(ctx context.Context, identityAgent string) ([]ssh.Signer, func(), bool) {
	if ctx == nil {
		ctx = context.Background()
	}
	if ctx.Err() != nil {
		return nil, nil, false
	}
	paths := resolveIdentityAgentSocketPaths(identityAgent)
	if len(paths) == 0 {
		return nil, nil, false
	}

	var conns []net.Conn
	var stopFuncs []func() bool
	var signers []ssh.Signer
	var seenBlobs [][]byte

	hasPub := func(blob []byte) bool {
		for _, existing := range seenBlobs {
			if bytes.Equal(existing, blob) {
				return true
			}
		}
		return false
	}

	for _, sock := range paths {
		if ctx.Err() != nil {
			break
		}
		conn, err := agentDialUnix(sock)
		if err != nil {
			continue
		}
		stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
		wrapped := newDeadlineAgentConn(ctx, conn, agentListTimeout)
		ag := agent.NewClient(wrapped)
		list, err := ag.Signers()
		if err != nil {
			stop()
			_ = conn.Close()
			continue
		}
		wrapped.setTimeout(agentSignTimeout)
		conns = append(conns, conn)
		stopFuncs = append(stopFuncs, stop)
		for _, s := range list {
			if s == nil || s.PublicKey() == nil {
				continue
			}
			blob := s.PublicKey().Marshal()
			if !hasPub(blob) {
				seenBlobs = append(seenBlobs, blob)
				signers = append(signers, s)
			}
		}
	}

	if len(conns) == 0 {
		return nil, nil, false
	}
	closer := func() {
		for _, stop := range stopFuncs {
			if stop != nil {
				stop()
			}
		}
		for _, c := range conns {
			_ = c.Close()
		}
	}
	return signers, closer, true
}
