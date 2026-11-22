package netd

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"net"
	"os"
	"path/filepath"
	"strings"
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
