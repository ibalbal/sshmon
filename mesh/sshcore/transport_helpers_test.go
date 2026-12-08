package sshcore

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

func acceptAnyHostKey(context.Context, HostKeyCheckInfo) error { return nil }

var testKnownHostsMu sync.Mutex

// testKnownHostsCallback is a minimal test-only HostKeyCallbackFunc backed by
// knownhosts.New so sshcore unit tests can verify host-key persistence and
// prompt flow without importing mesh/conn.
func testKnownHostsCallback(khPath string, broker PromptAsker, sessionID string) HostKeyCallbackFunc {
	return func(ctx context.Context, info HostKeyCheckInfo) error {
		hostPort := net.JoinHostPort(strings.TrimSpace(info.Host), strconv.Itoa(normalizePort(info.Port)))
		remote := info.Remote
		if remote == nil {
			remote = virtAddr(hostPort)
		} else if _, _, err := net.SplitHostPort(remote.String()); err != nil {
			remote = virtAddr(hostPort)
		}

		check := func() error {
			var files []string
			if khPath != "" {
				if _, err := os.Stat(khPath); err == nil {
					files = append(files, khPath)
				}
			}
			verify, err := knownhosts.New(files...)
			if err != nil {
				return err
			}
			return verify(hostPort, remote, info.Key)
		}

		testKnownHostsMu.Lock()
		err := check()
		testKnownHostsMu.Unlock()
		if err == nil {
			return nil
		}

		var keyErr *knownhosts.KeyError
		if !errors.As(err, &keyErr) {
			return fmt.Errorf("%w: %w", ErrHostTrustRejected, err)
		}
		isChanged := len(keyErr.Want) > 0
		if broker == nil {
			if isChanged {
				return fmt.Errorf("%w: %s", ErrHostKeyChanged, hostPort)
			}
			return fmt.Errorf("%w: %s", ErrHostKeyUnknown, hostPort)
		}
		kind := PromptHostKeyUnknown
		if isChanged {
			kind = PromptHostKeyChanged
		}
		resp, perr := broker.Ask(ctx, PromptItem{
			SessionID:   sessionID,
			ServerID:    info.ServerID,
			JumpHop:     cloneIntPtr(info.JumpHop),
			Kind:        kind,
			Host:        info.Host,
			Port:        info.Port,
			Username:    info.Username,
			Algorithm:   info.Key.Type(),
			Fingerprint: ssh.FingerprintSHA256(info.Key),
		})
		if perr != nil {
			return perr
		}
		if !resp.Accepted {
			if isChanged {
				return fmt.Errorf("%w: %s", ErrHostKeyChanged, hostPort)
			}
			return fmt.Errorf("%w: %s", ErrHostTrustRejected, hostPort)
		}
		if khPath != "" {
			testKnownHostsMu.Lock()
			defer testKnownHostsMu.Unlock()
			if check() == nil {
				return nil
			}
			f, oerr := os.OpenFile(khPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
			if oerr != nil {
				return oerr
			}
			_, werr := fmt.Fprintln(f, knownhosts.Line([]string{hostPort}, info.Key))
			cerr := f.Close()
			if werr != nil {
				return werr
			}
			return cerr
		}
		return nil
	}
}

type testPendingPrompt struct {
	item      PromptItem
	delivered bool
	reply     chan PromptResponse
}

type testPromptBroker struct {
	mu      sync.Mutex
	seq     int
	notify  chan struct{}
	pending map[string]*testPendingPrompt
	order   []string
}

func newTestPromptBroker() *testPromptBroker {
	return &testPromptBroker{
		notify:  make(chan struct{}),
		pending: make(map[string]*testPendingPrompt),
	}
}

func (b *testPromptBroker) wakeLocked() {
	close(b.notify)
	b.notify = make(chan struct{})
}

func (b *testPromptBroker) Ask(ctx context.Context, item PromptItem) (PromptResponse, error) {
	b.mu.Lock()
	if strings.TrimSpace(item.PromptID) == "" {
		b.seq++
		item.PromptID = fmt.Sprintf("tpr-%d", b.seq)
	}
	pp := &testPendingPrompt{item: item, reply: make(chan PromptResponse, 1)}
	b.pending[item.PromptID] = pp
	b.order = append(b.order, item.PromptID)
	b.wakeLocked()
	b.mu.Unlock()

	defer func() {
		b.mu.Lock()
		delete(b.pending, item.PromptID)
		b.mu.Unlock()
	}()

	select {
	case <-ctx.Done():
		return PromptResponse{PromptID: item.PromptID}, ctx.Err()
	case resp := <-pp.reply:
		return resp, nil
	}
}

func (b *testPromptBroker) Poll(ctx context.Context, sessionID string, timeout time.Duration) []PromptItem {
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	for {
		b.mu.Lock()
		var out []PromptItem
		for _, id := range b.order {
			pp, ok := b.pending[id]
			if !ok || pp.delivered {
				continue
			}
			if sessionID != "" && pp.item.SessionID != sessionID {
				continue
			}
			pp.delivered = true
			out = append(out, pp.item)
		}
		ch := b.notify
		b.mu.Unlock()
		if len(out) > 0 {
			return out
		}
		select {
		case <-ctx.Done():
			return nil
		case <-timer.C:
			return nil
		case <-ch:
		}
	}
}

func (b *testPromptBroker) Respond(resp PromptResponse) bool {
	b.mu.Lock()
	pp, ok := b.pending[resp.PromptID]
	if ok {
		delete(b.pending, resp.PromptID)
	}
	b.mu.Unlock()
	if !ok {
		return false
	}
	select {
	case pp.reply <- resp:
		return true
	default:
		return false
	}
}

// tcpTransport adapts a plain dial func (e.g. an in-memory vnet) to Transport.
func tcpTransport(dial func(ctx context.Context, addr string) (net.Conn, error)) TransportFunc {
	return func(ctx context.Context, addr string, _ TransportHint) (net.Conn, error) {
		return dial(ctx, addr)
	}
}

// testMeshTransport mirrors mesh/conn.NetDialer routing for sshcore unit tests
// (mesh/conn cannot be imported here without a cycle). Mesh routes fail closed.
type testMeshTransport struct {
	direct  func(ctx context.Context, addr string) (net.Conn, error)
	subnet  func(ctx context.Context, peerNodeID, targetAddr string) (net.Conn, error)
	hostSSH func(ctx context.Context, peerNodeID string) (net.Conn, error)
}

func (m testMeshTransport) fn() TransportFunc {
	return func(ctx context.Context, addr string, h TransportHint) (net.Conn, error) {
		switch {
		case IsHostSSHRoute(h.PeerRoute):
			if m.hostSSH == nil {
				return nil, errors.New("mesh host SSH dialer is not configured")
			}
			return m.hostSSH(ctx, h.PeerNodeID)
		case h.PeerNodeID != "":
			if m.subnet == nil {
				return nil, errors.New("mesh subnet dialer is not configured")
			}
			return m.subnet(ctx, h.PeerNodeID, addr)
		default:
			if m.direct == nil {
				return nil, errors.New("direct dialer is not configured")
			}
			return m.direct(ctx, addr)
		}
	}
}
