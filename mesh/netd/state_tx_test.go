package netd

import (
	"context"
	"fmt"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/quic-go/quic-go"

	"sshmon/mesh/connsvc"
	"sshmon/mesh/proto"
)

func TestDaemonStatusStateTransactions(t *testing.T) {
	d := newStatusMutationTestDaemon(t)
	const peerID = "peer"
	peer := proto.NodeInfo{ID: peerID, Online: true}
	setters := []struct {
		name string
		set  func(*stateTx)
	}{
		{"self policy", func(tx *stateTx) { tx.SetSelfPolicy(proto.NodeSelfPolicy{AllowHostMetrics: true}) }},
		{"self node ID", func(tx *stateTx) { tx.SetSelfNodeID("registered") }},
		{"session", func(tx *stateTx) {
			tx.SetSession(&persistedSession{LoggedIn: true, ServerURL: "https://airtty.example"})
		}},
		{"session user", func(tx *stateTx) { tx.RefreshSession(proto.AuthResponse{User: proto.UserInfo{ID: "user"}}) }},
		{"NAT", func(tx *stateTx) { tx.SetSelfNAT(proto.NATPublicOrIPv6) }},
		{"home relay", func(tx *stateTx) { tx.SetHomeRelay("region") }},
		{"relay regions", func(tx *stateTx) { tx.SetRelayRegions([]proto.RelayRegion{{ID: "region"}}) }},
		{"preferences", func(tx *stateTx) { tx.SetNetPrefs(proto.NetPreferences{DirectOnly: true}) }},
		{"peer table", func(tx *stateTx) { tx.ReplacePeers(map[string]proto.NodeInfo{peerID: peer}) }},
		{"peer", func(tx *stateTx) {
			updated := peer
			updated.Name = "updated"
			tx.SetPeer(updated)
		}},
		{"key conflict", func(tx *stateTx) { tx.SetPeerKeyConflict(peerID, true) }},
		{"link and address", func(tx *stateTx) { tx.SetPeerLink(peerID, proto.LinkDirect, "127.0.0.1:5100") }},
		{"RTT and observation time", func(tx *stateTx) { tx.SetPeerRTT(peerID, 30, time.UnixMilli(100)) }},
		{"peer error", func(tx *stateTx) { tx.SetPeerError(peerID, "unavailable") }},
		{"created shares", func(tx *stateTx) { tx.SetMyShares([]proto.ShareCodeInfo{{ID: "share"}}) }},
		{"received grants", func(tx *stateTx) { tx.SetReceivedGrants([]proto.ShareGrantInfo{{ID: "grant"}}) }},
		{"peer diagnostics deletion", func(tx *stateTx) { tx.DeletePeerDiagnostics(peerID) }},
		{"peer deletion", func(tx *stateTx) { tx.DeletePeer(peerID) }},
	}
	for _, setter := range setters {
		t.Run(setter.name, func(t *testing.T) {
			assertStatusEvents(t, d, 1, func() { d.updateState(setter.set) })
			assertStatusEvents(t, d, 0, func() { d.updateState(setter.set) })
		})
	}
	t.Run("one event for several changes", func(t *testing.T) {
		mutate := func() {
			d.updateState(func(tx *stateTx) {
				tx.SetSelfNAT(proto.NATUnknown)
				tx.SetHomeRelay("another-region")
				tx.SetPeer(peer)
				tx.SetPeerLink(peerID, proto.LinkRelay, "relay")
				tx.SetPeerRTT(peerID, 40, time.UnixMilli(101))
			})
		}
		assertStatusEvents(t, d, 1, mutate)
		assertStatusEvents(t, d, 0, mutate)
	})
	t.Run("private state", func(t *testing.T) {
		assertStatusEvents(t, d, 0, func() {
			d.updateState(func(tx *stateTx) {
				tx.RefreshSession(proto.AuthResponse{AccessToken: "refreshed"})
				tx.SetPeerLastPunch(peerID, time.Now())
				tx.SetPeerRTT("missing-peer", 8, time.UnixMilli(101))
			})
		})
	})
	t.Run("same RTT at a new observed time", func(t *testing.T) {
		assertStatusEvents(t, d, 1, func() {
			d.updateState(func(tx *stateTx) { tx.SetPeerRTT(peerID, 40, time.UnixMilli(102)) })
		})
	})
}

func TestDaemonStatusSignalConnected(t *testing.T) {
	d := newStatusMutationTestDaemon(t)
	assertStatusEvents(t, d, 1, func() { d.setSignalConnected(true) })
	assertStatusEvents(t, d, 0, func() { d.setSignalConnected(true) })
	assertStatusEvents(t, d, 1, func() { d.setSignalConnected(false) })
	assertStatusEvents(t, d, 0, func() { d.setSignalConnected(false) })
}

func TestDaemonStatusActiveConnection(t *testing.T) {
	d := newStatusMutationTestDaemon(t)
	const peerID = "peer"
	const addr = "127.0.0.1:5100"
	d.updateState(func(tx *stateTx) { tx.SetPeer(proto.NodeInfo{ID: peerID}) })

	var first, replacement *peerConnEntry
	assertStatusEvents(t, d, 1, func() {
		first = d.installActiveConn(peerID, newStatusTestConn(d.ctx), proto.LinkDirect, addr, nil, nil, 0)
	})
	assertStatusEvents(t, d, 0, func() {
		replacement = d.installActiveConn(peerID, newStatusTestConn(d.ctx), proto.LinkDirect, addr, nil, nil, 0)
	})
	assertStatusEvents(t, d, 0, func() { d.evictConnEntry(peerID, first) })
	assertStatusEvents(t, d, 1, func() { d.evictConnEntry(peerID, replacement) })
	assertStatusEvents(t, d, 0, func() { d.evictConnEntry(peerID, replacement) })

	// With unchanged diagnostics, only the active-connection source can publish.
	assertStatusEvents(t, d, 1, func() {
		d.installActiveConn(peerID, newStatusTestConn(d.ctx), proto.LinkDirect, addr, nil, nil, 0)
	})
}

type statusTestConn struct {
	quic.Connection
	ctx    context.Context
	cancel context.CancelFunc
}

func newStatusTestConn(parent context.Context) *statusTestConn {
	ctx, cancel := context.WithCancel(parent)
	return &statusTestConn{ctx: ctx, cancel: cancel}
}

func (c *statusTestConn) Context() context.Context { return c.ctx }

func (c *statusTestConn) CloseWithError(quic.ApplicationErrorCode, string) error {
	c.cancel()
	return nil
}

func newStatusMutationTestDaemon(t *testing.T) *Daemon {
	t.Helper()
	svc, err := connsvc.New(connsvc.Hooks{StateDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	d := &Daemon{ctx: ctx, cancel: cancel, Service: svc, activeConns: make(map[string]*peerConnEntry)}
	d.updateState(func(tx *stateTx) {
		tx.initialize(&persistedIdentity{}, &persistedSession{}, proto.NetPreferences{})
	})
	t.Cleanup(func() {
		d.cancelWorkers()
		d.closeActiveConns()
		d.wg.Wait()
		svc.Close()
	})
	return d
}

func assertStatusEvents(t *testing.T, d *Daemon, want uint64, mutate func()) {
	t.Helper()
	before := daemonStatusCursor(t, d.Service)
	mutate()
	if after := daemonStatusCursor(t, d.Service); after-before != want {
		t.Fatalf("status event count = %d, want %d", after-before, want)
	}
}

type snapshotEndRecorder struct {
	*httptest.ResponseRecorder
	done context.CancelFunc
}

func (r *snapshotEndRecorder) Flush() {
	r.ResponseRecorder.Flush()
	if strings.Contains(r.Body.String(), "event: snapshotEnd\n") {
		r.done()
	}
}

// On an otherwise idle service the snapshot cursor advances only for status
// events. The handler returns at snapshotEnd without a timeout or a live socket.
func daemonStatusCursor(t *testing.T, service *connsvc.Service) uint64 {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	req := httptest.NewRequest("GET", "/v1/conn/events", nil).WithContext(ctx)
	res := &snapshotEndRecorder{ResponseRecorder: httptest.NewRecorder(), done: cancel}
	service.Handler().ServeHTTP(res, req)
	for _, frame := range strings.Split(res.Body.String(), "\n\n") {
		line, rest, _ := strings.Cut(frame, "\n")
		if strings.HasPrefix(rest, "event: snapshotEnd\n") {
			_, seq, _ := strings.Cut(line, ":")
			_, raw, _ := strings.Cut(seq, ":")
			cursor, err := strconv.ParseUint(raw, 10, 64)
			if err != nil {
				t.Fatal(err)
			}
			return cursor
		}
	}
	t.Fatalf("missing snapshotEnd: %s", res.Body)
	return 0
}

func benchmarkStatusPeers() (*Daemon, map[string]proto.NodeInfo) {
	d := &Daemon{}
	peers := make(map[string]proto.NodeInfo, 200)
	for i := 0; i < 200; i++ {
		id := fmt.Sprintf("peer-%03d", i)
		peers[id] = proto.NodeInfo{ID: id, Online: true, Endpoints: []proto.CandidateEndpoint{{Addr: "127.0.0.1:5100"}}}
	}
	d.updateState(func(tx *stateTx) {
		tx.initialize(&persistedIdentity{}, &persistedSession{}, proto.NetPreferences{})
		tx.ReplacePeers(peers)
		tx.SetPeerRTT("peer-000", 20, time.UnixMilli(1))
	})
	return d, peers
}

func BenchmarkStateTxSetPeerRTT200(b *testing.B) {
	d, _ := benchmarkStatusPeers()
	var sample int64
	b.ReportAllocs()
	for b.Loop() {
		sample++
		d.updateState(func(tx *stateTx) {
			tx.SetPeerRTT("peer-000", 20+sample%2, time.UnixMilli(sample+1))
		})
	}
}

func BenchmarkStateTxReplacePeers200(b *testing.B) {
	d, peers := benchmarkStatusPeers()
	// Build a separately allocated directory, as a fresh server response does.
	replacement := make(map[string]proto.NodeInfo, len(peers))
	for id, peer := range peers {
		peer.Endpoints = append([]proto.CandidateEndpoint(nil), peer.Endpoints...)
		replacement[id] = peer
	}
	b.ReportAllocs()
	for b.Loop() {
		d.updateState(func(tx *stateTx) { tx.ReplacePeers(replacement) })
	}
}
