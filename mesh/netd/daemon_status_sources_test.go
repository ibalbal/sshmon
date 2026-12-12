package netd

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func TestDaemonStatusHibernationPublishesOnlyTransitions(t *testing.T) {
	ctx, d, server, events := daemonStatusTestServer(t)
	d.setHibernated(true)
	expectDaemonStatusRevision(t, events, 1)
	if !daemonStatusForTest(t, ctx, server).Hibernated {
		t.Fatal("hibernation did not reach status")
	}
	d.setHibernated(true)
	d.setHibernated(false)
	expectDaemonStatusRevision(t, events, 2)
	if daemonStatusForTest(t, ctx, server).Hibernated {
		t.Fatal("wake did not reach status")
	}
	d.setHibernated(false)
	d.setSignalConnected(true)
	expectDaemonStatusRevision(t, events, 3)
}

func TestDaemonStatusMagicSockPublishesOnlyChangedPaths(t *testing.T) {
	var changes atomic.Int32
	m := &MagicSock{
		peers:         make(map[string]*peerDirectState),
		closedCh:      make(chan struct{}),
		statusChanged: func() { changes.Add(1) },
	}
	t.Cleanup(func() { close(m.closedCh) })
	const peer = "peer"
	now := time.Now()
	addr := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 10000}
	nonce := [12]byte{1}
	m.ensurePeerStateLocked(peer).sentNonces[nonce] = now.Add(-4 * time.Millisecond).UnixNano()

	m.recordLearnedAddr(peer, addr, nil, false, nonce, now)
	expectStatusChanges(t, changes.Load(), 0)
	m.recordLearnedAddr(peer, addr, nil, true, nonce, now)
	expectStatusChanges(t, changes.Load(), 1)
	m.recordLearnedAddr(peer, addr, nil, true, nonce, now)
	expectStatusChanges(t, changes.Load(), 1)
	m.InvalidatePeerDirect(peer)
	expectStatusChanges(t, changes.Load(), 2)
	m.InvalidatePeerDirect(peer)
	expectStatusChanges(t, changes.Load(), 2)
	gotAddr, rtt, at := m.LastDirectRTT(peer)
	if !udpAddrEqual(gotAddr, addr) || rtt != 4*time.Millisecond || !at.Equal(now) {
		t.Fatalf("last measured path = %s %s %s", gotAddr, rtt, at)
	}
	m.ForgetPeerDirect(peer)
	gotAddr, rtt, at = m.LastDirectRTT(peer)
	if gotAddr != nil || rtt != 0 || !at.IsZero() {
		t.Fatalf("removed peer still has a measured path: %s %s %s", gotAddr, rtt, at)
	}
	expectStatusChanges(t, changes.Load(), 2)
}

func TestDaemonStatusPortMapperPublishesOnlyVisibleChanges(t *testing.T) {
	m := NewPortMapper(0, false)
	var changes int32
	m.statusChanged = func() { changes++ }

	m.SetEnabled(false)
	expectStatusChanges(t, changes, 0)
	m.SetEnabled(true)
	expectStatusChanges(t, changes, 1)
	m.SetEnabled(true)
	expectStatusChanges(t, changes, 1)
	m.storeMapping(nil, "router unavailable")
	expectStatusChanges(t, changes, 2)
	m.storeMapping(nil, "different router error")
	expectStatusChanges(t, changes, 2)
	mapping := &PortMapping{Protocol: "pcp", ExternalAddr: netip.MustParseAddrPort("8.8.8.8:1234"), IsGlobalIP: true}
	m.storeMapping(mapping, "")
	expectStatusChanges(t, changes, 3)
	renewed := *mapping
	renewed.ObtainedAt = time.Now()
	m.storeMapping(&renewed, "")
	expectStatusChanges(t, changes, 3)
}

func TestDaemonStatusLocalForwardsPublishOnlyVisibleChanges(t *testing.T) {
	d := &Daemon{
		ctx:      context.Background(),
		identity: &persistedIdentity{NodeID: "self"},
		peers:    map[string]proto.NodeInfo{"peer": {ID: "peer"}},
	}
	m := newMeshForwardManager(d)
	var changes int32
	m.statusChanged = func() { changes++ }
	t.Cleanup(m.CloseAll)

	started, err := m.start(d.ctx, "peer", 2222, 0, true)
	if err != nil {
		t.Fatal(err)
	}
	expectStatusChanges(t, changes, 1)
	repeated, err := m.start(d.ctx, "peer", 2222, 0, true)
	if err != nil || repeated.ID != started.ID {
		t.Fatalf("repeat start = %q, %v", repeated.ID, err)
	}
	expectStatusChanges(t, changes, 1)
	fwd := m.forwards[started.ID]
	m.setForwardLink(fwd, "", errors.New("peer unavailable"))
	expectStatusChanges(t, changes, 2)
	m.setForwardLink(fwd, "", errors.New("peer unavailable"))
	expectStatusChanges(t, changes, 2)
	m.setForwardLink(fwd, proto.LinkDirect, nil)
	expectStatusChanges(t, changes, 3)
	m.setForwardLink(fwd, proto.LinkDirect, nil)
	expectStatusChanges(t, changes, 3)
	if err := m.Stop(fwd.id, 0); err != nil {
		t.Fatal(err)
	}
	expectStatusChanges(t, changes, 4)
	m.setForwardLink(fwd, proto.LinkRelay, nil)
	m.CloseAll()
	expectStatusChanges(t, changes, 4)
}

func expectStatusChanges(t *testing.T, got, want int32) {
	t.Helper()
	if got != want {
		t.Fatalf("status publications = %d, want %d", got, want)
	}
}
