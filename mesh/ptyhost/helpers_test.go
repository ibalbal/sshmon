package ptyhost

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"strings"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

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
	cli, srv := testkit.NewDuplexPipePair()
	done := make(chan struct{})
	go func() {
		defer close(done)
		sess.AttachWithCaller(ctx, srv, caller, req, proto.RouteMeshDirect, resumed)
	}()
	br := bufio.NewReader(cli)
	var resp proto.StreamOpenResponse
	if err := frame.ReadJSONLine(br, frame.MaxHeaderLine, &resp); err != nil {
		_ = cli.Close()
		<-done
		t.Fatalf("frame.ReadJSONLine openResp: %v", err)
	}
	if !resp.OK {
		_ = cli.Close()
		<-done
		t.Fatalf("expected OK openResp, got %+v", resp)
	}
	return &ptyTestClient{
		conn: cli,
		br:   br,
		fw:   frame.NewWriter(cli),
		resp: resp,
		done: done,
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
	select {
	case r := <-ch:
		if r.err != nil {
			t.Fatalf("readControlMatching failed: %v", r.err)
		}
		return r.ctrl
	case <-time.After(timeout):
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
	select {
	case r := <-ch:
		if r.err != nil {
			t.Fatalf("readDataContaining(%q) failed: %v (got=%q)", substr, r.err, r.data)
		}
		return r.data
	case <-time.After(timeout):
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
