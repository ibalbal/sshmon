package connsvc

import (
	"bufio"
	"context"
	"io"
	"slices"
	"sync"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

// PeerControlLink owns one reference to a single authenticated connection.
// Open must never redial. Lifetime.Done identifies that transport, not a stream.
type PeerControlLink struct {
	Lifetime context.Context
	Open     func(context.Context, proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error)
	Release  func()
}

type peerControlKey struct {
	nodeID, instanceID string
}

// links identifies the live connection (also while its hello is in flight).
// Capability sets are shared only within one node/instance pair on that link.
type peerControlCache struct {
	mu           sync.Mutex
	links        map[string]*peerAgreement
	capabilities map[peerControlKey][]string
}

type peerAgreement struct {
	link  <-chan struct{}
	key   peerControlKey
	ready chan struct{}
	err   error
}

func (c *peerControlCache) forget(node string, a *peerAgreement) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.links[node] == a {
		delete(c.capabilities, a.key)
		delete(c.links, node)
	}
}

func (c *peerControlCache) ensure(ctx context.Context, node string, l PeerControlLink) ([]string, error) {
	done := l.Lifetime.Done()
	if done == nil || l.Lifetime.Err() != nil {
		return nil, conn.ErrRouteUnavailable
	}
	c.mu.Lock()
	a := c.links[node]
	if a != nil && a.link == done {
		c.mu.Unlock()
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-done:
			return nil, conn.ErrRouteUnavailable
		case <-a.ready:
		}
		c.mu.Lock()
		defer c.mu.Unlock()
		if a.err != nil {
			return nil, a.err
		}
		if c.links[node] != a {
			return nil, conn.ErrRouteUnavailable
		}
		return c.capabilities[a.key], nil
	}
	if a != nil {
		delete(c.capabilities, a.key)
	}
	if c.links == nil {
		c.links = make(map[string]*peerAgreement)
		c.capabilities = make(map[peerControlKey][]string)
	}
	a = &peerAgreement{link: done, ready: make(chan struct{})}
	c.links[node] = a
	c.mu.Unlock()

	hello, err := readPeerHello(ctx, l)
	c.mu.Lock()
	defer c.mu.Unlock()
	defer close(a.ready)
	if c.links[node] != a || l.Lifetime.Err() != nil {
		err = conn.ErrRouteUnavailable
	}
	if err != nil {
		a.err = err
		if c.links[node] == a {
			delete(c.links, node)
		}
		return nil, err
	}
	a.key = peerControlKey{node, hello.InstanceID}
	c.capabilities[a.key] = hello.Protocol.Capabilities
	context.AfterFunc(l.Lifetime, func() { c.forget(node, a) })
	return c.capabilities[a.key], nil
}

func peerUpgrade(missing ...string) conn.APIError {
	return conn.APIError{Code: conn.ErrCodeUpgradeRequired, Stage: conn.StagePeer, Message: "peer control protocol upgrade required",
		Upgrade: &proto.Upgrade{Target: "peerNetd", RequiredVersion: proto.PeerControlProtocolVersion, MissingCapabilities: missing}}
}

func peerOpenError(kind proto.StreamKind, resp proto.StreamOpenResponse, err error) error {
	if resp.ErrorCode == proto.StreamOpenUpgradeRequired {
		u := resp.Upgrade
		if resp.OK || u == nil || u.RequiredVersion == "" || (u.Target != "localNetd" && u.Target != "peerNetd") {
			return invalidRequest("invalid peer upgrade error")
		}
		return conn.APIError{Code: conn.ErrCodeUpgradeRequired, Stage: conn.StagePeer, Message: "peer control protocol upgrade required", Upgrade: u}
	}
	if resp.Upgrade != nil {
		return invalidRequest("unexpected peer upgrade payload")
	}
	if kind == proto.StreamPeerHello && !resp.OK && resp.DenyReason == "" && resp.ErrorCode == "" &&
		(resp.Error == "unsupported stream kind" || resp.Error == `unsupported stream kind "PEER_HELLO"`) {
		return peerUpgrade()
	}
	if err != nil {
		return err
	}
	if !resp.OK {
		return invalidRequest("invalid peer open response")
	}
	return nil
}

func readPeerHello(ctx context.Context, l PeerControlLink) (proto.ControlHello, error) {
	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	var hello proto.ControlHello
	wire, response, err := l.Open(ctx, proto.StreamOpenRequest{Kind: proto.StreamPeerHello, ControlProtocol: proto.PeerControlProtocolVersion})
	if wire != nil {
		defer wire.Close()
	}
	if err := peerOpenError(proto.StreamPeerHello, response, err); err != nil {
		return hello, err
	}
	if wire == nil {
		return hello, invalidRequest("missing peer hello stream")
	}
	stop := context.AfterFunc(ctx, func() { interruptPeerPTYRead(wire) })
	defer stop()
	if err := frame.ReadJSONLine(bufio.NewReader(wire), frame.MaxHeaderLine, &hello); err != nil {
		if ctx.Err() != nil {
			return hello, ctx.Err()
		}
		return hello, err
	}
	if hello.InstanceID == "" {
		return hello, invalidRequest("missing peer instance ID")
	}
	local := proto.PeerControlProtocolHandshake("netd", "")
	if proto.EvaluateHandshake(local, hello.Protocol) == proto.UpgradeRequired {
		failure := peerUpgrade()
		if order, err := proto.CompareProtocolVersions(hello.Protocol.ProtocolVersion, local.ProtocolVersion); err == nil && order > 0 {
			failure.Upgrade.Target = "localNetd"
			failure.Upgrade.RequiredVersion = hello.Protocol.ProtocolVersion
		}
		return hello, failure
	}
	return hello, nil
}

func (s *Service) openPeerControl(ctx context.Context, node string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
	var empty proto.StreamOpenResponse
	if s.hooks.BindPeerControl == nil {
		return nil, empty, conn.ErrRouteUnavailable
	}
	req.ControlProtocol = proto.PeerControlProtocolVersion
	link, err := s.hooks.BindPeerControl(ctx, node, req)
	if err != nil {
		return nil, empty, err
	}
	defer link.Release()
	offered, err := s.peerControl.ensure(ctx, node, link)
	if err != nil {
		return nil, empty, err
	}
	required := []string{"pty.sessions"}
	if req.Kind == proto.StreamPeerPTY {
		required = []string{
			"pty.hosted", "pty.shellGeneration", "pty.inputDropped",
			"pty.replayFrom", "pty.replayUntil", "pty.outputGeneration",
			"pty.outputSize", "pty.resumeIntent", "pty.closeRequest",
		}
	}
	var missing []string
	for _, cap := range required {
		if !slices.Contains(offered, cap) {
			missing = append(missing, cap)
		}
	}
	if len(missing) > 0 {
		return nil, empty, peerUpgrade(missing...)
	}
	if link.Lifetime.Err() != nil {
		return nil, empty, conn.ErrRouteUnavailable
	}
	if err := ctx.Err(); err != nil {
		return nil, empty, err
	}
	wire, response, err := link.Open(ctx, req)
	if err := peerOpenError(req.Kind, response, err); err != nil {
		if wire != nil {
			wire.Close()
		}
		return nil, response, err
	}
	return wire, response, nil
}
