package netd

import (
	"bufio"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"

	"github.com/quic-go/quic-go"
)

func TestDaemonSecurity_ZeroTrustRemotePolicyTOFUAndDiscoSilence(t *testing.T) {
	stateDir := filepath.Join(t.TempDir(), "state")

	// 1. Symlink directory attack must be rejected by EnsureSecureDir
	realTarget := filepath.Join(t.TempDir(), "real")
	_ = os.MkdirAll(realTarget, 0700)
	symlinkPath := filepath.Join(t.TempDir(), "symlink-state")
	if err := os.Symlink(realTarget, symlinkPath); err == nil {
		if secErr := EnsureSecureDir(symlinkPath); secErr == nil {
			t.Fatal("SECURITY FAILURE: EnsureSecureDir accepted a symlink directory")
		}
	}

	// 2. HTTPS-only enforcement for non-loopback servers
	if _, err := normalizeServerURL("http://mesh.public-attacker.example:8090"); err == nil {
		t.Fatal("SECURITY FAILURE: normalizeServerURL allowed cleartext http:// for public domain")
	}
	if got, err := normalizeServerURL("http://127.0.0.1:8090/"); err != nil || got != "http://127.0.0.1:8090" {
		t.Fatalf("expected loopback http://127.0.0.1:8090 to be permitted for local dev, got %q err=%v", got, err)
	}
	if got, err := normalizeServerURL("mesh.sshmon.app"); err != nil || got != "https://mesh.sshmon.app" {
		t.Fatalf("expected bare domain to default to https://, got %q err=%v", got, err)
	}

	d, err := NewDaemon(Config{
		StateDir: stateDir,
		UDPPort:  0,
	})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	defer d.Close()

	// 3. Zero-Trust SelfPolicy: forged unsigned WSS policy_updated MUST NOT escalate AllowHostPTY or ActAsConnector!
	if d.GetSelfPolicy().AllowHostPTY || d.GetSelfPolicy().ActAsConnector {
		t.Fatalf("expected default AllowHostPTY=false and ActAsConnector=false")
	}

	d.processSignalEnvelope(proto.SignalEnvelope{
		Type: "policy_updated",
		Node: &proto.NodeInfo{
			ID:               d.SelfNodeID(),
			AllowHostMetrics: false,
			AllowHostPTY:     true, // Forged escalation!
			ActAsConnector:   true, // Forged escalation!
			SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetLANAuto},
		},
	})
	afterForged := d.GetSelfPolicy()
	if afterForged.AllowHostPTY || afterForged.ActAsConnector || afterForged.SubnetPolicy.Mode != proto.SubnetNone {
		t.Fatalf("SECURITY FAILURE: unsigned remote policy_updated escalated privileges: %+v", afterForged)
	}
	if afterForged.AllowHostMetrics {
		t.Fatalf("expected safe non-escalating AllowHostMetrics=false to be applied")
	}

	// Signed by THIS node's own private key -> allowed, and subsequent remote emergency downgrade (true -> false) -> honored!
	signedPol, err := proto.SignNodeSelfPolicy(d.SelfNodeID(), proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		ActAsConnector:   true,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetLANAuto},
	}, time.Now().Unix(), d.privKey)
	if err != nil {
		t.Fatal(err)
	}
	d.processSignalEnvelope(proto.SignalEnvelope{
		Type: "policy_updated",
		Node: &proto.NodeInfo{
			ID:               d.SelfNodeID(),
			AllowHostMetrics: signedPol.AllowHostMetrics,
			AllowHostPTY:     signedPol.AllowHostPTY,
			ActAsConnector:   signedPol.ActAsConnector,
			SubnetPolicy:     signedPol.SubnetPolicy,
			PolicySignedAt:   signedPol.SignedAt,
			PolicySignature:  signedPol.Signature,
		},
	})
	if !d.GetSelfPolicy().AllowHostPTY || !d.GetSelfPolicy().ActAsConnector {
		t.Fatalf("expected validly signed self-policy update to succeed: %+v", d.GetSelfPolicy())
	}

	// Emergency remote kill-switch (unsigned true -> false) MUST be honored!
	d.processSignalEnvelope(proto.SignalEnvelope{
		Type: "policy_updated",
		Node: &proto.NodeInfo{
			ID:               d.SelfNodeID(),
			AllowHostMetrics: true,
			AllowHostPTY:     false,
			ActAsConnector:   false,
			SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
		},
	})
	if d.GetSelfPolicy().AllowHostPTY || d.GetSelfPolicy().ActAsConnector {
		t.Fatalf("expected remote emergency downgrade to disable PTY and Connector: %+v", d.GetSelfPolicy())
	}

	// 4. TOFU Peer Public Key Pinning: detect and block MITM public key replacement!
	legitPub, _, _ := ed25519.GenerateKey(rand.Reader)
	mitmPub, _, _ := ed25519.GenerateKey(rand.Reader)

	d.UpsertPeer(proto.NodeInfo{
		ID:          "peer-office-1",
		OwnerUserID: "u-1",
		Name:        "Office-Server",
		PublicKey:   encodeBase64Std(legitPub),
		Online:      true,
	})
	if _, ok := d.lookupPeerPublicKey("peer-office-1"); !ok {
		t.Fatal("expected initial TOFU pinned peer key lookup to succeed")
	}

	// Simulate compromised server pushing a mutated PublicKey for peer-office-1
	d.UpsertPeer(proto.NodeInfo{
		ID:          "peer-office-1",
		OwnerUserID: "u-1",
		Name:        "Office-Server",
		PublicKey:   encodeBase64Std(mitmPub),
		Online:      true,
	})
	st := d.GetPeerStatus("peer-office-1")
	if !st.KeyConflict {
		t.Fatal("SECURITY FAILURE: expected KeyConflict=true when peer Ed25519 publicKey mutated")
	}
	if _, ok := d.lookupPeerPublicKey("peer-office-1"); ok {
		t.Fatal("SECURITY FAILURE: lookupPeerPublicKey must reject conflicted peer")
	}
	if _, _, err := d.OpenPeerStream(context.Background(), "peer-office-1", proto.StreamOpenRequest{Kind: proto.StreamPingDiag}); !hasPeerDenialReason(err, proto.DenyUnidentified) || !strings.Contains(err.Error(), "公钥指纹") {
		t.Fatalf("expected OpenPeerStream to block conflicted peer, got err=%v", err)
	}

	// Explicit user re-trust clears conflict and pins the new key
	if err := d.TrustPeerKey("peer-office-1"); err != nil {
		t.Fatalf("TrustPeerKey: %v", err)
	}
	if d.GetPeerStatus("peer-office-1").KeyConflict {
		t.Fatal("expected KeyConflict=false after explicit TrustPeerKey")
	}

	// 5. Zero-Leak Disco: unknown sender's UDP Disco PING must be dropped silently without allocating peer state!
	strangerPub, strangerPriv, _ := ed25519.GenerateKey(rand.Reader)
	strangerSock := &MagicSock{
		selfID:  "stranger-rogue-node",
		pubKey:  strangerPub,
		privKey: strangerPriv,
	}
	var nonce [12]byte
	_, _ = rand.Read(nonce[:])
	pingPkt := strangerSock.buildDiscoPacket(discoTypePing, nonce, time.Now().UnixNano())
	d.magicsock.handleDiscoPacket(d.magicsock.udpConn, nil, &net.UDPAddr{IP: net.IPv4(203, 0, 113, 9), Port: 44444}, pingPkt)

	d.magicsock.peerMu.Lock()
	_, allocated := d.magicsock.peers["stranger-rogue-node"]
	d.magicsock.peerMu.Unlock()
	if allocated {
		t.Fatal("SECURITY FAILURE: unknown Disco sender allocated state in MagicSock.peers")
	}
}

func registerFakeManagedPTY(m *ptyhost.Host, id string, ownerPub ed25519.PublicKey, grantID, shareID string) (*ptyhost.Session, *testkit.FakePTYHandle, net.Conn, <-chan struct{}) {
	fake := testkit.NewFakePTYHandle()
	clientConn, serverConn := net.Pipe()
	attachCtx, cancelAttach := context.WithCancel(context.Background())
	sess := m.InjectForTest(ptyhost.InjectSpec{
		ID: id, Owner: ownerPub, GrantID: grantID, ShareID: shareID,
		Handle: fake, RingCap: 4096, Stream: serverConn, OnCancel: cancelAttach,
	})
	return sess, fake, clientConn, attachCtx.Done()
}

func TestAllowHostPTYKillSwitchClosesPersistentPTY(t *testing.T) {
	stateDir := filepath.Join(t.TempDir(), "state")
	d, err := NewDaemon(Config{StateDir: stateDir, UDPPort: 0})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	defer d.Close()

	if err := d.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}); err != nil {
		t.Fatalf("enable AllowHostPTY: %v", err)
	}

	callerPub, _, _ := ed25519.GenerateKey(rand.Reader)
	_, fakeLocal, clientLocal, cancelledLocal := registerFakeManagedPTY(d.ptyManager, "pty-kill-local", callerPub, "", "")
	defer clientLocal.Close()

	var nonPersistentCancelled atomic.Bool
	regID, err := d.registerInboundPeerStream(callerPub, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY}, func(denial proto.PeerDenial) {
		nonPersistentCancelled.Store(denial.DenyReason == proto.DenyNotPermitted)
	})
	if err != nil {
		t.Fatal(err)
	}
	defer d.unregisterInboundPeerStream(regID)

	if d.ptyManager.ActiveCount() != 1 {
		t.Fatalf("expected 1 active persistent PTY before kill-switch, got %d", d.ptyManager.ActiveCount())
	}

	// 1. Local SetSelfPolicyLocal kill-switch (AllowHostPTY: true -> false) must close persistent PTY immediately without deadlocking.
	done := make(chan error, 1)
	go func() {
		done <- d.SetSelfPolicyLocal(proto.NodeSelfPolicy{
			AllowHostMetrics: true,
			AllowHostPTY:     false,
			SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
		})
	}()
	select {
	case serr := <-done:
		if serr != nil {
			t.Fatalf("disable AllowHostPTY: %v", serr)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("SetSelfPolicyLocal deadlocked while closing active persistent PTY")
	}

	if d.ptyManager.ActiveCount() != 0 {
		t.Fatalf("SECURITY FAILURE: persistent PTY survived AllowHostPTY=false, activeCount=%d", d.ptyManager.ActiveCount())
	}
	select {
	case <-fakeLocal.WaitDone:
	case <-time.After(time.Second):
		t.Fatal("SECURITY FAILURE: underlying PTY process was not terminated on AllowHostPTY=false")
	}
	select {
	case <-cancelledLocal:
	case <-time.After(time.Second):
		t.Fatal("expected active PTY attachment context to be cancelled immediately")
	}
	if !nonPersistentCancelled.Load() {
		t.Fatal("SECURITY FAILURE: non-persistent host PTY stream was not cancelled on AllowHostPTY=false")
	}
	_ = clientLocal.SetReadDeadline(time.Now().Add(time.Second))
	var one [1]byte
	if _, rerr := clientLocal.Read(one[:]); rerr == nil {
		t.Fatal("expected attached PTY client stream to close when AllowHostPTY was disabled")
	}

	// 2. Remote unsigned emergency WSS policy_updated kill-switch must also close active persistent PTY sessions.
	if err := d.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}); err != nil {
		t.Fatalf("re-enable AllowHostPTY: %v", err)
	}
	_, fakeRemote, clientRemote, cancelledRemote := registerFakeManagedPTY(d.ptyManager, "pty-kill-remote", callerPub, "grant-r", "share-r")
	defer clientRemote.Close()

	d.processSignalEnvelope(proto.SignalEnvelope{
		Type: "policy_updated",
		Node: &proto.NodeInfo{
			ID:               d.SelfNodeID(),
			AllowHostMetrics: true,
			AllowHostPTY:     false,
			SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
		},
	})
	if d.GetSelfPolicy().AllowHostPTY {
		t.Fatal("expected AllowHostPTY=false after remote emergency kill-switch")
	}
	if d.ptyManager.ActiveCount() != 0 {
		t.Fatalf("SECURITY FAILURE: persistent PTY survived remote policy_updated kill-switch, activeCount=%d", d.ptyManager.ActiveCount())
	}
	select {
	case <-fakeRemote.WaitDone:
	case <-time.After(time.Second):
		t.Fatal("expected remote kill-switch to terminate underlying PTY")
	}
	select {
	case <-cancelledRemote:
	case <-time.After(time.Second):
		t.Fatal("expected remote kill-switch to cancel attached PTY stream")
	}
}

func TestPersistentRevocationStoreSurvivesRestartAndRejectsExpiredTickets(t *testing.T) {
	stateDir := filepath.Join(t.TempDir(), "state")
	srvPub, srvPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	callerPub, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	callerPubB64 := encodeBase64Std(callerPub)

	d1, err := NewDaemon(Config{StateDir: stateDir, UDPPort: 0})
	if err != nil {
		t.Fatalf("NewDaemon d1: %v", err)
	}
	targetNodeID := d1.SelfNodeID()
	d1.SetServerPublicKey(srvPub)

	// Revoke one grant and one share code, then close daemon to simulate process restart.
	revokeNow := time.Now()
	d1.RevokeGrantOrShare("grant-revoked-persist", "")
	d1.RevokeGrantOrShare("", "share-revoked-persist")

	revPath := filepath.Join(stateDir, revocationsFile)
	st, err := os.Stat(revPath)
	if err != nil {
		t.Fatalf("expected revocations.json to be written: %v", err)
	}
	if runtime.GOOS != "windows" && st.Mode().Perm() != 0600 {
		t.Fatalf("SECURITY FAILURE: expected revocations.json perm 0600, got %04o", st.Mode().Perm())
	}
	initRaw, err := os.ReadFile(revPath)
	if err != nil {
		t.Fatalf("read initial revocations.json: %v", err)
	}
	var initStored persistedRevocations
	if err := json.Unmarshal(initRaw, &initStored); err != nil {
		t.Fatalf("unmarshal initial revocations.json: %v", err)
	}
	wantHorizon := proto.RevocationExpiryUnix(revokeNow, nil)
	if gotExp := initStored.Grants["grant-revoked-persist"].ExpiresAt; gotExp < wantHorizon-5 || gotExp > wantHorizon+5 {
		t.Fatalf("expected bounded default expiry ~%d (25h), got %d", wantHorizon, gotExp)
	}
	if gotExp := initStored.Shares["share-revoked-persist"].ExpiresAt; gotExp < wantHorizon-5 || gotExp > wantHorizon+5 {
		t.Fatalf("expected bounded default share expiry ~%d (25h), got %d", wantHorizon, gotExp)
	}
	_ = d1.Close()

	// Restart a fresh Daemon against the same stateDir (completely offline, no server connection).
	d2, err := NewDaemon(Config{StateDir: stateDir, UDPPort: 0})
	if err != nil {
		t.Fatalf("NewDaemon d2: %v", err)
	}
	defer d2.Close()
	d2.SetServerPublicKey(srvPub)

	signTicket := func(grantID, shareID string, expUnix int64) string {
		tok, serr := proto.SignGrantTicket(proto.GrantTicketPayload{
			GrantID:          grantID,
			ShareCodeID:      shareID,
			TargetNodeID:     targetNodeID,
			OwnerUserID:      "owner-1",
			GranteeUserID:    "grantee-1",
			AllowedPubKeys:   []string{callerPubB64},
			AllowHostMetrics: true,
			IssuedAt:         time.Now().Add(-time.Minute).Unix(),
			ExpiresAt:        expUnix,
		}, srvPriv)
		if serr != nil {
			t.Fatalf("SignGrantTicket: %v", serr)
		}
		return tok
	}

	futureExp := time.Now().Add(time.Hour).Unix()

	// 1. Revoked grant MUST remain rejected offline after restart.
	if _, _, aerr := d2.authorizeInboundStream(callerPub, proto.StreamOpenRequest{
		Kind:        proto.StreamPeerMetrics,
		GrantTicket: signTicket("grant-revoked-persist", "share-other", futureExp),
	}, nil); !hasPeerDenialReason(aerr, proto.DenyRevoked) {
		t.Fatalf("SECURITY FAILURE: revoked grant accepted after restart, err=%v", aerr)
	}

	// 2. Revoked share MUST remain rejected offline after restart.
	if _, _, aerr := d2.authorizeInboundStream(callerPub, proto.StreamOpenRequest{
		Kind:        proto.StreamPeerMetrics,
		GrantTicket: signTicket("grant-other", "share-revoked-persist", futureExp),
	}, nil); !hasPeerDenialReason(aerr, proto.DenyRevoked) {
		t.Fatalf("SECURITY FAILURE: revoked share accepted after restart, err=%v", aerr)
	}

	// 3. Expired ticket MUST be rejected offline.
	if _, _, aerr := d2.authorizeInboundStream(callerPub, proto.StreamOpenRequest{
		Kind:        proto.StreamPeerMetrics,
		GrantTicket: signTicket("grant-ok", "share-ok", time.Now().Add(-10*time.Second).Unix()),
	}, nil); !hasPeerDenialReason(aerr, proto.DenyExpired) {
		t.Fatalf("SECURITY FAILURE: expired grant ticket accepted offline, err=%v", aerr)
	}

	// 4. Eternal ticket with ExpiresAt <= 0 MUST be rejected offline.
	if _, _, aerr := d2.authorizeInboundStream(callerPub, proto.StreamOpenRequest{
		Kind:        proto.StreamPeerMetrics,
		GrantTicket: signTicket("grant-ok", "share-ok", 0),
	}, nil); !hasPeerDenialReason(aerr, proto.DenyUnidentified) {
		t.Fatalf("SECURITY FAILURE: ExpiresAt=0 grant ticket accepted offline, err=%v", aerr)
	}

	// 5. Unrevoked finite ticket MUST succeed.
	_, reg, aerr := d2.authorizeInboundStream(callerPub, proto.StreamOpenRequest{
		Kind:        proto.StreamPeerMetrics,
		GrantTicket: signTicket("grant-fresh-ok", "share-fresh-ok", futureExp),
	}, nil)
	if aerr != nil {
		t.Fatalf("expected valid unrevoked ticket to succeed after restart, got %v", aerr)
	}
	d2.unregisterGrantStream(reg.id)

	// 6. peers_snapshot reconciles revoked grant/share IDs, kills matching active PTY, refines legacy ExpiresAt=0,
	// and prunes legacy ExpiresAt=0 when server confirms expiry horizon has elapsed.
	d2.revokeGrantOrShareWithExpiry("grant-legacy-unknown", "", 0)
	d2.revokeGrantOrShareWithExpiry("grant-legacy-expired", "", 0)
	_, fakePTY, clientPTY, _ := registerFakeManagedPTY(d2.ptyManager, "pty-snap-rev", callerPub, "grant-snap-rev", "share-other")
	defer clientPTY.Close()
	snapExp := time.Now().Add(25 * time.Hour).Unix()
	d2.processSignalEnvelope(proto.SignalEnvelope{
		Type: "peers_snapshot",
		RevokedGrants: []proto.RevocationRecord{
			{ID: "grant-legacy-unknown", ExpiresAt: snapExp},
			{ID: "grant-legacy-expired", ExpiresAt: time.Now().Add(-60 * time.Second).Unix()},
			{ID: "grant-snap-rev", ExpiresAt: snapExp},
		},
		RevokedShares: []proto.RevocationRecord{
			{ID: "share-snap-rev", ExpiresAt: snapExp},
		},
	})
	if d2.ptyManager.ActiveCount() != 0 {
		t.Fatalf("expected peers_snapshot revocation to close matching PTY session, active=%d", d2.ptyManager.ActiveCount())
	}
	select {
	case <-fakePTY.WaitDone:
	case <-time.After(time.Second):
		t.Fatal("expected peers_snapshot revocation to terminate fakePTY")
	}
	raw, err := os.ReadFile(revPath)
	if err != nil {
		t.Fatalf("read revocations.json after snapshot: %v", err)
	}
	var stored persistedRevocations
	if err := json.Unmarshal(raw, &stored); err != nil {
		t.Fatalf("unmarshal revocations.json: %v", err)
	}
	if stored.Grants["grant-legacy-unknown"].ExpiresAt != snapExp {
		t.Fatalf("expected peers_snapshot to refine legacy ExpiresAt=0 to %d, got %+v", snapExp, stored.Grants["grant-legacy-unknown"])
	}
	if _, stillThere := stored.Grants["grant-legacy-expired"]; stillThere {
		t.Fatalf("expected already-expired authoritative record to prune legacy ExpiresAt=0 entry")
	}
	if _, ok := stored.Grants["grant-snap-rev"]; !ok {
		t.Fatalf("expected grant-snap-rev persisted in revocations.json: %+v", stored.Grants)
	}
	if _, ok := stored.Shares["share-snap-rev"]; !ok {
		t.Fatalf("expected share-snap-rev persisted in revocations.json: %+v", stored.Shares)
	}

	// 7. Expired entries are pruned on load, while unknown and future entries remain.
	pruneDir := filepath.Join(t.TempDir(), "prune")
	now := time.Now()
	if err := saveRevocations(pruneDir, persistedRevocations{
		Version: revocationsSchemaVersion,
		Grants: map[string]persistedRevocationEntry{
			"g-expired": {RevokedAt: now.Add(-2 * time.Hour).Unix(), ExpiresAt: now.Add(-10 * time.Second).Unix()},
			"g-future":  {RevokedAt: now.Unix(), ExpiresAt: now.Add(time.Hour).Unix()},
			"g-unknown": {RevokedAt: now.Unix(), ExpiresAt: 0},
		},
		Shares: map[string]persistedRevocationEntry{
			"s-expired": {RevokedAt: now.Add(-2 * time.Hour).Unix(), ExpiresAt: now.Add(-1 * time.Second).Unix()},
		},
	}); err != nil {
		t.Fatalf("saveRevocations: %v", err)
	}
	loadedGrants, loadedShares := loadRevocations(pruneDir, now)
	if _, exists := loadedGrants["g-expired"]; exists {
		t.Fatal("expected expired grant revocation to be pruned on load")
	}
	if _, exists := loadedShares["s-expired"]; exists {
		t.Fatal("expected expired share revocation to be pruned on load")
	}
	if _, exists := loadedGrants["g-future"]; !exists {
		t.Fatal("expected future grant revocation to be retained")
	}
	if _, exists := loadedGrants["g-unknown"]; !exists {
		t.Fatal("expected unknown-expiry grant revocation to be retained")
	}

	// 8. Unknown-expiry revocations are bounded cleanly by maxPersistedRevokedEntries (oldest evicted first).
	bounded := make(map[string]persistedRevocationEntry, maxPersistedRevokedEntries+10)
	for i := 0; i < maxPersistedRevokedEntries+10; i++ {
		bounded[fmt.Sprintf("g-%05d", i)] = persistedRevocationEntry{
			RevokedAt: int64(1000 + i),
			ExpiresAt: 0,
		}
	}
	if !pruneRevocationMapLocked(bounded, now.Unix(), maxPersistedRevokedEntries) {
		t.Fatal("expected pruneRevocationMapLocked to report eviction")
	}
	if len(bounded) != maxPersistedRevokedEntries {
		t.Fatalf("expected bounded size %d, got %d", maxPersistedRevokedEntries, len(bounded))
	}
	if _, exists := bounded["g-00000"]; exists {
		t.Fatal("expected oldest entry g-00000 to be evicted")
	}
	if _, exists := bounded[fmt.Sprintf("g-%05d", maxPersistedRevokedEntries+9)]; !exists {
		t.Fatal("expected newest entry to be retained")
	}

	// 9. In-memory daemon with empty StateDir handles revocations cleanly without error or panic.
	memDaemon := &Daemon{}
	memDaemon.RevokeGrantOrShare("g-mem", "s-mem")
	memDaemon.ReconcileRevocations([]proto.RevocationRecord{{ID: "g-mem-2", ExpiresAt: futureExp}}, nil)
	if _, ok := memDaemon.revokedGrants["g-mem"]; !ok {
		t.Fatal("expected in-memory revocation recorded")
	}
	if _, ok := memDaemon.revokedGrants["g-mem-2"]; !ok {
		t.Fatal("expected in-memory reconciled revocation recorded")
	}
}

func TestDirectoryRefreshReconcilesRevocationsAndDetectsExpiringTicket(t *testing.T) {
	_, srvPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC()
	expiringTicket, err := proto.SignGrantTicket(proto.GrantTicketPayload{
		GrantID:      "g-expiring",
		TargetNodeID: "peer-shared",
		IssuedAt:     now.Add(-11 * time.Hour).Unix(),
		ExpiresAt:    now.Add(30 * time.Minute).Unix(),
	}, srvPriv)
	if err != nil {
		t.Fatal(err)
	}
	freshTicket, err := proto.SignGrantTicket(proto.GrantTicketPayload{
		GrantID:      "g-expiring",
		TargetNodeID: "peer-shared",
		IssuedAt:     now.Unix(),
		ExpiresAt:    now.Add(proto.DefaultGrantTicketTTL).Unix(),
	}, srvPriv)
	if err != nil {
		t.Fatal(err)
	}

	var selfID string
	revAt := now.Add(-5 * time.Minute)
	upstream := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/v1/nodes":
			peerPub, _, _ := ed25519.GenerateKey(rand.Reader)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"nodes": []proto.NodeInfo{{
					ID:             "peer-shared",
					OwnerUserID:    "other",
					Name:           "Shared-Mac",
					PublicKey:      encodeBase64Std(peerPub),
					Online:         true,
					IsSharedWithMe: true,
					GrantID:        "g-expiring",
					GrantTicket:    freshTicket,
				}},
			})
		case "/api/v1/shares":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"created": []proto.ShareCodeInfo{{
					ID:        "share-http-rev",
					NodeID:    selfID,
					RevokedAt: &revAt,
				}},
				"grantsGiven": []proto.ShareGrantInfo{{
					ID:        "grant-http-rev",
					NodeID:    selfID,
					RevokedAt: &revAt,
				}},
				"grantsReceived": []proto.ShareGrantInfo{},
			})
		default:
			http.NotFound(w, r)
		}
	})

	d := newHandlerOnlyTestDaemon(t, upstream)
	selfID = d.SelfNodeID()
	d.stateMu.Lock()
	d.session = &persistedSession{
		LoggedIn:    true,
		ServerURL:   "https://mesh.example.test",
		AccessToken: "tok",
		ExpiresAt:   now.Add(time.Hour).Unix(),
	}
	d.peers["peer-shared"] = proto.NodeInfo{
		ID:             "peer-shared",
		IsSharedWithMe: true,
		GrantID:        "g-expiring",
		GrantTicket:    expiringTicket,
	}
	d.stateMu.Unlock()

	if !d.hasSharedPeerTicketNeedingRefresh(now, proto.GrantTicketRefreshLeadTime) {
		t.Fatal("expected expiring shared peer ticket to trigger proactive refresh")
	}
	if err := d.refreshDirectoryFromServer(context.Background()); err != nil {
		t.Fatalf("refreshDirectoryFromServer: %v", err)
	}
	if d.hasSharedPeerTicketNeedingRefresh(now, proto.GrantTicketRefreshLeadTime) {
		t.Fatal("expected refreshed 12h ticket not to require immediate refresh")
	}
	d.aclMu.Lock()
	_, gotGrant := d.revokedGrants["grant-http-rev"]
	_, gotShare := d.revokedShares["share-http-rev"]
	d.aclMu.Unlock()
	if !gotGrant || !gotShare {
		t.Fatalf("expected HTTP directory refresh to reconcile revocations, got grant=%v share=%v", gotGrant, gotShare)
	}
}

type recordingCancelQUICStream struct {
	quic.Stream
	net.Conn
	mu         sync.Mutex
	readCodes  []quic.StreamErrorCode
	writeCodes []quic.StreamErrorCode
}

func (s *recordingCancelQUICStream) Read(p []byte) (int, error)    { return s.Conn.Read(p) }
func (s *recordingCancelQUICStream) Write(p []byte) (int, error)   { return s.Conn.Write(p) }
func (s *recordingCancelQUICStream) Close() error                  { return s.Conn.Close() }
func (s *recordingCancelQUICStream) SetDeadline(t time.Time) error { return s.Conn.SetDeadline(t) }
func (s *recordingCancelQUICStream) SetReadDeadline(t time.Time) error {
	return s.Conn.SetReadDeadline(t)
}
func (s *recordingCancelQUICStream) SetWriteDeadline(t time.Time) error {
	return s.Conn.SetWriteDeadline(t)
}
func (s *recordingCancelQUICStream) CancelRead(code quic.StreamErrorCode) {
	s.mu.Lock()
	s.readCodes = append(s.readCodes, code)
	s.mu.Unlock()
	_ = s.Conn.Close()
}
func (s *recordingCancelQUICStream) CancelWrite(code quic.StreamErrorCode) {
	s.mu.Lock()
	s.writeCodes = append(s.writeCodes, code)
	s.mu.Unlock()
	_ = s.Conn.Close()
}

func TestSingleGrantRevokeDoesNotBlacklistMultiUseShare(t *testing.T) {
	stateDir := filepath.Join(t.TempDir(), "state")
	srvPub, srvPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	bobPub, _, _ := ed25519.GenerateKey(rand.Reader)
	carolPub, _, _ := ed25519.GenerateKey(rand.Reader)

	d, err := NewDaemon(Config{StateDir: stateDir, UDPPort: 0})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	defer d.Close()
	d.SetServerPublicKey(srvPub)

	now := time.Now()
	exp := now.Add(time.Hour).Unix()
	sign := func(grantID, shareID string, pub ed25519.PublicKey) string {
		tok, serr := proto.SignGrantTicket(proto.GrantTicketPayload{
			GrantID:          grantID,
			ShareCodeID:      shareID,
			TargetNodeID:     d.SelfNodeID(),
			OwnerUserID:      "owner-1",
			GranteeUserID:    "grantee-" + grantID,
			AllowedPubKeys:   []string{encodeBase64Std(pub)},
			AllowHostMetrics: true,
			IssuedAt:         now.Unix(),
			ExpiresAt:        exp,
		}, srvPriv)
		if serr != nil {
			t.Fatal(serr)
		}
		return tok
	}

	// Single-grant revoke carries ShareID metadata with ShareRevoked=false -> MUST NOT blacklist multi-use ShareID.
	d.processSignalEnvelope(proto.SignalEnvelope{
		Type:         "grant_revoked",
		GrantID:      "grant-bob",
		ShareID:      "share-multi",
		ShareRevoked: false,
	})

	if _, _, aerr := d.authorizeInboundStream(bobPub, proto.StreamOpenRequest{
		Kind:        proto.StreamPeerMetrics,
		GrantTicket: sign("grant-bob", "share-multi", bobPub),
	}, nil); !hasPeerDenialReason(aerr, proto.DenyRevoked) {
		t.Fatalf("expected grant-bob to be revoked, got err=%v", aerr)
	}

	_, carolReg, aerr := d.authorizeInboundStream(carolPub, proto.StreamOpenRequest{
		Kind:        proto.StreamPeerMetrics,
		GrantTicket: sign("grant-carol", "share-multi", carolPub),
	}, nil)
	if aerr != nil {
		t.Fatalf("SECURITY/AVAILABILITY FAILURE: single-grant revoke blacklisted co-grantee share-multi: %v", aerr)
	}
	d.unregisterGrantStream(carolReg.id)

	d.aclMu.Lock()
	bobEntry, hasBob := d.revokedGrants["grant-bob"]
	_, hasShare := d.revokedShares["share-multi"]
	d.aclMu.Unlock()
	if !hasBob || bobEntry.ExpiresAt <= now.Unix() {
		t.Fatalf("expected grant-bob stored with finite future expiry, got ok=%v entry=%+v", hasBob, bobEntry)
	}
	if hasShare {
		t.Fatal("expected share-multi NOT to be added to revokedShares on single-grant revoke")
	}

	// Cascade share revoke (ShareRevoked=true) MUST blacklist both grant and share with finite expiry.
	d.processSignalEnvelope(proto.SignalEnvelope{
		Type:             "grant_revoked",
		GrantID:          "grant-carol",
		ShareID:          "share-multi",
		ShareRevoked:     true,
		RevokedExpiresAt: now.Add(4 * time.Hour).Unix(),
	})
	if _, _, aerr := d.authorizeInboundStream(carolPub, proto.StreamOpenRequest{
		Kind:        proto.StreamPeerMetrics,
		GrantTicket: sign("grant-other", "share-multi", carolPub),
	}, nil); !hasPeerDenialReason(aerr, proto.DenyRevoked) {
		t.Fatalf("expected share-multi revoked after ShareRevoked=true, got err=%v", aerr)
	}

	// Legacy 0-grant share revoke (GrantID=="", ShareRevoked omitted) MUST still revoke ShareID.
	d.processSignalEnvelope(proto.SignalEnvelope{
		Type:    "grant_revoked",
		ShareID: "share-zero-grants",
	})
	d.aclMu.Lock()
	zgEntry, hasZG := d.revokedShares["share-zero-grants"]
	d.aclMu.Unlock()
	if !hasZG || zgEntry.ExpiresAt <= now.Unix() {
		t.Fatalf("expected share-zero-grants revoked with bounded expiry, got ok=%v entry=%+v", hasZG, zgEntry)
	}
}

func TestResumableSFTPCancelDoesNotKillOtherSessions(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	d.resumableManager = newResumableSessionManager()
	defer d.resumableManager.CloseAll()

	if err := d.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
	}); err != nil {
		t.Fatalf("enable AllowHostPTY: %v", err)
	}

	ownerPub, _, _ := ed25519.GenerateKey(rand.Reader)
	granteePub, _, _ := ed25519.GenerateKey(rand.Reader)

	otherClient, otherServer := net.Pipe()
	defer otherClient.Close()
	defer otherServer.Close()
	otherSess, err := d.resumableManager.registerNew("sftp-owner-live", proto.StreamPeerSFTP, 0, ownerPub, "", "", otherClient, nil)
	if err != nil {
		t.Fatalf("registerNew owner sftp: %v", err)
	}
	_ = otherSess

	clientPipe, serverPipe := net.Pipe()
	defer clientPipe.Close()
	go func() {
		var buf [512]byte
		_, _ = clientPipe.Read(buf[:])
	}()
	recStream := &recordingCancelQUICStream{Conn: serverPipe}
	bs := newInboundPeerStream(recStream, proto.StreamPeerSFTP, proto.LinkDirect)

	cancelledCtx, cancel := context.WithCancel(context.Background())
	cancel()

	d.serveInboundSFTP(cancelledCtx, bs, granteePub, proto.StreamOpenRequest{
		Kind:      proto.StreamPeerSFTP,
		SessionID: "sftp-grantee-cancelled",
		Resumable: true,
	}, &proto.GrantTicketPayload{GrantID: "g-revoked", ShareCodeID: "s-1"}, proto.LinkDirect)

	if got := d.resumableManager.ActiveCount(); got != 1 {
		t.Fatalf("expected owner's unrelated resumable SFTP session to stay alive (active=1), got %d", got)
	}
	found, lerr := d.resumableManager.lookupExisting("sftp-owner-live", proto.StreamPeerSFTP, ownerPub)
	if lerr != nil || found == nil {
		t.Fatalf("expected sftp-owner-live intact after sibling session cancellation, found=%v err=%v", found, lerr)
	}
}

func TestPruneRevocationMapPreservesActiveFiniteOverUnknownAndDeterministicLoad(t *testing.T) {
	now := time.Unix(1750000000, 0)
	nowUnix := now.Unix()
	m := make(map[string]persistedRevocationEntry)
	// 8 active finite entries with old RevokedAt timestamps.
	for i := 0; i < 8; i++ {
		m[fmt.Sprintf("finite-%02d", i)] = persistedRevocationEntry{
			RevokedAt: int64(100 + i),
			ExpiresAt: nowUnix + int64((i+1)*600),
		}
	}
	// 6 unknown-expiry entries with forward-skewed future RevokedAt timestamps.
	for i := 0; i < 6; i++ {
		m[fmt.Sprintf("unknown-%02d", i)] = persistedRevocationEntry{
			RevokedAt: nowUnix + 900000 + int64(i),
			ExpiresAt: 0,
		}
	}

	if !pruneRevocationMapLocked(m, nowUnix, 10) {
		t.Fatal("expected pruneRevocationMapLocked to evict 4 entries")
	}
	if len(m) != 10 {
		t.Fatalf("expected 10 entries remaining, got %d", len(m))
	}
	for i := 0; i < 8; i++ {
		id := fmt.Sprintf("finite-%02d", i)
		if _, ok := m[id]; !ok {
			t.Fatalf("SECURITY FAILURE: active finite revocation %s evicted ahead of ExpiresAt=0 entries", id)
		}
	}
	for i := 0; i < 4; i++ {
		id := fmt.Sprintf("unknown-%02d", i)
		if _, ok := m[id]; ok {
			t.Fatalf("expected older unknown entry %s to be evicted first", id)
		}
	}

	// When active finite count alone exceeds maxEntries, earliest-expiring entries drop first.
	finiteOnly := make(map[string]persistedRevocationEntry)
	for i := 0; i < 12; i++ {
		finiteOnly[fmt.Sprintf("f-%02d", i)] = persistedRevocationEntry{
			RevokedAt: nowUnix - int64(i), // reverse order vs ExpiresAt
			ExpiresAt: nowUnix + int64((i+1)*300),
		}
	}
	if !pruneRevocationMapLocked(finiteOnly, nowUnix, 10) {
		t.Fatal("expected earliest finite entries evicted above cap")
	}
	if _, ok := finiteOnly["f-00"]; ok {
		t.Fatal("expected earliest-expiring f-00 evicted")
	}
	if _, ok := finiteOnly["f-01"]; ok {
		t.Fatal("expected second earliest-expiring f-01 evicted")
	}
	if _, ok := finiteOnly["f-11"]; !ok {
		t.Fatal("expected longest-lived f-11 retained")
	}

	// Deterministic whitespace duplicate merging + corrupt JSON resilience in loadRevocations.
	dir := t.TempDir()
	rawDup := fmt.Sprintf(`{"version":1,"grants":{"dup":{"revokedAt":200,"expiresAt":0}," dup ":{"revokedAt":150,"expiresAt":%d}},"shares":{}}`, nowUnix+3600)
	if err := WriteSecureFile(filepath.Join(dir, revocationsFile), []byte(rawDup)); err != nil {
		t.Fatal(err)
	}
	lg, _ := loadRevocations(dir, now)
	if got := lg["dup"]; got.RevokedAt != 150 || got.ExpiresAt != nowUnix+3600 {
		t.Fatalf("expected deterministic merge {RevokedAt:150, ExpiresAt:%d}, got %+v", nowUnix+3600, got)
	}

	corruptDir := t.TempDir()
	if err := WriteSecureFile(filepath.Join(corruptDir, revocationsFile), []byte("{not-json")); err != nil {
		t.Fatal(err)
	}
	cg, cs := loadRevocations(corruptDir, now)
	if len(cg) != 0 || len(cs) != 0 {
		t.Fatalf("expected empty maps on corrupt revocations.json, got %d/%d", len(cg), len(cs))
	}
}

func TestOpenRawPeerStreamTicketRefreshSingleflightCooldownAndRemoval(t *testing.T) {
	_, srvPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	peerPub, _, _ := ed25519.GenerateKey(rand.Reader)
	peerPubB64 := encodeBase64Std(peerPub)
	now := time.Now().UTC()

	// Unextendable short grant (30m left, inside 2h refresh lead window).
	shortTicket, err := proto.SignGrantTicket(proto.GrantTicketPayload{
		GrantID:      "g-short",
		TargetNodeID: "peer-short",
		IssuedAt:     now.Add(-time.Hour).Unix(),
		ExpiresAt:    now.Add(30 * time.Minute).Unix(),
	}, srvPriv)
	if err != nil {
		t.Fatal(err)
	}

	var nodesHits atomic.Int32
	var removePeer atomic.Bool
	releaseReq := make(chan struct{})
	firstReqStarted := make(chan struct{}, 1)

	upstream := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/v1/nodes":
			hit := nodesHits.Add(1)
			if hit == 1 {
				select {
				case firstReqStarted <- struct{}{}:
				default:
				}
				<-releaseReq
			}
			nodes := []proto.NodeInfo{}
			if !removePeer.Load() {
				nodes = append(nodes, proto.NodeInfo{
					ID:             "peer-short",
					OwnerUserID:    "owner-x",
					Name:           "Short-Shared",
					PublicKey:      peerPubB64,
					Online:         true,
					IsSharedWithMe: true,
					GrantID:        "g-short",
					GrantTicket:    shortTicket,
				})
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"nodes": nodes})
		case "/api/v1/shares":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"created":        []proto.ShareCodeInfo{},
				"grantsGiven":    []proto.ShareGrantInfo{},
				"grantsReceived": []proto.ShareGrantInfo{},
			})
		default:
			http.NotFound(w, r)
		}
	})

	d := newHandlerOnlyTestDaemon(t, upstream)
	d.signalConnected.Store(true)
	d.stateMu.Lock()
	d.session = &persistedSession{
		LoggedIn:    true,
		ServerURL:   "https://mesh.example.test",
		AccessToken: "tok",
		ExpiresAt:   now.Add(time.Hour).Unix(),
	}
	d.peers["peer-short"] = proto.NodeInfo{
		ID:             "peer-short",
		OwnerUserID:    "owner-x",
		PublicKey:      peerPubB64,
		Online:         true,
		IsSharedWithMe: true,
		GrantID:        "g-short",
		GrantTicket:    shortTicket,
	}
	d.stateMu.Unlock()

	// 1. Singleflight: 6 concurrent refreshSharedPeerTicket calls coalesce into exactly 1 upstream request.
	const workers = 6
	var wg sync.WaitGroup
	wg.Add(workers)
	for i := 0; i < workers; i++ {
		go func() {
			defer wg.Done()
			_, exists, rerr := d.refreshSharedPeerTicket(context.Background(), "peer-short")
			if rerr != nil || !exists {
				t.Errorf("expected singleflight refresh ok & exists, got exists=%v err=%v", exists, rerr)
			}
		}()
	}
	<-firstReqStarted
	time.Sleep(30 * time.Millisecond)
	close(releaseReq)
	wg.Wait()
	if got := nodesHits.Load(); got != 1 {
		t.Fatalf("expected singleflight to issue exactly 1 /api/v1/nodes call, got %d", got)
	}

	// 2. Cooldown: subsequent immediate call on the same unextendable ticket MUST NOT hit upstream again.
	if _, _, rerr := d.refreshSharedPeerTicket(context.Background(), "peer-short"); rerr != errTicketRefreshCooldown {
		t.Fatalf("expected errTicketRefreshCooldown on unextendable ticket, got %v", rerr)
	}
	if got := nodesHits.Load(); got != 1 {
		t.Fatalf("expected cooldown to avoid upstream refresh, got %d hits", got)
	}

	// 3. Removal: once cooldown clears and upstream drops peer-short, openRawPeerStream MUST fail closed without dialing stale ticket.
	d.ticketRefreshMu.Lock()
	delete(d.ticketRefreshNextAt, "peer-short")
	d.ticketRefreshMu.Unlock()
	removePeer.Store(true)
	stream, resp, oerr := d.openRawPeerStream(context.Background(), "peer-short", proto.StreamOpenRequest{Kind: proto.StreamPeerMetrics})
	if stream != nil || resp.OK || oerr == nil {
		t.Fatalf("expected fail-closed when the peer is removed during refresh, got response=%+v err=%v", resp, oerr)
	}
	if denial, ok := peerStreamDenial(oerr); ok {
		t.Fatalf("directory absence without matching grant records produced an unsupported denial %+v", denial)
	}
}

func TestManagedPTYCleanCloseVsStructuredRevocation(t *testing.T) {
	m := ptyhost.NewHost()
	ownerPub, _, _ := ed25519.GenerateKey(rand.Reader)
	clean, cleanPeer := net.Pipe()
	defer clean.Close()
	cleanRec := &recordingCancelQUICStream{Conn: cleanPeer}
	cleanSess := m.InjectForTest(ptyhost.InjectSpec{
		ID: "clean-close", Owner: ownerPub, Handle: testkit.NewFakePTYHandle(), RingCap: 1024,
		Stream: NewBufferedStream(cleanRec),
	})
	m.CloseSessionClean("clean-close", cleanSess)
	assertStreamCancelCodes(t, cleanRec, []quic.StreamErrorCode{0}, nil)

	client, remote := net.Pipe()
	defer client.Close()
	recorder := &recordingCancelQUICStream{Conn: remote}
	wire := newInboundPeerStream(recorder, proto.StreamPeerPTY, proto.LinkDirect)
	handle := testkit.NewFakePTYHandle()
	m.InjectForTest(ptyhost.InjectSpec{
		ID: "forced-revoke", GrantID: "share-grant", Owner: ownerPub,
		Handle: handle, RingCap: 1024, Stream: wire,
	})
	revokedAt := time.Now().UTC().Truncate(time.Second)
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = wire.respond(proto.StreamOpenResponse{OK: true})
		wire.deny(proto.PeerDenial{DenyReason: proto.DenyRevoked, DenyDetail: proto.DenyDetail{RevokedAt: &revokedAt}})
		m.RevokeByGrantOrShare("share-grant", "")
	}()
	_ = client.SetReadDeadline(time.Now().Add(time.Second))
	reader := bufio.NewReader(client)
	var open proto.StreamOpenResponse
	if err := frame.ReadJSONLine(reader, frame.MaxHeaderLine, &open); err != nil || !open.OK {
		t.Fatalf("open managed PTY: response=%+v err=%v", open, err)
	}
	kind, payload, err := frame.Read(reader)
	var control proto.PTYDenialControl
	if err != nil || kind != proto.PTYFrameControl || json.Unmarshal(payload, &control) != nil ||
		control.Type != proto.PTYControlTypeDenied || control.DenyReason != proto.DenyRevoked ||
		control.RevokedAt == nil || !control.RevokedAt.Equal(revokedAt) {
		t.Fatalf("want revoked PTY control at %v, got type=%d payload=%s err=%v", revokedAt, kind, payload, err)
	}
	if _, _, err := frame.Read(reader); !errors.Is(err, io.EOF) {
		t.Fatalf("read after PTY denial = %v, want EOF", err)
	}
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("revoked managed PTY failed to shut down")
	}
	select {
	case <-handle.WaitDone:
	case <-time.After(time.Second):
		t.Fatal("revoked managed PTY process did not terminate")
	}
	assertStreamCancelCodes(t, recorder, []quic.StreamErrorCode{0}, nil)
}

func assertStreamCancelCodes(t *testing.T, stream *recordingCancelQUICStream, read, write []quic.StreamErrorCode) {
	t.Helper()
	stream.mu.Lock()
	defer stream.mu.Unlock()
	if !slices.Equal(stream.readCodes, read) || !slices.Equal(stream.writeCodes, write) {
		t.Fatalf("QUIC cancellation read=%v write=%v, want read=%v write=%v", stream.readCodes, stream.writeCodes, read, write)
	}
}

func TestWatchInboundPTYCancelResetsQUICStreamAndTerminatesPTY(t *testing.T) {
	client, remote := net.Pipe()
	defer client.Close()
	recorder := &recordingCancelQUICStream{Conn: remote}
	wire := newInboundPeerStream(recorder, proto.StreamPeerPTY, proto.LinkDirect)
	handle := testkit.NewFakePTYHandle()
	childDone := make(chan struct{})
	defer close(childDone)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		watchInboundPTYCancel(ctx, wire, handle, childDone)
	}()
	cancel()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("watchInboundPTYCancel did not return after cancellation")
	}
	select {
	case <-handle.WaitDone:
	case <-time.After(time.Second):
		t.Fatal("watchInboundPTYCancel did not terminate the PTY process")
	}
	assertStreamCancelCodes(t, recorder, []quic.StreamErrorCode{0}, []quic.StreamErrorCode{0})
}

func hasPeerDenialReason(err error, reason proto.DenyReason) bool {
	denial, ok := peerStreamDenial(err)
	return ok && denial.DenyReason == reason
}
