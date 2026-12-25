package ptyhost

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

const defaultTestTimeout = 5 * time.Second

func waitSignal(t *testing.T, ch <-chan struct{}, desc string) {
	t.Helper()
	timer := time.NewTimer(defaultTestTimeout)
	defer timer.Stop()
	select {
	case <-ch:
	case <-timer.C:
		t.Fatalf("timed out waiting for %s after %v", desc, defaultTestTimeout)
	}
}

// blockingWriteStream wraps a DuplexPipeConn so tests can deterministically stall
// outbound pump writes without blocking inbound reads or cleanup.
type blockingWriteStream struct {
	*testkit.DuplexPipeConn
	armed    atomic.Bool
	blocked  chan struct{}
	release  chan struct{}
	blockOne sync.Once
	relOne   sync.Once
}

func newBlockingWriteStream(base *testkit.DuplexPipeConn) *blockingWriteStream {
	return &blockingWriteStream{
		DuplexPipeConn: base,
		blocked:        make(chan struct{}),
		release:        make(chan struct{}),
	}
}

func (s *blockingWriteStream) arm() { s.armed.Store(true) }

func (s *blockingWriteStream) unblock() {
	s.relOne.Do(func() { close(s.release) })
}

func (s *blockingWriteStream) Write(p []byte) (int, error) {
	if s.armed.Load() {
		s.blockOne.Do(func() { close(s.blocked) })
		<-s.release
	}
	return s.DuplexPipeConn.Write(p)
}

func (s *blockingWriteStream) Close() error {
	s.unblock()
	return s.DuplexPipeConn.Close()
}

type ptyTestClient struct {
	conn *testkit.DuplexPipeConn
	br   *bufio.Reader
	fw   *frame.Writer
	resp proto.StreamOpenResponse
	done chan struct{}
}

func attachTestClient(
	t *testing.T,
	ctx context.Context,
	sess *Session,
	caller Caller,
	req proto.StreamOpenRequest,
	resumed bool,
) *ptyTestClient {
	t.Helper()
	return attachTestClientWithServerStream(t, ctx, sess, caller, req, resumed, nil)
}

func attachTestClientWithServerStream(
	t *testing.T,
	ctx context.Context,
	sess *Session,
	caller Caller,
	req proto.StreamOpenRequest,
	resumed bool,
	wrapServer func(*testkit.DuplexPipeConn) io.ReadWriteCloser,
) *ptyTestClient {
	t.Helper()
	cli, srv := testkit.NewDuplexPipePair()
	var serverStream io.ReadWriteCloser = srv
	if wrapServer != nil {
		serverStream = wrapServer(srv)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		sess.AttachWithCaller(ctx, serverStream, caller, req, proto.RouteMeshDirect, resumed)
	}()
	br := bufio.NewReader(cli)
	var resp proto.StreamOpenResponse
	openCh := make(chan error, 1)
	go func() {
		openCh <- frame.ReadJSONLine(br, frame.MaxHeaderLine, &resp)
	}()
	timer := time.NewTimer(defaultTestTimeout)
	defer timer.Stop()
	select {
	case err := <-openCh:
		if err != nil {
			_ = cli.Close()
			_ = serverStream.Close()
			waitSignal(t, done, "attach goroutine after open error")
			t.Fatalf("frame.ReadJSONLine openResp: %v", err)
		}
	case <-timer.C:
		_ = cli.Close()
		_ = serverStream.Close()
		<-openCh
		waitSignal(t, done, "attach goroutine after open timeout")
		t.Fatalf("timed out waiting for StreamOpenResponse after %v", defaultTestTimeout)
	}
	if !resp.OK {
		_ = cli.Close()
		_ = serverStream.Close()
		waitSignal(t, done, "attach goroutine after rejected open")
		t.Fatalf("expected OK openResp, got %+v", resp)
	}
	t.Cleanup(func() {
		_ = cli.Close()
		_ = serverStream.Close()
		waitSignal(t, done, "attach goroutine cleanup")
	})
	return &ptyTestClient{
		conn: cli,
		br:   br,
		fw:   frame.NewWriter(cli),
		resp: resp,
		done: done,
	}
}

func (c *ptyTestClient) readFrameBounded(t *testing.T, timeout time.Duration) (byte, []byte) {
	t.Helper()
	type res struct {
		ft      byte
		payload []byte
		err     error
	}
	ch := make(chan res, 1)
	go func() {
		ft, payload, err := frame.Read(c.br)
		ch <- res{ft, payload, err}
	}()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case r := <-ch:
		if r.err != nil {
			t.Fatalf("frame.Read failed: %v", r.err)
		}
		return r.ft, r.payload
	case <-timer.C:
		_ = c.conn.Close()
		<-ch
		t.Fatalf("timed out waiting for PTY frame after %v", timeout)
		return 0, nil
	}
}

// readAnnouncedOutputSize consumes the size frame a caught-up pump writes
// before it waits. Arming the next write after this stalls that next write.
// On an unbuffered pipe the size write is already blocked inside Write, so
// arming first never observes it.
func readAnnouncedOutputSize(t *testing.T, c *ptyTestClient) proto.PTYOutputSizePayload {
	t.Helper()
	ft, payload := c.readFrameBounded(t, defaultTestTimeout)
	if ft != proto.PTYFrameControl {
		t.Fatalf("expected outputSize, got ft=%d %q", ft, payload)
	}
	var size proto.PTYOutputSizePayload
	if err := json.Unmarshal(payload, &size); err != nil || size.Type != proto.PTYControlOutputSize || size.Cols < 2 || size.Rows < 1 {
		t.Fatalf("expected outputSize, got %s (%v)", payload, err)
	}
	return size
}

// readFrameSkippingSize returns the next frame that is not an outputSize control.
func readFrameSkippingSize(t *testing.T, c *ptyTestClient, timeout time.Duration) (byte, []byte) {
	t.Helper()
	for {
		ft, payload := c.readFrameBounded(t, timeout)
		if ft != proto.PTYFrameControl {
			return ft, payload
		}
		var header struct {
			Type string `json:"type"`
		}
		if json.Unmarshal(payload, &header) == nil && header.Type == proto.PTYControlOutputSize {
			continue
		}
		return ft, payload
	}
}

func readCloseDeniedSkippingSize(t *testing.T, c *ptyTestClient) proto.PTYCloseDeniedPayload {
	t.Helper()
	for {
		ft, payload := c.readFrameBounded(t, defaultTestTimeout)
		if ft != proto.PTYFrameControl {
			t.Fatalf("expected closeDenied control frame, got ft=%d payload=%q", ft, payload)
		}
		var header struct {
			Type string `json:"type"`
		}
		if err := json.Unmarshal(payload, &header); err != nil {
			t.Fatalf("closeDenied = %q err=%v", payload, err)
		}
		if header.Type == proto.PTYControlOutputSize {
			continue
		}
		var closeDenied proto.PTYCloseDeniedPayload
		if err := json.Unmarshal(payload, &closeDenied); err != nil || closeDenied.Type != proto.PTYControlCloseDenied {
			t.Fatalf("closeDenied = %q err=%v", payload, err)
		}
		return closeDenied
	}
}

func (c *ptyTestClient) readControlMatching(t *testing.T, timeout time.Duration, pred func(proto.PTYControlPayload) bool) proto.PTYControlPayload {
	t.Helper()
	type res struct {
		ctrl proto.PTYControlPayload
		err  error
	}
	ch := make(chan res, 1)
	go func() {
		for {
			ft, payload, err := frame.Read(c.br)
			if err != nil {
				ch <- res{err: err}
				return
			}
			if ft != proto.PTYFrameControl {
				continue
			}
			var ctrl proto.PTYControlPayload
			if json.Unmarshal(payload, &ctrl) == nil && pred(ctrl) {
				ch <- res{ctrl: ctrl}
				return
			}
		}
	}()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case r := <-ch:
		if r.err != nil {
			t.Fatalf("readControlMatching failed: %v", r.err)
		}
		return r.ctrl
	case <-timer.C:
		_ = c.conn.Close()
		<-ch
		t.Fatalf("timed out waiting for matching PTYFrameControl after %v", timeout)
		return proto.PTYControlPayload{}
	}
}

func (c *ptyTestClient) readDataContaining(t *testing.T, substr string, timeout time.Duration) string {
	t.Helper()
	type res struct {
		data string
		err  error
	}
	ch := make(chan res, 1)
	go func() {
		var buf bytes.Buffer
		for {
			ft, payload, err := frame.Read(c.br)
			if err != nil {
				ch <- res{data: buf.String(), err: err}
				return
			}
			if ft == proto.PTYFrameData {
				buf.Write(payload)
				if strings.Contains(buf.String(), substr) {
					ch <- res{data: buf.String()}
					return
				}
			}
		}
	}()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case r := <-ch:
		if r.err != nil {
			t.Fatalf("readDataContaining(%q) failed: %v (got=%q)", substr, r.err, r.data)
		}
		return r.data
	case <-timer.C:
		_ = c.conn.Close()
		<-ch
		t.Fatalf("timed out waiting for data containing %q", substr)
		return ""
	}
}

func newStubPTYManager(ringCap int) (*Host, *sync.Mutex, *[]*testkit.FakePTYHandle, *[]LaunchSpec) {
	var mu sync.Mutex
	var handles []*testkit.FakePTYHandle
	var specs []LaunchSpec
	mgr := NewHost(WithRingCapacity(ringCap), WithStarter(func(_, _ uint16, spec LaunchSpec) (Handle, error) {
		f := testkit.NewFakePTYHandle()
		mu.Lock()
		handles = append(handles, f)
		specs = append(specs, spec)
		mu.Unlock()
		return f, nil
	}))
	return mgr, &mu, &handles, &specs
}
