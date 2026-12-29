package netd

import (
	"context"
	"crypto/tls"
	"net"
	"net/http"
	"sync"
	"time"
)

// egressHTTPTransport owns netd's coordination HTTP connection pool keyed by egress policy
// generation (HARD-P0-5 / ACC-00-interface.md §4.3). Rotating the policy generation atomically
// cancels prior-generation in-flight dials, swaps in a fresh *http.Transport, closes idle
// sockets, and closes all active tracked TCP/HTTP2 connections so post-switch requests never
// reuse a prior-policy path.
type egressHTTPTransport struct {
	dialFn    func(ctx context.Context, network, addr string) (net.Conn, error)
	tlsConfig *tls.Config

	mu        sync.Mutex
	gen       uint64
	genCtx    context.Context
	genCancel context.CancelFunc
	transport *http.Transport
	conns     map[*egressTrackedConn]struct{}
}

var _ http.RoundTripper = (*egressHTTPTransport)(nil)

func newEgressHTTPTransport(dialFn func(ctx context.Context, network, addr string) (net.Conn, error)) *egressHTTPTransport {
	ctx, cancel := context.WithCancel(context.Background())
	t := &egressHTTPTransport{
		dialFn:    dialFn,
		gen:       1,
		genCtx:    ctx,
		genCancel: cancel,
		conns:     make(map[*egressTrackedConn]struct{}),
	}
	t.transport = t.buildTransport(t.gen, ctx)
	return t
}

func (t *egressHTTPTransport) buildTransport(gen uint64, genCtx context.Context) *http.Transport {
	return &http.Transport{
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			return t.dialForGeneration(ctx, gen, genCtx, network, addr)
		},
		TLSClientConfig:     t.tlsConfig,
		ForceAttemptHTTP2:   true,
		MaxIdleConns:        16,
		IdleConnTimeout:     60 * time.Second,
		TLSHandshakeTimeout: 8 * time.Second,
	}
}

func (t *egressHTTPTransport) dialForGeneration(ctx context.Context, gen uint64, genCtx context.Context, network, addr string) (net.Conn, error) {
	t.mu.Lock()
	if t.gen != gen {
		t.mu.Unlock()
		return nil, net.ErrClosed
	}
	dialFn := t.dialFn
	t.mu.Unlock()

	dialCtx, cancel := context.WithCancel(ctx)
	stopGen := context.AfterFunc(genCtx, cancel)
	c, err := dialFn(dialCtx, network, addr)
	stopGen()
	cancel()
	if err != nil {
		return nil, err
	}

	tc := &egressTrackedConn{Conn: c, owner: t, gen: gen}
	t.mu.Lock()
	if t.gen != gen {
		t.mu.Unlock()
		_ = c.Close()
		return nil, net.ErrClosed
	}
	t.conns[tc] = struct{}{}
	t.mu.Unlock()
	return tc, nil
}

func (t *egressHTTPTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	t.mu.Lock()
	tr := t.transport
	t.mu.Unlock()
	return tr.RoundTrip(req)
}

func (t *egressHTTPTransport) CloseIdleConnections() {
	t.mu.Lock()
	tr := t.transport
	t.mu.Unlock()
	if tr != nil {
		tr.CloseIdleConnections()
	}
}

// RotatePolicyGeneration cancels prior-generation in-flight dials, fences off all active
// and idle HTTP/1.1 & HTTP/2 connections, and installs a fresh transport generation.
func (t *egressHTTPTransport) RotatePolicyGeneration() {
	nextCtx, nextCancel := context.WithCancel(context.Background())

	t.mu.Lock()
	t.gen++
	nextGen := t.gen
	oldCancel := t.genCancel
	oldTr := t.transport
	oldConns := t.conns
	t.genCtx = nextCtx
	t.genCancel = nextCancel
	t.conns = make(map[*egressTrackedConn]struct{})
	t.transport = t.buildTransport(nextGen, nextCtx)
	t.mu.Unlock()

	if oldCancel != nil {
		oldCancel()
	}
	if oldTr != nil {
		oldTr.CloseIdleConnections()
	}
	for tc := range oldConns {
		_ = tc.Close()
	}
}

func (t *egressHTTPTransport) Generation() uint64 {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.gen
}

func (t *egressHTTPTransport) untrack(tc *egressTrackedConn) {
	t.mu.Lock()
	if t.gen == tc.gen {
		delete(t.conns, tc)
	}
	t.mu.Unlock()
}

type egressTrackedConn struct {
	net.Conn
	owner *egressHTTPTransport
	gen   uint64
	once  sync.Once
}

func (c *egressTrackedConn) Close() error {
	var err error
	c.once.Do(func() {
		c.owner.untrack(c)
		err = c.Conn.Close()
	})
	return err
}
