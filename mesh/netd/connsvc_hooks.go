package netd

import (
	"context"
	"crypto/subtle"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"time"

	"github.com/quic-go/quic-go"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/proto"
)

var errMeshNotConnected = conn.APIError{
	Code: conn.ErrCodeRouteUnavailable, Message: "组网引擎未登录", Retryable: true, Stage: conn.StageRoute,
}

// ConnServiceHooks binds Mesh hooks to the daemon returned at the time of each
// call.
func ConnServiceHooks(resolve func() (*Daemon, error), base connsvc.Hooks) connsvc.Hooks {
	base.ClientVersion = DaemonVersion
	// Agent local PTYs use the same hosted sessions as /v1/conn. Do not
	// advertise the Agent event format as a control capability.
	base.AgentCapabilities = func() []string { return []string{"pty.hosted", "pty.sessions"} }
	current := func() *Daemon {
		if resolve != nil {
			if d, err := resolve(); err == nil {
				return d
			}
		}
		return nil
	}
	base.SelfNodeID = func() string {
		if d := current(); d != nil {
			return d.connSelfNodeID()
		}
		return ""
	}
	base.PeerLookup = func(peerID string) (conn.PeerRouteState, bool) {
		if d := current(); d != nil {
			return d.PeerRouteState(peerID)
		}
		return conn.PeerRouteState{}, false
	}
	base.DialPeerSubnet = func(ctx context.Context, peerID, addr string) (net.Conn, error) {
		if d := current(); d != nil {
			stream, err := d.DialPeerSubnetTCP(ctx, peerID, addr)
			return stream, connPeerPolicyError(err, peerGrantRef{})
		}
		return nil, errMeshNotConnected
	}
	base.DialPeerHostSSH = func(ctx context.Context, peerID string) (net.Conn, error) {
		if d := current(); d != nil {
			stream, err := d.DialPeerHostSSH(ctx, peerID)
			return stream, connPeerPolicyError(err, peerGrantRef{})
		}
		return nil, errMeshNotConnected
	}
	base.ProbePeer = func(ctx context.Context, peerID string) (proto.RouteInfo, error) {
		if d := current(); d != nil {
			status, err := d.PingPeer(ctx, peerID)
			if err != nil {
				return proto.RouteInfo{}, connPeerStreamError(err, peerGrantRef{})
			}
			if status.Route != nil {
				return *status.Route, nil
			}
		}
		return proto.RouteInfo{}, errMeshNotConnected
	}
	base.StartLocalForward = func(ctx context.Context, peerID string, remotePort, localPort int) (proto.LocalForwardStatus, error) {
		if d := current(); d != nil {
			return d.startLocalForward(ctx, peerID, remotePort, localPort, false)
		}
		return proto.LocalForwardStatus{}, errMeshNotConnected
	}
	base.DrainLocalForward = func(id string) error {
		if d := current(); d != nil {
			return d.forwardManager.Drain(id)
		}
		return errMeshNotConnected
	}
	base.StopLocalForward = func(id string, localPort int) error {
		if d := current(); d != nil {
			return d.StopLocalForward(id, localPort)
		}
		return errMeshNotConnected
	}
	base.ListLocalForwards = func(peerID string) []proto.LocalForwardStatus {
		if d := current(); d != nil {
			return d.ListLocalForwards(peerID)
		}
		return nil
	}
	base.BindPeerControl = func(ctx context.Context, peerID string, req proto.StreamOpenRequest) (connsvc.PeerControlLink, error) {
		if d := current(); d != nil {
			return d.bindPeerControl(ctx, peerID, req)
		}
		return connsvc.PeerControlLink{}, errMeshNotConnected
	}
	base.OpenPeerStream = func(ctx context.Context, peerID string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
		if d := current(); d != nil {
			return d.openConnPeerStream(ctx, peerID, req)
		}
		return nil, proto.StreamOpenResponse{}, errMeshNotConnected
	}
	base.PeerStreamRoute = func(peerID string, stream io.ReadWriteCloser, resp proto.StreamOpenResponse) proto.RouteInfo {
		if d := current(); d != nil {
			return d.connPeerStreamRoute(peerID, stream, resp)
		}
		return connPeerStreamFallback(peerID, resp.RouteKind)
	}
	base.WatchPeerStreamUpgrade = func(peerID string, stream io.ReadWriteCloser) (<-chan struct{}, func()) {
		if d := current(); d != nil {
			return d.watchConnPeerStreamUpgrade(peerID, stream)
		}
		return nil, nil
	}
	return base
}

func (d *Daemon) connSelfNodeID() string {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	if d.identity == nil {
		return ""
	}
	return d.identity.NodeID
}

// Resolve authorization and the carrying route once. A connection that starts
// draining between hello and an open must fail here, never redial under the
// already negotiated capabilities.
func (d *Daemon) bindPeerControl(ctx context.Context, peerID string, req proto.StreamOpenRequest) (connsvc.PeerControlLink, error) {
	if d.IsHibernated() {
		d.WakeOnDemand(ctx)
	}
	peer, err := d.peerForStream(ctx, peerID, &req)
	if err != nil {
		return connsvc.PeerControlLink{}, connPeerStreamError(err, peerGrantRef{})
	}
	learned := d.magicsock != nil && d.magicsock.learnedCandidateAddr(peerID) != nil
	entry, err := d.getOrDialPeer(ctx, peer, resolveStreamDialPolicy(req, peer, d.signalConnected.Load(), learned))
	if err != nil {
		return connsvc.PeerControlLink{}, connPeerStreamError(err, peerGrantRef{})
	}
	return connsvc.PeerControlLink{
		Lifetime: entry.conn.Context(), Release: entry.release,
		Open: func(ctx context.Context, r proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
			r.GrantTicket = req.GrantTicket
			if !entry.acquire() {
				return nil, proto.StreamOpenResponse{}, conn.ErrRouteUnavailable
			}
			openCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
			raw, err := entry.conn.OpenStreamSync(openCtx)
			cancel()
			if err != nil {
				entry.release()
				if ctx.Err() == nil {
					d.evictConnEntry(peerID, entry)
				}
				return nil, proto.StreamOpenResponse{}, connPeerStreamError(err, peerGrantRef{})
			}
			stream := &trackedStream{BufferedStream: NewBufferedStream(raw), entry: entry, peerGrant: d.peerGrantForStream(peerID, r.GrantTicket)}
			response, err := exchangePeerStreamHeader(ctx, stream, r)
			if err == nil {
				response.RouteKind = classifyPeerRoute(entry.linkType, peer.Endpoints, entry.remoteAddr)
				if response.OK {
					return &connPeerStream{trackedStream: stream, pty: r.Kind == proto.StreamPeerPTY}, response, nil
				}
				err = peerStreamResponseError(response)
			} else if ctx.Err() == nil && !isPeerStreamPolicyError(err) {
				d.evictConnEntry(peerID, entry)
			}
			stream.CancelRead(0)
			stream.Close()
			return nil, response, connPeerStreamError(err, stream.peerGrant)
		},
	}, nil
}

func (d *Daemon) openConnPeerStream(ctx context.Context, peerID string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) {
	stream, response, err := d.OpenPeerStream(ctx, peerID, req)
	if err != nil {
		return nil, response, connPeerStreamError(err, peerGrantRef{})
	}
	return &connPeerStream{trackedStream: stream, pty: req.Kind == proto.StreamPeerPTY}, response, nil
}

// connPeerStreamError is the single translation from Mesh stream failures into
// connsvc errors. Preserve the byte-stream EOF and half-close contract.
func connPeerStreamError(err error, grant peerGrantRef) error {
	if err == nil {
		return nil
	}
	if denial, denied := peerStreamDenial(err); denied {
		if detail := grant.detail(denial); detail != nil {
			denial.DenyDetail = *detail
		}
		return conn.ToAPIError(denial, conn.StageRoute)
	}
	var rejected peerStreamOpenRejection
	var protocolErr peerStreamProtocolError
	code, stage := conn.ErrCodeRouteUnavailable, conn.StageRoute
	switch {
	case errors.As(err, &protocolErr):
		code, stage = conn.ErrCodeInternal, conn.StageChannel
		switch protocolErr.code {
		case proto.StreamOpenInvalidRequest:
			code = conn.ErrCodeInvalidRequest
		case proto.StreamOpenSessionNotFound:
			code = conn.ErrCodeSessionNotFound
		case proto.StreamOpenSessionTerminated:
			code = conn.ErrCodeSessionTerminated
		}
	case errors.As(err, &rejected):
		code, stage = conn.ErrCodeInternal, conn.StageChannel
	case errors.Is(err, context.Canceled):
		code = conn.ErrCodeCancelled
	}
	return conn.APIError{Code: code, Message: err.Error(), Retryable: code.Retryable(), Stage: stage}
}

// Keep ordinary network errors intact on the byte stream used by sshcore.
func connPeerPolicyError(err error, grant peerGrantRef) error {
	if isPeerStreamPolicyError(err) {
		return connPeerStreamError(err, grant)
	}
	return err
}

type connPeerStream struct {
	*trackedStream
	pty bool
}

func (s *connPeerStream) Read(p []byte) (int, error) {
	n, err := s.trackedStream.Read(p)
	if errors.Is(err, io.EOF) {
		return n, err
	}
	return n, connPeerStreamError(err, s.peerGrant)
}

func (s *connPeerStream) Write(p []byte) (int, error) {
	n, err := s.trackedStream.Write(p)
	return n, s.writeError(err)
}

func (s *connPeerStream) CloseWrite() error {
	err := s.trackedStream.CloseWrite()
	if s.resumable == nil {
		// quic-go's Close may replace STOP_SENDING with an untyped error.
		if cause := context.Cause(s.BufferedStream.Context()); isPeerStreamPolicyError(cause) || s.ptyInputStopped(cause) {
			err = cause
		}
	}
	return s.writeError(err)
}

func (s *connPeerStream) ptyInputStopped(err error) bool {
	var streamErr *quic.StreamError
	return s.pty && errors.As(err, &streamErr) && streamErr.Remote && streamErr.ErrorCode == 0
}

func (s *connPeerStream) writeError(err error) error {
	if s.ptyInputStopped(err) {
		return connsvc.ErrPeerPTYInputStopped
	}
	return connPeerStreamError(err, s.peerGrant)
}

func (s *connPeerStream) InterruptRead() {
	// Keep the connection reference until Close so a draining transport can
	// still send frames that were already in flight when migration began.
	if s.resumable != nil {
		_ = s.resumable.Close()
	} else {
		s.BufferedStream.CancelRead(0)
	}
}

func (s *connPeerStream) Close() error {
	s.InterruptRead()
	return s.trackedStream.Close()
}

func (d *Daemon) connPeerStreamRoute(peerID string, stream io.ReadWriteCloser, resp proto.StreamOpenResponse) proto.RouteInfo {
	var entry *peerConnEntry
	if peer, ok := stream.(*connPeerStream); ok {
		entry, _ = peer.routeTransport()
	}
	if route := d.peerRouteInfoForEntry(peerID, entry); route != nil {
		return *route
	}
	return connPeerStreamFallback(peerID, resp.RouteKind)
}

func connPeerStreamFallback(peerID string, kind proto.RouteKind) proto.RouteInfo {
	if kind == "" {
		kind = proto.RouteMeshDirect
	}
	route := nativePeerRoute(kind)
	route.Via = []string{peerID}
	route.ObservedAt = time.Now().UTC()
	return route
}

func (d *Daemon) watchConnPeerStreamUpgrade(peerID string, stream io.ReadWriteCloser) (<-chan struct{}, func()) {
	peer, ok := stream.(*connPeerStream)
	if !ok || !peer.entry.canUpgradeToBetterDirect() {
		return nil, nil
	}
	return d.subscribeConnUpgrade(peerID, peer.entry)
}

func (d *Daemon) controlTokenMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.EscapedPath() {
		case openssh.InternalAskpassPath, openssh.InternalDialPath:
			next.ServeHTTP(w, r)
			return
		}
		got := strings.TrimSpace(r.Header.Get(controlTokenHeader))
		if subtle.ConstantTimeCompare([]byte(got), []byte(d.controlToken)) != 1 {
			if d.Service != nil {
				w.Header().Set("AirTTY-Instance", d.Service.ControlInstanceID())
			}
			writeControlUnauthorized(w, r)
			return
		}
		next.ServeHTTP(w, r)
	})
}

func writeControlUnauthorized(w http.ResponseWriter, r *http.Request) {
	const message = "missing or invalid control token"
	if strings.HasPrefix(r.URL.Path, "/v1/conn/") {
		writeControlJSON(w, http.StatusUnauthorized, conn.APIError{Code: conn.ErrCodePolicyDenied, Message: message})
		return
	}
	writeControlError(w, http.StatusUnauthorized, errors.New(message))
}
