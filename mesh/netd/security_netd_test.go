package netd

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/proto"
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
	if _, _, err := d.OpenPeerStream(context.Background(), "peer-office-1", proto.StreamOpenRequest{Kind: proto.StreamPingDiag}); err == nil || !strings.Contains(err.Error(), "公钥指纹") {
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

func registerFakeManagedPTY(m *ptySessionManager, id string, ownerPub ed25519.PublicKey, grantID, shareID string) (*managedPTYSession, *fakePTYHandle, net.Conn, <-chan struct{}) {
	fake := newFakePTYHandle()
	clientConn, serverConn := net.Pipe()
	attachCtx, cancelAttach := context.WithCancel(context.Background())
	sess := &managedPTYSession{
		id:           id,
		ownerPub:     ownerPub,
		grantID:      grantID,
		shareID:      shareID,
		manager:      m,
		pty:          fake,
		ring:         make([]byte, 4096),
		changed:      make(chan struct{}),
		readLoopDone: make(chan struct{}),
		active: &ptyAttachment{
			gen:    1,
			cancel: cancelAttach,
			stream: serverConn,
		},
	}
	m.mu.Lock()
	m.sessions[id] = sess
	m.mu.Unlock()
	go sess.readPTYLoop()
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
	regID := d.registerHostPTYStream(func() { nonPersistentCancelled.Store(true) })
	defer d.unregisterHostPTYStream(regID)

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
	case <-fakeLocal.waitDone:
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
	case <-fakeRemote.waitDone:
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
	}, nil, func() {}); aerr == nil || !strings.Contains(aerr.Error(), "grant has been revoked") {
		t.Fatalf("SECURITY FAILURE: revoked grant accepted after restart, err=%v", aerr)
	}

	// 2. Revoked share MUST remain rejected offline after restart.
	if _, _, aerr := d2.authorizeInboundStream(callerPub, proto.StreamOpenRequest{
		Kind:        proto.StreamPeerMetrics,
		GrantTicket: signTicket("grant-other", "share-revoked-persist", futureExp),
	}, nil, func() {}); aerr == nil || !strings.Contains(aerr.Error(), "share code has been revoked") {
		t.Fatalf("SECURITY FAILURE: revoked share accepted after restart, err=%v", aerr)
	}

	// 3. Expired ticket MUST be rejected offline.
	if _, _, aerr := d2.authorizeInboundStream(callerPub, proto.StreamOpenRequest{
		Kind:        proto.StreamPeerMetrics,
		GrantTicket: signTicket("grant-ok", "share-ok", time.Now().Add(-10*time.Second).Unix()),
	}, nil, func() {}); aerr == nil || !strings.Contains(aerr.Error(), "expired") {
		t.Fatalf("SECURITY FAILURE: expired grant ticket accepted offline, err=%v", aerr)
	}

	// 4. Eternal ticket with ExpiresAt <= 0 MUST be rejected offline.
	if _, _, aerr := d2.authorizeInboundStream(callerPub, proto.StreamOpenRequest{
		Kind:        proto.StreamPeerMetrics,
		GrantTicket: signTicket("grant-ok", "share-ok", 0),
	}, nil, func() {}); aerr == nil || !strings.Contains(aerr.Error(), "finite expiry") {
		t.Fatalf("SECURITY FAILURE: ExpiresAt=0 grant ticket accepted offline, err=%v", aerr)
	}

	// 5. Unrevoked finite ticket MUST succeed.
	_, reg, aerr := d2.authorizeInboundStream(callerPub, proto.StreamOpenRequest{
		Kind:        proto.StreamPeerMetrics,
		GrantTicket: signTicket("grant-fresh-ok", "share-fresh-ok", futureExp),
	}, nil, func() {})
	if aerr != nil {
		t.Fatalf("expected valid unrevoked ticket to succeed after restart, got %v", aerr)
	}
	d2.unregisterGrantStream(reg.id)

	// 6. peers_snapshot reconciles revoked grant/share IDs, kills matching active PTY, and persists with refined expiry.
	_, fakePTY, clientPTY, _ := registerFakeManagedPTY(d2.ptyManager, "pty-snap-rev", callerPub, "grant-snap-rev", "share-other")
	defer clientPTY.Close()
	snapExp := time.Now().Add(25 * time.Hour).Unix()
	d2.processSignalEnvelope(proto.SignalEnvelope{
		Type: "peers_snapshot",
		RevokedGrants: []proto.RevocationRecord{
			{ID: "grant-revoked-persist", ExpiresAt: snapExp},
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
	case <-fakePTY.waitDone:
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
	if stored.Grants["grant-revoked-persist"].ExpiresAt != snapExp {
		t.Fatalf("expected peers_snapshot to refine unknown expiry to %d, got %+v", snapExp, stored.Grants["grant-revoked-persist"])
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
