package netd

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/quic-go/quic-go"

	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
)

func TestCrossAccountGrantSurvivesPTYDenialDuringDirectoryRefresh(t *testing.T) {
	peers := newSharedPolicyPeers(t)
	grant := peers.useGrant(t, "unsynced-grant")
	peer, err := peers.client.lookupPeerForStream(grant.NodeID, grant.ID)
	if err != nil {
		t.Fatal(err)
	}
	expiry := time.Now().UTC().Add(30 * time.Minute)
	grant.ExpiresAt = &expiry
	payload := &proto.GrantTicketPayload{GrantID: grant.ID, ShareCodeID: grant.ShareCodeID, TargetNodeID: grant.NodeID}
	refreshStarted, releaseRefresh := holdGrantDirectoryResponse(t, peers.owner, grant)

	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	conn, ptyHandled := dialOrderedGrantTestConn(t, ctx, peers)
	req := proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, GrantTicket: peer.GrantTicket}
	resp := exchangeGrantTestStream(t, ctx, openGrantTestStream(t, ctx, conn), req)
	if resp.OK || resp.DenyReason != proto.DenyNotPermitted {
		t.Fatalf("PTY response = %+v, want notPermitted from the ticket's PTY policy", resp)
	}
	metrics := openGrantTestStream(t, ctx, conn)
	// Reserve the next stream on the same connection, then wait for the denied
	// handler to finish before sending the metrics header.
	select {
	case <-ptyHandled:
	case <-ctx.Done():
		t.Fatal("PTY handler did not finish")
	}

	req.Kind = proto.StreamPeerMetrics
	resp = exchangeGrantTestStream(t, ctx, metrics, req)
	if !resp.OK {
		t.Fatalf("first metrics response = %+v, want success with no cached grant", resp)
	}
	select {
	case <-refreshStarted:
	case <-ctx.Done():
		t.Fatal("opening metrics did not start the background share refresh")
	}
	if got := peers.owner.givenGrantExpiry(payload); got != nil {
		t.Fatalf("grant expiry = %v before the directory response was released", got)
	}
	second := openGrantTestStream(t, ctx, conn)
	resp = exchangeGrantTestStream(t, ctx, second, req)
	if !resp.OK {
		t.Fatalf("second metrics response = %+v, want success during the share refresh", resp)
	}
	readPolicyTestMetricAfter(t, metrics.br, -1)
	readPolicyTestMetricAfter(t, second.br, -1)
	releaseRefresh()
	testkit.WaitForCondition(t, 3*time.Second, "background share refresh installed grant expiry", func() bool {
		got := peers.owner.givenGrantExpiry(payload)
		return got != nil && got.Equal(expiry)
	})
}

func holdGrantDirectoryResponse(t *testing.T, owner *Daemon, grant proto.ShareGrantInfo) (<-chan struct{}, func()) {
	t.Helper()
	started := make(chan struct{}, 1)
	release, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	owner.SetHTTPClientForTest(&http.Client{Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
		res := httptest.NewRecorder()
		if req.Method != http.MethodGet || req.URL.Path != "/api/v1/shares" {
			res.WriteHeader(http.StatusNotFound)
			return res.Result(), nil
		}
		select {
		case started <- struct{}{}:
		default:
		}
		select {
		case <-release.Done():
		case <-req.Context().Done():
			return nil, req.Context().Err()
		}
		if err := json.NewEncoder(res).Encode(struct {
			GrantsGiven []proto.ShareGrantInfo `json:"grantsGiven"`
		}{GrantsGiven: []proto.ShareGrantInfo{grant}}); err != nil {
			return nil, err
		}
		return res.Result(), nil
	})})
	owner.stateMu.Lock()
	owner.session.ServerURL = "https://mesh.example.test"
	owner.session.AccessToken = "grant-directory-test"
	owner.stateMu.Unlock()
	owner.signalConnected.Store(true)
	return started, cancel
}

func dialOrderedGrantTestConn(t *testing.T, ctx context.Context, peers sharedPolicyPeers) (quic.Connection, <-chan struct{}) {
	t.Helper()
	listener, err := quic.ListenAddr("127.0.0.1:0", BuildServerTLSConfig(peers.owner.tlsCert, peers.owner.verifyInboundHandshakeCaller), nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	ptyHandled := make(chan struct{})
	go func() {
		conn, err := listener.Accept(ctx)
		if err != nil {
			return
		}
		defer conn.CloseWithError(0, "test complete")
		stream, err := conn.AcceptStream(ctx)
		if err != nil {
			return
		}
		callerPub, _ := ExtractConnPeerPublicKey(conn.ConnectionState().TLS)
		peers.owner.handleInboundStream(stream, callerPub, classifyPeerRoute(connLinkType(conn), nil, displayRemoteAddr(conn.RemoteAddr())))
		close(ptyHandled)
		peers.owner.serveInboundConn(conn)
	}()
	config, err := BuildClientTLSConfig(peers.client.tlsCert, peers.owner.SelfNodeID(), peers.owner.pubKey)
	if err != nil {
		t.Fatal(err)
	}
	conn, err := quic.DialAddr(ctx, listener.Addr().String(), config, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.CloseWithError(0, "test complete") })
	return conn, ptyHandled
}

func openGrantTestStream(t *testing.T, ctx context.Context, conn quic.Connection) *trackedStream {
	t.Helper()
	raw, err := conn.OpenStreamSync(ctx)
	if err != nil {
		t.Fatalf("open stream on the original connection: %v", err)
	}
	stream := &trackedStream{BufferedStream: NewBufferedStream(raw)}
	t.Cleanup(func() {
		stream.CancelRead(0)
		_ = stream.Close()
	})
	return stream
}

func exchangeGrantTestStream(t *testing.T, ctx context.Context, stream *trackedStream, req proto.StreamOpenRequest) proto.StreamOpenResponse {
	t.Helper()
	resp, err := exchangePeerStreamHeader(ctx, stream, req)
	if err != nil {
		t.Fatalf("exchange %s on the original connection: %v", req.Kind, err)
	}
	if deadline, ok := ctx.Deadline(); ok {
		_ = stream.SetReadDeadline(deadline)
	}
	return resp
}
