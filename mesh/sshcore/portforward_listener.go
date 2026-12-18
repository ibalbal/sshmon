package sshcore

import (
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

type activeForward struct {
	mu          sync.Mutex
	rule        PortForwardRule
	listener    net.Listener
	boundAddr   string
	activeConns atomic.Int64
	streams     sync.WaitGroup
	draining    bool
	state       string
	lastErr     string
	ctx         context.Context
	cancel      context.CancelFunc
}

func (f *activeForward) Close() error {
	f.stop()
	f.setState(ForwardStateStopped, "")
	return nil
}

func (f *activeForward) stop() {
	f.cancel()
	f.stopAccepting()
}

func (f *activeForward) stopAccepting() {
	f.mu.Lock()
	f.draining = true
	ln := f.listener
	f.listener = nil
	f.mu.Unlock()
	if ln != nil {
		_ = ln.Close()
	}
}

func (f *activeForward) isStopped() bool {
	return f.ctx.Err() != nil
}

func (f *activeForward) swapRemoteListener(ln net.Listener, bound string) bool {
	f.mu.Lock()
	if f.draining || f.isStopped() {
		f.mu.Unlock()
		if ln != nil {
			_ = ln.Close()
		}
		return false
	}
	prev := f.listener
	f.listener = ln
	if bound != "" {
		f.boundAddr = bound
	}
	f.state = ForwardStateActive
	f.lastErr = ""
	f.mu.Unlock()
	if prev != nil && prev != ln {
		_ = prev.Close()
	}
	return true
}

func (m *ForwardManager) openRemoteListener(client SSHChannels, rule PortForwardRule) (net.Listener, string, error) {
	if client == nil {
		return nil, "", ErrNotConnected
	}
	if rule.Kind == ForwardKindRemoteUnix {
		ln, err := ListenStreamLocal(client, rule.BindSocketPath)
		if err != nil {
			return nil, "", err
		}
		return ln, rule.BindSocketPath, nil
	}
	bindAddr := net.JoinHostPort(rule.BindHost, strconv.Itoa(rule.BindPort))
	ln, err := client.Listen("tcp", bindAddr)
	if err != nil {
		return nil, "", fmt.Errorf("listen remote %s: %w", bindAddr, err)
	}
	bound := bindAddr
	if ln.Addr() != nil && ln.Addr().String() != "" {
		bound = ln.Addr().String()
	}
	return ln, bound, nil
}

func newActiveForward(ctx context.Context, rule PortForwardRule, ln net.Listener, bound string) *activeForward {
	ctx, cancel := context.WithCancel(ctx)
	return &activeForward{
		rule:      rule,
		listener:  ln,
		boundAddr: bound,
		state:     ForwardStateActive,
		ctx:       ctx,
		cancel:    cancel,
	}
}

func (m *ForwardManager) startForward(sf *serverForwards, pooled *PooledClient, rule PortForwardRule) (*activeForward, error) {
	client := pooled.Client()
	if client == nil {
		return nil, ErrNotConnected
	}

	var ln net.Listener
	var bound string
	var err error
	switch rule.Kind {
	case ForwardKindLocal, ForwardKindDynamicSOCKS5:
		listenLocal := net.Listen
		if m.LocalListen != nil {
			listenLocal = m.LocalListen
		}
		addr := net.JoinHostPort(rule.BindHost, strconv.Itoa(rule.BindPort))
		ln, err = listenLocal("tcp", addr)
		if err == nil {
			bound = ln.Addr().String()
		} else {
			err = fmt.Errorf("listen local %s: %w", addr, err)
		}

	case ForwardKindLocalUnix:
		ln, err = listenLocalUnixSocket(m.LocalListen, rule.BindSocketPath)
		if err == nil {
			bound = ExpandPath(rule.BindSocketPath)
			if ln.Addr() != nil && ln.Addr().String() != "" {
				bound = ln.Addr().String()
			}
		}

	case ForwardKindRemote, ForwardKindRemoteUnix:
		ln, bound, err = m.openRemoteListener(client, rule)
	default:
		return nil, fmt.Errorf("unsupported port forward kind %q", rule.Kind)
	}
	if err != nil {
		return nil, err
	}

	af := newActiveForward(sf.ctx, rule, ln, bound)
	// An explicit business survives transport recovery. Bind local listeners
	// as well as remote ones before any accept goroutine may run.
	if !pooled.ownsOwner {
		if err := pooled.Register(af); err != nil {
			return nil, err
		}
	}
	return af, nil
}

func (m *ForwardManager) serveForward(sf *serverForwards, af *activeForward) {
	af.mu.Lock()
	ln := af.listener
	af.mu.Unlock()
	if ln == nil {
		return
	}
	switch af.rule.Kind {
	case ForwardKindRemote, ForwardKindRemoteUnix:
		go m.serveRemoteForward(af, ln)
	case ForwardKindDynamicSOCKS5:
		go af.serve(ln, func(conn net.Conn) {
			m.handleSOCKS5Conn(sf, af, conn)
		})
	default:
		go m.serveLocalForward(sf, af, ln)
	}
}

func (m *ForwardManager) dialRemoteTarget(ctx context.Context, sf *serverForwards, rule PortForwardRule) (net.Conn, error) {
	client, err := m.ensureLiveClient(ctx, sf)
	if err != nil {
		return nil, err
	}
	if rule.TargetSocketPath != "" {
		return DialStreamLocal(ctx, client, rule.TargetSocketPath)
	}
	targetAddr := net.JoinHostPort(rule.TargetHost, strconv.Itoa(rule.TargetPort))
	return client.DialContext(ctx, "tcp", targetAddr)
}

func (m *ForwardManager) dialLocalTarget(ctx context.Context, rule PortForwardRule) (net.Conn, error) {
	if rule.TargetSocketPath != "" {
		sock := ExpandPath(rule.TargetSocketPath)
		if m.LocalUnixDial != nil {
			return m.LocalUnixDial(ctx, sock)
		}
		d := &net.Dialer{Timeout: 10 * time.Second}
		return d.DialContext(ctx, "unix", sock)
	}
	targetAddr := net.JoinHostPort(rule.TargetHost, strconv.Itoa(rule.TargetPort))
	if m.LocalDial != nil {
		return m.LocalDial(ctx, targetAddr)
	}
	d := &net.Dialer{Timeout: 10 * time.Second}
	return d.DialContext(ctx, "tcp", targetAddr)
}

func (f *activeForward) serve(ln net.Listener, handle func(net.Conn)) {
	for !f.isStopped() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		f.mu.Lock()
		if f.draining || f.listener != ln {
			f.mu.Unlock()
			conn.Close()
			return
		}
		f.streams.Add(1)
		f.activeConns.Add(1)
		f.mu.Unlock()
		go func(conn net.Conn) {
			defer f.streams.Done()
			defer f.activeConns.Add(-1)
			defer conn.Close()
			stopClose := context.AfterFunc(f.ctx, func() { _ = conn.Close() })
			defer stopClose()
			if !f.isStopped() {
				handle(conn)
			}
		}(conn)
	}
}

func (f *activeForward) proxy(conn, target net.Conn) {
	stopClose := context.AfterFunc(f.ctx, func() { _ = target.Close() })
	defer stopClose()
	if !f.isStopped() {
		proxyConns(conn, target)
	}
}

func (m *ForwardManager) serveLocalForward(sf *serverForwards, af *activeForward, ln net.Listener) {
	af.serve(ln, func(localConn net.Conn) {
		dialCtx, cancel := context.WithTimeout(af.ctx, 15*time.Second)
		remoteConn, err := m.dialRemoteTarget(dialCtx, sf, af.rule)
		cancel()
		if err != nil {
			return
		}
		defer remoteConn.Close()
		af.proxy(localConn, remoteConn)
	})
}

func (m *ForwardManager) serveRemoteForward(af *activeForward, ln net.Listener) {
	af.serve(ln, func(remoteConn net.Conn) {
		dialCtx, cancel := context.WithTimeout(af.ctx, 10*time.Second)
		localConn, err := m.dialLocalTarget(dialCtx, af.rule)
		cancel()
		if err != nil {
			return
		}
		defer localConn.Close()
		af.proxy(remoteConn, localConn)
	})
}

func (m *ForwardManager) handleSOCKS5Conn(sf *serverForwards, af *activeForward, conn net.Conn) {
	_ = conn.SetDeadline(time.Now().Add(15 * time.Second))

	var hdr [2]byte
	if _, err := io.ReadFull(conn, hdr[:]); err != nil || hdr[0] != 0x05 {
		return
	}
	nMethods := int(hdr[1])
	if nMethods == 0 {
		_, _ = conn.Write([]byte{0x05, 0xFF})
		return
	}
	methods := make([]byte, nMethods)
	if _, err := io.ReadFull(conn, methods); err != nil {
		return
	}
	supportsNoAuth := false
	for _, mth := range methods {
		if mth == 0x00 {
			supportsNoAuth = true
			break
		}
	}
	if !supportsNoAuth {
		_, _ = conn.Write([]byte{0x05, 0xFF})
		return
	}
	if _, err := conn.Write([]byte{0x05, 0x00}); err != nil {
		return
	}

	var reqHdr [4]byte
	if _, err := io.ReadFull(conn, reqHdr[:]); err != nil || reqHdr[0] != 0x05 {
		return
	}
	if reqHdr[1] != 0x01 {
		_, _ = conn.Write([]byte{0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}

	var host string
	switch reqHdr[3] {
	case 0x01:
		var ip [4]byte
		if _, err := io.ReadFull(conn, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
	case 0x03:
		var lenBuf [1]byte
		if _, err := io.ReadFull(conn, lenBuf[:]); err != nil {
			return
		}
		domain := make([]byte, int(lenBuf[0]))
		if _, err := io.ReadFull(conn, domain); err != nil {
			return
		}
		host = string(domain)
	case 0x04:
		var ip [16]byte
		if _, err := io.ReadFull(conn, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
	default:
		_, _ = conn.Write([]byte{0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}

	var portBuf [2]byte
	if _, err := io.ReadFull(conn, portBuf[:]); err != nil {
		return
	}
	port := int(binary.BigEndian.Uint16(portBuf[:]))
	targetAddr := net.JoinHostPort(host, strconv.Itoa(port))

	_ = conn.SetDeadline(time.Time{})

	dialCtx, cancel := context.WithTimeout(af.ctx, 15*time.Second)
	client, err := m.ensureLiveClient(dialCtx, sf)
	var remoteConn net.Conn
	if err == nil {
		remoteConn, err = client.DialContext(dialCtx, "tcp", targetAddr)
	}
	cancel()
	if err != nil {
		_, _ = conn.Write([]byte{0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}
	defer remoteConn.Close()

	if _, err := conn.Write([]byte{0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0}); err != nil {
		return
	}
	af.proxy(conn, remoteConn)
}

func proxyConns(a, b net.Conn) {
	type copyDone struct {
		halfClosed bool
		err        error
	}
	done := make(chan copyDone, 2)
	cp := func(dst, src net.Conn) {
		buf := make([]byte, 32*1024)
		_, err := io.CopyBuffer(dst, src, buf)
		halfClosed := false
		if err == nil {
			if cw, ok := dst.(interface{ CloseWrite() error }); ok {
				if cw.CloseWrite() == nil {
					halfClosed = true
				}
			}
		}
		done <- copyDone{halfClosed: halfClosed, err: err}
	}
	go cp(a, b)
	go cp(b, a)

	first := <-done
	if !first.halfClosed || first.err != nil {
		_ = a.Close()
		_ = b.Close()
		<-done
		return
	}
	// First direction cleanly half-closed dst; allow the reverse direction to flush its reply!
	<-done
	_ = a.Close()
	_ = b.Close()
}
