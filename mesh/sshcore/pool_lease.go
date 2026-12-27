package sshcore

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net"
	"time"

	"golang.org/x/crypto/ssh"
)

// TransportGen identifies one physical SSH transport for its whole life. It
// is issued when the transport is built and never reused; once the transport
// leaves the pool the generation is permanently invalid (P2-11 B.21 K8-1).
// It is internal to Go and never serialized.
type TransportGen uint64

// TransportChain is the generations an authorization actually uses: every
// jump hop (outermost first, borrowed hops keep the borrowed generation) and
// the target. It references transports only through the pool's
// generation index.
type TransportChain struct {
	Hops   []TransportGen
	Target TransportGen
}

// IsZero reports whether c references no transport.
func (c TransportChain) IsZero() bool { return c.Target == 0 }

// Equal compares two chains generation by generation.
func (c TransportChain) Equal(o TransportChain) bool {
	if c.Target != o.Target || len(c.Hops) != len(o.Hops) {
		return false
	}
	for i := range c.Hops {
		if c.Hops[i] != o.Hops[i] {
			return false
		}
	}
	return true
}

// ErrTransportGone indicates loss of the requested physical generation.
var ErrTransportGone = fmt.Errorf("%w: SSH transport is gone", ErrAuthRequired)

func (p *Pool) TransportAlive(gen TransportGen) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	e := p.byGen[gen]
	return e != nil && !e.isClosed()
}

func (p *Pool) leaseGeneration(ctx context.Context, gen TransportGen, meta PooledClientMeta) (*PooledClient, error) {
	p.mu.Lock()
	e, err := p.refGenLocked(gen)
	if err != nil {
		p.mu.Unlock()
		return nil, err
	}
	s := e.scope
	o := p.newOwnerLocked(s.epoch.key, s.epoch.decl, s.epoch.trustHost, s.epoch.trustPort, s.epoch.egress)
	p.mu.Unlock()
	pc := &PooledClient{pool: p, entry: e, owner: o, ownsOwner: true, meta: meta}
	if _, err := p.verifyLive(ctx, e); err != nil {
		pc.Release()
		return nil, err
	}
	return pc, nil
}

func (p *Pool) refGenLocked(gen TransportGen) (*poolEntry, error) {
	if p.closed {
		return nil, errPoolClosed
	}
	e := p.byGen[gen]
	if e == nil {
		return nil, ErrTransportGone
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.closed {
		return nil, ErrTransportGone
	}
	e.refCount++
	if e.idleTimer != nil {
		e.idleTimer.Stop()
		e.idleTimer = nil
	}
	return e, nil
}

// verifyLive probes a referenced transport that has been idle for more than
// five seconds. The caller still holds (and on error releases) the reference.
func (p *Pool) verifyLive(ctx context.Context, entry *poolEntry) (probed bool, err error) {
	if time.Since(entry.lastAlive()) <= 5*time.Second {
		return false, nil
	}
	_, transportDead, err := entry.probeAlive(ctx, 3*time.Second)
	if err == nil {
		return true, nil
	}
	if ctx.Err() != nil {
		return true, ctx.Err()
	}
	if transportDead || p.evictAfterProbeTimeout(entry) {
		p.evictEntry(entry)
		return true, ErrTransportGone
	}
	return true, nil
}

// chainOf returns the generations target actually runs over: its own and
// those of the jump leases it tunnels through, outermost first.
func chainOf(target *poolEntry) TransportChain {
	chain := TransportChain{Target: target.gen}
	for e := target; e.dialed != nil && e.dialed.jumpPooled != nil && e.dialed.jumpPooled.entry != nil; {
		e = e.dialed.jumpPooled.entry
		chain.Hops = append([]TransportGen{e.gen}, chain.Hops...)
	}
	return chain
}

// Register binds a separately constructed subsystem to this live lease.
func (pc *PooledClient) Register(r io.Closer) error {
	if pc.owner == nil {
		if r != nil {
			_ = r.Close()
		}
		return ErrScopeInvalidated
	}
	_, err := pc.owner.track(pc.entry, r)
	return err
}

// Publish verifies that a finished startup still belongs to the live lease.
// The channel is already tracked, so subsystems need no second registration.
func (pc *PooledClient) Publish() error {
	if err := pc.owner.enter(pc.entry); err != nil {
		return err
	}
	pc.owner.Exit()
	return nil
}

type SSHChannels interface {
	NewSession() (*Session, error)
	Dial(network, addr string) (net.Conn, error)
	DialContext(ctx context.Context, network, addr string) (net.Conn, error)
	Listen(network, addr string) (net.Listener, error)
	ListenUnix(socketPath string) (net.Listener, error)
}

// Register every new resource after the network operation, before delivery.
type gatedChannels struct {
	pc     *PooledClient
	client *ssh.Client
}

// SSH channel and global requests can wait indefinitely for a peer reply.
// Pin the caller's wait, never the peer. The worker must track any resource
// before returning so a late reply is closed by the sealed owner.
func runStartup[T any](o *BusinessOwner, entry *poolEntry, start func() (T, error)) (T, error) {
	var zero T
	if err := o.enter(entry); err != nil {
		return zero, err
	}
	defer o.Exit()
	type result struct {
		value T
		err   error
	}
	done := make(chan result, 1)
	go func() {
		if o.ctx.Err() != nil {
			return
		}
		value, err := start()
		done <- result{value, err}
	}()
	select {
	case <-o.ctx.Done():
		return zero, ErrScopeInvalidated
	case r := <-done:
		if o.ctx.Err() != nil {
			return zero, ErrScopeInvalidated
		}
		return r.value, r.err
	}
}

func (g gatedChannels) NewSession() (*Session, error) {
	return runStartup(g.pc.owner, g.pc.entry, func() (*Session, error) {
		r, err := g.client.NewSession()
		if err != nil {
			return nil, err
		}
		release, err := g.pc.owner.track(g.pc.entry, r)
		if err != nil {
			return nil, err
		}
		return &Session{Session: r, pc: g.pc, release: release}, nil
	})
}

func (g gatedChannels) Dial(network, addr string) (net.Conn, error) {
	return g.DialContext(context.Background(), network, addr)
}
func (g gatedChannels) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	return runStartup(g.pc.owner, g.pc.entry, func() (net.Conn, error) {
		return g.pc.trackConn(g.client.DialContext(ctx, network, addr))
	})
}
func (g gatedChannels) Listen(network, addr string) (net.Listener, error) {
	return runStartup(g.pc.owner, g.pc.entry, func() (net.Listener, error) {
		return g.listener(g.client.Listen(network, addr))
	})
}
func (g gatedChannels) ListenUnix(path string) (net.Listener, error) {
	return runStartup(g.pc.owner, g.pc.entry, func() (net.Listener, error) {
		return g.listener(g.client.ListenUnix(path))
	})
}
func (g gatedChannels) listener(ln net.Listener, err error) (net.Listener, error) {
	if err != nil {
		return nil, err
	}
	release, err := g.pc.owner.track(g.pc.entry, ln)
	if err != nil {
		return nil, err
	}
	return &gatedListener{Listener: ln, pc: g.pc, release: release}, nil
}

type gatedListener struct {
	net.Listener
	pc      *PooledClient
	release func()
}

func (l gatedListener) Close() error { defer l.release(); return l.Listener.Close() }
func (l gatedListener) Accept() (net.Conn, error) {
	c, err := l.Listener.Accept()
	return l.pc.trackConn(c, err)
}

type gatedConn struct {
	net.Conn
	release func()
}

func (c gatedConn) Close() error { defer c.release(); return c.Conn.Close() }
func (c gatedConn) CloseWrite() error {
	if w, ok := c.Conn.(interface{ CloseWrite() error }); ok {
		return w.CloseWrite()
	}
	return c.Close()
}
func (pc *PooledClient) trackConn(c net.Conn, err error) (net.Conn, error) {
	if err != nil {
		return nil, err
	}
	release, err := pc.owner.track(pc.entry, c)
	if err != nil {
		return nil, err
	}
	return &gatedConn{Conn: c, release: release}, nil
}

// Session owns its channel until Close. Run pins only the exec request.
type Session struct {
	*ssh.Session
	pc      *PooledClient
	release func()
}

func (s *Session) Close() error { defer s.release(); return s.Session.Close() }
func (s *Session) start(fn func() error) error {
	if s.pc == nil {
		return fn()
	}
	_, err := runStartup(s.pc.owner, s.pc.entry, func() (struct{}, error) {
		return struct{}{}, fn()
	})
	return err
}
func (s *Session) Start(cmd string) error {
	return s.start(func() error { return s.Session.Start(cmd) })
}
func (s *Session) Shell() error { return s.start(s.Session.Shell) }
func (s *Session) RequestPty(term string, h, w int, modes ssh.TerminalModes) error {
	return s.start(func() error { return s.Session.RequestPty(term, h, w, modes) })
}
func (s *Session) RequestSubsystem(name string) error {
	return s.start(func() error { return s.Session.RequestSubsystem(name) })
}
func (s *Session) Run(cmd string) error {
	if err := s.Start(cmd); err != nil {
		return err
	}
	return s.Wait()
}
func (s *Session) StdinPipe() (io.WriteCloser, error) {
	w, err := s.Session.StdinPipe()
	if err != nil {
		return nil, err
	}
	if s.pc == nil {
		return w, nil
	}
	return s.pc.owner.CommandInput(w), nil
}

// CommandInput admits the first write at the writer, including when the
// command is sent asynchronously after publishing the route.
func (o *BusinessOwner) CommandInput(w io.WriteCloser) io.WriteCloser {
	return &commandInput{WriteCloser: w, owner: o}
}

type commandInput struct {
	io.WriteCloser
	owner   *BusinessOwner
	started bool
}

func (w *commandInput) Write(p []byte) (int, error) {
	if !w.started && len(p) > 0 {
		data := bytes.Clone(p) // cancellation can return the caller's buffer early
		n, err := runStartup(w.owner, nil, func() (int, error) {
			return w.WriteCloser.Write(data)
		})
		w.started = n > 0
		return n, err
	}
	return w.WriteCloser.Write(p)
}
