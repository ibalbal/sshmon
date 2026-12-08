package sshcore

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func startPipeMockSSHServer(t *testing.T, user, pass, banner string) (func(ctx context.Context) (net.Conn, error), ssh.PublicKey) {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate host key: %v", err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatalf("new host signer: %v", err)
	}
	dialFn := func(ctx context.Context) (net.Conn, error) {
		c1, c2 := newMemConnPair("client", banner)
		go func() {
			cfg := &ssh.ServerConfig{
				ServerVersion: banner,
				PasswordCallback: func(cm ssh.ConnMetadata, p []byte) (*ssh.Permissions, error) {
					if cm.User() == user && string(p) == pass {
						return nil, nil
					}
					return nil, errors.New("denied")
				},
			}
			cfg.AddHostKey(signer)
			sc, chans, reqs, serr := ssh.NewServerConn(c2, cfg)
			if serr != nil {
				_ = c2.Close()
				return
			}
			defer sc.Close()
			go ssh.DiscardRequests(reqs)
			for newCh := range chans {
				if newCh.ChannelType() != "session" {
					_ = newCh.Reject(ssh.UnknownChannelType, "unsupported")
					continue
				}
				ch, creqs, aerr := newCh.Accept()
				if aerr != nil {
					continue
				}
				go func(channel ssh.Channel, reqCh <-chan *ssh.Request) {
					defer channel.Close()
					for req := range reqCh {
						if req.Type == "exec" {
							if req.WantReply {
								_ = req.Reply(true, nil)
							}
							_, _ = io.WriteString(channel, "Darwin test-mac arm64\n")
							_, _ = channel.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{0}))
							return
						}
						if req.WantReply {
							_ = req.Reply(false, nil)
						}
					}
				}(ch, creqs)
			}
		}()
		return c1, nil
	}
	return dialFn, signer.PublicKey()
}

func TestHostSSHRoutePoolProbeAndHostKeyScoping(t *testing.T) {
	// 1. Fingerprint and server-key isolation
	reqSubnet := ConnectionRequest{Host: "127.0.0.1", Port: 22, Username: "alice", PeerNodeID: "Peer-A"}
	reqHostA := ConnectionRequest{Host: "127.0.0.1", Port: 22, Username: "alice", PeerNodeID: "Peer-A", PeerRoute: PeerRouteHostSSH}
	reqHostB := ConnectionRequest{Host: "127.0.0.1", Port: 22, Username: "alice", PeerNodeID: "Peer-B", PeerRoute: PeerRouteHostSSH}
	reqHostAEmptyHost := ConnectionRequest{Host: "", Port: 0, Username: "alice", PeerNodeID: "Peer-A", PeerRoute: "mesh_host_ssh"}

	if ConnectionFingerprint(reqSubnet) == ConnectionFingerprint(reqHostA) {
		t.Fatal("SUBNET_TCP and HOST_SSH must not share connection fingerprint")
	}
	if ConnectionFingerprint(reqHostA) == ConnectionFingerprint(reqHostB) {
		t.Fatal("distinct HOST_SSH peers must not share connection fingerprint")
	}
	if ConnectionFingerprint(reqHostA) != ConnectionFingerprint(reqHostAEmptyHost) {
		t.Fatal("HOST_SSH fingerprint should ignore placeholder host/port and normalize mesh_host_ssh alias")
	}
	if got := normalizedServerKey(reqHostA); got != "alice@mesh-host-ssh:peer-a" {
		t.Fatalf("unexpected normalizedServerKey for HOST_SSH: %q", got)
	}
	if got := normalizedServerKey(reqHostB); got != "alice@mesh-host-ssh:peer-b" {
		t.Fatalf("unexpected normalizedServerKey for HOST_SSH peer B: %q", got)
	}

	// 2. Empty Host allowed ONLY for HOST_SSH with non-empty PeerNodeID
	if err := validateConnectionRequest(reqHostAEmptyHost); err != nil {
		t.Fatalf("expected empty Host to be allowed for HOST_SSH: %v", err)
	}
	if err := validateConnectionRequest(ConnectionRequest{Host: "", Username: "alice", PeerNodeID: "", PeerRoute: PeerRouteHostSSH}); err == nil {
		t.Fatal("expected HOST_SSH with empty PeerNodeID to fail")
	}
	if err := validateConnectionRequest(ConnectionRequest{Host: "", Username: "alice", PeerNodeID: "Peer-A"}); err == nil {
		t.Fatal("expected SUBNET_TCP with empty Host to fail")
	}

	// 3. Fail-closed: without an injected Transport, Mesh routes must not fall back to plain TCP.
	if _, err := dialTransport(context.Background(), "127.0.0.1:22", time.Second, TransportHint{PeerNodeID: "Peer-A", PeerRoute: PeerRouteHostSSH}, DialOptions{}); err == nil {
		t.Fatal("SECURITY FAILURE: HOST_SSH without a mesh transport must fail closed")
	}
	if _, err := dialTransport(context.Background(), "127.0.0.1:22", time.Second, TransportHint{PeerNodeID: "Peer-A"}, DialOptions{}); err == nil {
		t.Fatal("SECURITY FAILURE: SUBNET_TCP without a mesh transport must fail closed")
	}

	// 4. Two distinct peers both passed with Host=127.0.0.1:22 and distinct SSH host keys must NOT collide in known_hosts!
	dialPeerA, _ := startPipeMockSSHServer(t, "alice", "pass-a", "SSH-2.0-MacA")
	dialPeerB, _ := startPipeMockSSHServer(t, "alice", "pass-b", "SSH-2.0-MacB")

	khPath := filepath.Join(t.TempDir(), "known_hosts")
	broker := newTestPromptBroker()
	autoApprove := func(ctx context.Context, sessionID string) {
		go func() {
			for {
				items := broker.Poll(ctx, sessionID, 200*time.Millisecond)
				for _, it := range items {
					broker.Respond(PromptResponse{PromptID: it.PromptID, Accepted: true})
				}
				if ctx.Err() != nil {
					return
				}
			}
		}()
	}

	makeOpts := func(sid string) DialOptions {
		return DialOptions{
			HostKeyCallback: testKnownHostsCallback(khPath, broker, sid),
			Broker:          broker,
			PromptSessionID: sid,
			Transport: testMeshTransport{hostSSH: func(ctx context.Context, peerNodeID string) (net.Conn, error) {
				switch peerNodeID {
				case "Peer-Mac-A":
					return dialPeerA(ctx)
				case "Peer-Mac-B":
					return dialPeerB(ctx)
				default:
					return nil, errors.New("unknown peer")
				}
			}}.fn(),
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	autoApprove(ctx, "sid-a")
	autoApprove(ctx, "sid-b")

	// Probe Peer-Mac-A -> trusts mesh-host-ssh-peer-mac-a
	repA := TestConnection(ctx, ConnectionRequest{
		Host:           "127.0.0.1",
		Port:           22,
		Username:       "alice",
		AuthMethod:     "password",
		Password:       "pass-a",
		KnownHostsPath: khPath,
		PeerNodeID:     "Peer-Mac-A",
		PeerRoute:      PeerRouteHostSSH,
	}, makeOpts("sid-a"))
	if !repA.OK || repA.ServerVersion != "SSH-2.0-MacA" {
		t.Fatalf("expected probe Peer-Mac-A OK, got %+v", repA)
	}

	// Probe Peer-Mac-B with SAME Host=127.0.0.1:22 -> trusts mesh-host-ssh-peer-mac-b without key collision!
	repB := TestConnection(ctx, ConnectionRequest{
		Host:           "127.0.0.1",
		Port:           22,
		Username:       "alice",
		AuthMethod:     "password",
		Password:       "pass-b",
		KnownHostsPath: khPath,
		PeerNodeID:     "Peer-Mac-B",
		PeerRoute:      PeerRouteHostSSH,
	}, makeOpts("sid-b"))
	if !repB.OK || repB.ServerVersion != "SSH-2.0-MacB" {
		t.Fatalf("expected probe Peer-Mac-B OK without host key collision, got %+v", repB)
	}

	rawKH, err := os.ReadFile(khPath)
	if err != nil {
		t.Fatalf("read known_hosts: %v", err)
	}
	khText := string(rawKH)
	if !strings.Contains(khText, "mesh-host-ssh-peer-mac-a") || !strings.Contains(khText, "mesh-host-ssh-peer-mac-b") {
		t.Fatalf("expected peer-scoped entries in known_hosts, got:\n%s", khText)
	}
	if strings.Contains(khText, "127.0.0.1") {
		t.Fatalf("SECURITY FAILURE: known_hosts must NOT key HOST_SSH peers as 127.0.0.1:\n%s", khText)
	}

	// Pool.Acquire WITHOUT Broker (non-interactive) must succeed for BOTH peers using the persisted peer-scoped known_hosts entries!
	pool := NewPool()
	defer pool.Close()
	noPromptOpts := DialOptions{
		Transport:       makeOpts("").Transport,
		HostKeyCallback: testKnownHostsCallback(khPath, nil, ""),
	}
	pcA, err := pool.Acquire(ctx, ConnectionRequest{
		Host:           "127.0.0.1",
		Port:           22,
		Username:       "alice",
		AuthMethod:     "password",
		Password:       "pass-a",
		KnownHostsPath: khPath,
		PeerNodeID:     "Peer-Mac-A",
		PeerRoute:      PeerRouteHostSSH,
	}, noPromptOpts)
	if err != nil {
		t.Fatalf("pool acquire Peer-Mac-A without broker failed: %v", err)
	}
	defer pcA.Release()

	pcB, err := pool.Acquire(ctx, ConnectionRequest{
		Host:           "",
		Port:           0,
		Username:       "alice",
		AuthMethod:     "password",
		Password:       "pass-b",
		KnownHostsPath: khPath,
		PeerNodeID:     "Peer-Mac-B",
		PeerRoute:      "mesh_host_ssh",
	}, noPromptOpts)
	if err != nil {
		t.Fatalf("pool acquire Peer-Mac-B without broker failed: %v", err)
	}
	defer pcB.Release()
	if pool.ActiveCount() != 2 {
		t.Fatalf("expected 2 distinct pooled SSH connections, got %d", pool.ActiveCount())
	}
}
