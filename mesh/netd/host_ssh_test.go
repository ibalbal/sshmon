package netd

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func startLoopbackMockSSHD(t *testing.T, user, pass, banner string) (int, ssh.PublicKey) {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("gen host key: %v", err)
	}
	hostSigner, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatalf("signer: %v", err)
	}

	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen loopback mock sshd: %v", err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				cfg := &ssh.ServerConfig{
					ServerVersion: banner,
					PasswordCallback: func(cm ssh.ConnMetadata, p []byte) (*ssh.Permissions, error) {
						if cm.User() == user && string(p) == pass {
							return nil, nil
						}
						return nil, errors.New("denied")
					},
				}
				cfg.AddHostKey(hostSigner)
				sc, chans, reqs, serr := ssh.NewServerConn(conn, cfg)
				if serr != nil {
					_ = conn.Close()
					return
				}
				defer sc.Close()
				go func() {
					for r := range reqs {
						if r.WantReply {
							_ = r.Reply(true, nil)
						}
					}
				}()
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
							switch req.Type {
							case "exec":
								if req.WantReply {
									_ = req.Reply(true, nil)
								}
								_, _ = io.WriteString(channel, "Darwin sandbox-mac arm64\n")
								_, _ = channel.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{0}))
								return
							case "subsystem":
								if len(req.Payload) >= 4 && string(req.Payload[4:]) == "sftp" {
									if req.WantReply {
										_ = req.Reply(true, nil)
									}
									srv, serr := sftp.NewServer(channel)
									if serr == nil {
										_ = srv.Serve()
										_ = srv.Close()
									}
									return
								}
								if req.WantReply {
									_ = req.Reply(false, nil)
								}
							default:
								if req.WantReply {
									_ = req.Reply(false, nil)
								}
							}
						}
					}(ch, creqs)
				}
			}(c)
		}
	}()

	return ln.Addr().(*net.TCPAddr).Port, hostSigner.PublicKey()
}

func TestHostSSHProbeEndpointAndBannerValidation(t *testing.T) {
	sshPort, _ := startLoopbackMockSSHD(t, "macuser", "secret", "SSH-2.0-TestMacSSHD_9.6")

	// Non-SSH HTTP-like listener on loopback
	nonSSHLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen non-ssh: %v", err)
	}
	defer nonSSHLn.Close()
	nonSSHPort := nonSSHLn.Addr().(*net.TCPAddr).Port
	go func() {
		for {
			c, aerr := nonSSHLn.Accept()
			if aerr != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_, _ = io.WriteString(conn, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")
			}(c)
		}
	}()

	// Grab a guaranteed closed port
	closedLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen closed port: %v", err)
	}
	closedPort := closedLn.Addr().(*net.TCPAddr).Port
	_ = closedLn.Close()

	d, err := NewDaemon(Config{
		StateDir:         filepath.Join(t.TempDir(), "state"),
		SandboxInProcess: true,
	})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	defer d.Close()

	handler := d.ControlHandler()

	// 1. Valid SSH-2.0 port -> reachable: true with banner
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, fmt.Sprintf("/v1/host-ssh/probe?port=%d", sshPort), nil)
	handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on valid SSH probe, got %d body=%s", rec.Code, rec.Body.String())
	}
	var resp proto.HostSSHProbeResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("unmarshal probe resp: %v", err)
	}
	if !resp.Reachable || resp.Port != sshPort || resp.Banner != "SSH-2.0-TestMacSSHD_9.6" || resp.Error != "" {
		t.Fatalf("unexpected SSH probe response: %+v", resp)
	}

	// 2. Non-SSH loopback service -> reachable: false
	rec2 := httptest.NewRecorder()
	handler.ServeHTTP(rec2, httptest.NewRequest(http.MethodGet, fmt.Sprintf("/v1/host-ssh/probe?port=%d", nonSSHPort), nil))
	if rec2.Code != http.StatusOK {
		t.Fatalf("expected 200 on non-SSH probe, got %d", rec2.Code)
	}
	var resp2 proto.HostSSHProbeResponse
	_ = json.Unmarshal(rec2.Body.Bytes(), &resp2)
	if resp2.Reachable || resp2.Banner != "" || resp2.Error == "" {
		t.Fatalf("SECURITY FAILURE: non-SSH loopback service reported reachable: %+v", resp2)
	}

	// 3. Closed loopback port -> reachable: false
	rec3 := httptest.NewRecorder()
	handler.ServeHTTP(rec3, httptest.NewRequest(http.MethodGet, fmt.Sprintf("/v1/host-ssh/probe?port=%d", closedPort), nil))
	var resp3 proto.HostSSHProbeResponse
	_ = json.Unmarshal(rec3.Body.Bytes(), &resp3)
	if resp3.Reachable {
		t.Fatalf("expected closed port unreachable: %+v", resp3)
	}

	// 4. Invalid port or forbidden host query param -> HTTP 400
	rec4 := httptest.NewRecorder()
	handler.ServeHTTP(rec4, httptest.NewRequest(http.MethodGet, "/v1/host-ssh/probe?port=70000", nil))
	if rec4.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for out-of-range port, got %d", rec4.Code)
	}
	rec5 := httptest.NewRecorder()
	handler.ServeHTTP(rec5, httptest.NewRequest(http.MethodGet, fmt.Sprintf("/v1/host-ssh/probe?host=192.168.1.1&port=%d", sshPort), nil))
	if rec5.Code != http.StatusBadRequest {
		t.Fatalf("SECURITY FAILURE: expected 400 when host param supplied to probe, got %d", rec5.Code)
	}

	// 5. Omitting port defaults to daemon's configured SelfPolicy.HostSSHPort
	if err := d.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		HostSSHPort:      sshPort,
	}); err != nil {
		t.Fatalf("SetSelfPolicyLocal: %v", err)
	}
	rec6 := httptest.NewRecorder()
	handler.ServeHTTP(rec6, httptest.NewRequest(http.MethodGet, "/v1/host-ssh/probe", nil))
	var resp6 proto.HostSSHProbeResponse
	_ = json.Unmarshal(rec6.Body.Bytes(), &resp6)
	if !resp6.Reachable || resp6.Port != sshPort {
		t.Fatalf("expected omitted port to probe configured HostSSHPort %d, got %+v", sshPort, resp6)
	}
}

func TestHostSSHZeroTrustSandboxPersistenceAndAntiEscalation(t *testing.T) {
	stateDir := filepath.Join(t.TempDir(), "sandbox-state")

	d1, err := NewDaemon(Config{
		StateDir:         stateDir,
		SandboxInProcess: true,
	})
	if err != nil {
		t.Fatalf("NewDaemon d1: %v", err)
	}

	// 1. SandboxInProcess forces AllowHostPTY=false while allowing AllowHostSSH + HostSSHPort to persist!
	if err := d1.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		AllowHostSSH:     true,
		HostSSHPort:      2222,
	}); err != nil {
		t.Fatalf("SetSelfPolicyLocal: %v", err)
	}
	p1 := d1.GetSelfPolicy()
	if p1.AllowHostPTY {
		t.Fatal("SECURITY FAILURE: SandboxInProcess must keep AllowHostPTY forced false")
	}
	if !p1.AllowHostSSH || p1.HostSSHPort != 2222 {
		t.Fatalf("expected AllowHostSSH=true port=2222 in SandboxInProcess, got %+v", p1)
	}
	_ = d1.Close()

	// 2. Reload daemon with SandboxInProcess=true: AllowHostSSH & HostSSHPort MUST persist, AllowHostPTY stays false!
	d2, err := NewDaemon(Config{
		StateDir:         stateDir,
		SandboxInProcess: true,
	})
	if err != nil {
		t.Fatalf("NewDaemon d2: %v", err)
	}
	defer d2.Close()

	p2 := d2.GetSelfPolicy()
	if p2.AllowHostPTY || !p2.AllowHostSSH || p2.HostSSHPort != 2222 {
		t.Fatalf("expected persisted AllowHostSSH=true port=2222 and AllowHostPTY=false across restart, got %+v", p2)
	}

	// 3. Unsigned remote WSS policy_updated trying to mutate HostSSHPort (2222 -> 6379) MUST be blocked!
	d2.processSignalEnvelope(proto.SignalEnvelope{
		Type: "policy_updated",
		Node: &proto.NodeInfo{
			ID:               d2.SelfNodeID(),
			AllowHostMetrics: true,
			AllowHostSSH:     true,
			HostSSHPort:      6379,
		},
	})
	if got := d2.GetSelfPolicy(); got.HostSSHPort != 2222 {
		t.Fatalf("SECURITY FAILURE: unsigned remote WSS mutated HostSSHPort to %d", got.HostSSHPort)
	}

	// 4. Unsigned remote WSS trying to disable AllowHostSSH AND poison port to 6379 disables AllowHostSSH while preserving port 2222!
	d2.processSignalEnvelope(proto.SignalEnvelope{
		Type: "policy_updated",
		Node: &proto.NodeInfo{
			ID:               d2.SelfNodeID(),
			AllowHostMetrics: true,
			AllowHostSSH:     false,
			HostSSHPort:      6379,
		},
	})
	if got := d2.GetSelfPolicy(); got.AllowHostSSH || got.HostSSHPort != 2222 {
		t.Fatalf("expected unsigned disable to turn off AllowHostSSH while preserving port 2222, got %+v", got)
	}

	// 5. Unsigned remote WSS attempting AllowHostSSH=true MUST be blocked!
	d2.processSignalEnvelope(proto.SignalEnvelope{
		Type: "policy_updated",
		Node: &proto.NodeInfo{
			ID:               d2.SelfNodeID(),
			AllowHostMetrics: true,
			AllowHostSSH:     true,
			HostSSHPort:      2222,
		},
	})
	if got := d2.GetSelfPolicy(); got.AllowHostSSH {
		t.Fatalf("SECURITY FAILURE: unsigned remote WSS escalated AllowHostSSH=true: %+v", got)
	}

	// 6. Validly signed WSS policy_updated enabling AllowHostSSH on port 2200 succeeds!
	signedPol, err := proto.SignNodeSelfPolicy(d2.SelfNodeID(), proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		HostSSHPort:      2200,
	}, time.Now().Unix(), d2.privKey)
	if err != nil {
		t.Fatal(err)
	}
	d2.processSignalEnvelope(proto.SignalEnvelope{
		Type: "policy_updated",
		Node: &proto.NodeInfo{
			ID:               d2.SelfNodeID(),
			AllowHostMetrics: signedPol.AllowHostMetrics,
			AllowHostSSH:     signedPol.AllowHostSSH,
			HostSSHPort:      signedPol.HostSSHPort,
			PolicySignedAt:   signedPol.SignedAt,
			PolicySignature:  signedPol.Signature,
		},
	})
	if got := d2.GetSelfPolicy(); !got.AllowHostSSH || got.HostSSHPort != 2200 {
		t.Fatalf("expected signed WSS HostSSH update to succeed, got %+v", got)
	}

	// 7. Unsigned emergency kill-switch (AllowHostSSH=false, HostSSHPort=0) succeeds and preserves port 2200!
	d2.processSignalEnvelope(proto.SignalEnvelope{
		Type: "policy_updated",
		Node: &proto.NodeInfo{
			ID:               d2.SelfNodeID(),
			AllowHostMetrics: true,
			AllowHostSSH:     false,
			HostSSHPort:      0,
		},
	})
	if got := d2.GetSelfPolicy(); got.AllowHostSSH || got.HostSSHPort != 2200 {
		t.Fatalf("expected unsigned emergency kill-switch to disable AllowHostSSH and preserve port 2200, got %+v", got)
	}
}

func TestHostSSHEndToEndTunnelDualACLNonSSHBlockAndLiveRevocation(t *testing.T) {
	sshPort, _ := startLoopbackMockSSHD(t, "macuser", "macpass", "SSH-2.0-MacHostSSHD_1.0")

	// Non-SSH TCP service on loopback; records whether any client bytes ever leaked through!
	var nonSSHClientBytes atomic.Int64
	nonSSHLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen non-ssh: %v", err)
	}
	defer nonSSHLn.Close()
	nonSSHPort := nonSSHLn.Addr().(*net.TCPAddr).Port
	go func() {
		for {
			c, aerr := nonSSHLn.Accept()
			if aerr != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_, _ = io.WriteString(conn, "+PONG\r\n")
				_ = conn.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
				var buf [64]byte
				if n, _ := conn.Read(buf[:]); n > 0 {
					nonSSHClientBytes.Add(int64(n))
				}
			}(c)
		}
	}()

	// Create peerA (client) and peerB (sandboxed macOS host)
	srvPub, srvPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}

	peerA, err := NewDaemon(Config{StateDir: shortTempDir(t, "ha-")})
	if err != nil {
		t.Fatalf("NewDaemon peerA: %v", err)
	}
	defer peerA.Close()
	if err := peerA.Start(); err != nil {
		t.Fatalf("Start peerA: %v", err)
	}

	peerB, err := NewDaemon(Config{
		StateDir:         shortTempDir(t, "hb-"),
		SandboxInProcess: true,
	})
	if err != nil {
		t.Fatalf("NewDaemon peerB: %v", err)
	}
	defer peerB.Close()
	if err := peerB.Start(); err != nil {
		t.Fatalf("Start peerB: %v", err)
	}

	peerC, err := NewDaemon(Config{StateDir: shortTempDir(t, "hc-")})
	if err != nil {
		t.Fatalf("NewDaemon peerC: %v", err)
	}
	defer peerC.Close()
	if err := peerC.Start(); err != nil {
		t.Fatalf("Start peerC: %v", err)
	}

	peerA.SetServerPublicKey(srvPub)
	peerB.SetServerPublicKey(srvPub)
	peerC.SetServerPublicKey(srvPub)

	peerA.SetOwnerUserForTest(proto.UserInfo{ID: "owner-1", Username: "alice"})
	peerB.SetOwnerUserForTest(proto.UserInfo{ID: "owner-1", Username: "alice"})
	peerC.SetOwnerUserForTest(proto.UserInfo{ID: "grantee-2", Username: "bob"})

	epA := []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", peerA.UDPPort()), Kind: "lan"}}
	epB := []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", peerB.UDPPort()), Kind: "lan"}}
	epC := []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", peerC.UDPPort()), Kind: "lan"}}

	peerA.UpsertPeer(proto.NodeInfo{
		ID:          peerB.SelfNodeID(),
		OwnerUserID: "owner-1",
		Name:        "Mac-B",
		PublicKey:   peerB.SelfPublicKeyBase64(),
		Online:      true,
		Endpoints:   epB,
	})
	peerB.UpsertPeer(proto.NodeInfo{
		ID:          peerA.SelfNodeID(),
		OwnerUserID: "owner-1",
		Name:        "Client-A",
		PublicKey:   peerA.SelfPublicKeyBase64(),
		Online:      true,
		Endpoints:   epA,
	})

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	// 1. Default AllowHostSSH=false -> HOST_SSH rejected!
	if _, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamHostSSH}); err == nil {
		t.Fatal("SECURITY FAILURE: expected StreamHostSSH rejected when AllowHostSSH=false")
	}

	// 2. Enable AllowHostSSH=true + ActAsConnector=true on peerB (SandboxInProcess=true)
	if err := peerB.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true, // forced false by SandboxInProcess
		AllowHostSSH:     true,
		HostSSHPort:      sshPort,
		ActAsConnector:   true,
		SubnetPolicy: proto.SubnetPolicy{
			Mode:         proto.SubnetCustomList,
			AllowedRules: []string{fmt.Sprintf("127.0.0.1:%d", sshPort)},
		},
	}); err != nil {
		t.Fatalf("SetSelfPolicyLocal peerB: %v", err)
	}

	// 3. PEER_PTY and PEER_SFTP stay strictly blocked in SandboxInProcess mode!
	if _, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamPeerPTY}); err == nil {
		t.Fatal("SECURITY FAILURE: PEER_PTY must stay blocked on SandboxInProcess daemon")
	}
	if _, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamPeerSFTP}); err == nil {
		t.Fatal("SECURITY FAILURE: PEER_SFTP must stay blocked on SandboxInProcess daemon")
	}

	// 4. SUBNET_TCP loopback protection MUST remain 100% strict even while AllowHostSSH=true!
	if _, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind:   proto.StreamSubnetTCP,
		Target: fmt.Sprintf("127.0.0.1:%d", sshPort),
	}); err == nil {
		t.Fatal("SECURITY FAILURE: SUBNET_TCP must never allow 127.0.0.1 even when AllowHostSSH=true")
	}

	// 5. HOST_SSH MUST reject any client-supplied custom Target!
	if _, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{
		Kind:   proto.StreamHostSSH,
		Target: fmt.Sprintf("127.0.0.1:%d", nonSSHPort),
	}); err == nil || !strings.Contains(err.Error(), "custom target") {
		t.Fatalf("SECURITY FAILURE: expected HOST_SSH to reject custom Target, got err=%v", err)
	}

	// 6. Protocol-level SSH-2.0 enforcement: pointing HostSSHPort at non-SSH service MUST reject before forwarding client bytes!
	if err := peerB.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		HostSSHPort:      nonSSHPort,
	}); err != nil {
		t.Fatal(err)
	}
	if _, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamHostSSH}); err == nil {
		t.Fatal("SECURITY FAILURE: expected HOST_SSH to reject non-SSH loopback service")
	}
	if nonSSHClientBytes.Load() != 0 {
		t.Fatalf("SECURITY FAILURE: client bytes leaked to non-SSH daemon: %d", nonSSHClientBytes.Load())
	}

	// Restore peerB HostSSHPort to the real mock SSHD
	if err := peerB.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		HostSSHPort:      sshPort,
	}); err != nil {
		t.Fatal(err)
	}

	// 7. End-to-end NativeSSH over StreamHostSSH (TestConnection + Pool exec + SFTP + known_hosts scope)
	khPath := filepath.Join(t.TempDir(), "known_hosts")
	promptSID := "hostssh-probe"
	promptCh, unsubPrompts := peerA.NativeSSH().Prompts().Subscribe()
	defer unsubPrompts()
	go func() {
		for {
			select {
			case <-ctx.Done():
				return
			case it, ok := <-promptCh:
				if !ok {
					return
				}
				if it.SessionID != promptSID {
					continue
				}
				_ = peerA.NativeSSH().Prompts().Respond(it.PromptID, sshcore.PromptResponse{PromptID: it.PromptID, Accepted: true})
			}
		}
	}()

	connReq := sshcore.ConnectionRequest{
		ServerID:       "mac-b-hostssh",
		Host:           "127.0.0.1",
		Port:           22, // intentionally 22 while peerB actually listens on ephemeral sshPort -> proves Go ignores client port!
		Username:       "macuser",
		AuthMethod:     "password",
		Password:       "macpass",
		KnownHostsPath: khPath,
		TimeoutSeconds: 10,
		PeerNodeID:     peerB.SelfNodeID(),
		PeerRoute:      sshcore.PeerRouteHostSSH,
	}

	report := sshcore.TestConnection(ctx, connReq, peerA.sshDialOptions(connReq, promptSID))
	if !report.OK || !report.Authenticated || report.ServerVersion != "SSH-2.0-MacHostSSHD_1.0" || !strings.Contains(report.RemoteSystemSummary, "Darwin") {
		t.Fatalf("expected HOST_SSH TestConnection OK, got %+v", report)
	}

	// Verify known_hosts recorded mesh-host-ssh-<peerB-id> and NEVER 127.0.0.1
	khBytes, err := os.ReadFile(khPath)
	if err != nil {
		t.Fatalf("read known_hosts: %v", err)
	}
	expectedAlias := sshcore.HostSSHKnownHostAlias(peerB.SelfNodeID())
	if !strings.Contains(string(khBytes), expectedAlias) || strings.Contains(string(khBytes), "127.0.0.1") {
		t.Fatalf("unexpected known_hosts contents (want %q, no 127.0.0.1):\n%s", expectedAlias, string(khBytes))
	}

	// Pooled exec + SFTP over HOST_SSH without interactive prompts (already trusted in known_hosts)
	pc, err := peerA.NativeSSH().pool.Acquire(ctx, connReq, peerA.sshDialOptions(connReq, ""))
	if err != nil {
		t.Fatalf("pool Acquire over HOST_SSH: %v", err)
	}
	sess, err := pc.Client().NewSession()
	if err != nil {
		t.Fatalf("NewSession over HOST_SSH: %v", err)
	}
	out, err := sess.Output("uname -srm")
	_ = sess.Close()
	if err != nil || !strings.Contains(string(out), "Darwin") {
		t.Fatalf("exec over HOST_SSH failed: out=%q err=%v", string(out), err)
	}
	sftpCli, err := sftp.NewClient(pc.Client())
	if err != nil {
		t.Fatalf("SFTP over HOST_SSH failed: %v", err)
	}
	if _, err := sftpCli.Getwd(); err != nil {
		t.Fatalf("SFTP Getwd over HOST_SSH failed: %v", err)
	}
	_ = sftpCli.Close()
	pc.Release()

	// 8. Cross-account Dual-ACL & Live Revocation
	signTicket := func(grantID string, allowHostSSH bool, pinnedPort int) string {
		tok, serr := proto.SignGrantTicket(proto.GrantTicketPayload{
			GrantID:        grantID,
			ShareCodeID:    "share-" + grantID,
			TargetNodeID:   peerB.SelfNodeID(),
			OwnerUserID:    "owner-1",
			GranteeUserID:  "grantee-2",
			AllowedPubKeys: []string{peerC.SelfPublicKeyBase64()},
			AllowHostSSH:   allowHostSSH,
			HostSSHPort:    pinnedPort,
			IssuedAt:       time.Now().Unix(),
			ExpiresAt:      time.Now().Add(time.Hour).Unix(),
		}, srvPriv)
		if serr != nil {
			t.Fatal(serr)
		}
		return tok
	}

	// 8a. Ticket with AllowHostSSH=false -> rejected by Dual-ACL!
	peerC.UpsertPeer(proto.NodeInfo{
		ID:             peerB.SelfNodeID(),
		OwnerUserID:    "owner-1",
		PublicKey:      peerB.SelfPublicKeyBase64(),
		Online:         true,
		Endpoints:      epB,
		IsSharedWithMe: true,
		GrantID:        "g-denied",
		GrantTicket:    signTicket("g-denied", false, 0),
	})
	if _, _, err := peerC.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamHostSSH}); err == nil {
		t.Fatal("SECURITY FAILURE: expected Dual-ACL to reject HOST_SSH when ticket.AllowHostSSH=false")
	}

	// 8b. Ticket with AllowHostSSH=true but mismatched pinned HostSSHPort -> rejected by Dual-ACL!
	peerC.UpsertPeer(proto.NodeInfo{
		ID:             peerB.SelfNodeID(),
		OwnerUserID:    "owner-1",
		PublicKey:      peerB.SelfPublicKeyBase64(),
		Online:         true,
		Endpoints:      epB,
		IsSharedWithMe: true,
		GrantID:        "g-wrong-port",
		GrantTicket:    signTicket("g-wrong-port", true, sshPort+1),
	})
	if _, _, err := peerC.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamHostSSH}); err == nil {
		t.Fatal("SECURITY FAILURE: expected Dual-ACL to reject HOST_SSH when ticket.HostSSHPort mismatches")
	}

	// 8c. Ticket with AllowHostSSH=true, HostSSHPort=0 -> succeeds, and live grant revocation cuts the stream!
	peerC.UpsertPeer(proto.NodeInfo{
		ID:             peerB.SelfNodeID(),
		OwnerUserID:    "owner-1",
		PublicKey:      peerB.SelfPublicKeyBase64(),
		Online:         true,
		Endpoints:      epB,
		IsSharedWithMe: true,
		GrantID:        "g-allowed",
		GrantTicket:    signTicket("g-allowed", true, 0),
	})
	peerB.UpsertPeer(proto.NodeInfo{
		ID:          peerC.SelfNodeID(),
		OwnerUserID: "grantee-2",
		PublicKey:   peerC.SelfPublicKeyBase64(),
		Online:      true,
		Endpoints:   epC,
	})
	cStream, _, err := peerC.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamHostSSH})
	if err != nil {
		t.Fatalf("expected valid cross-account HOST_SSH grant to succeed: %v", err)
	}
	// Read SSH-2.0 banner replayed verbatim from peerB's local SSHD
	var bannerBuf [64]byte
	_ = cStream.SetReadDeadline(time.Now().Add(3 * time.Second))
	n, err := cStream.Read(bannerBuf[:])
	if err != nil || !bytes.Contains(bannerBuf[:n], []byte("SSH-2.0-MacHostSSHD_1.0")) {
		t.Fatalf("expected replayed SSH-2.0 banner on cross-account HOST_SSH stream, got %q err=%v", string(bannerBuf[:n]), err)
	}
	// Trigger live grant revocation -> stream MUST fail promptly!
	peerB.RevokeGrantOrShare("g-allowed", "")
	_ = cStream.SetReadDeadline(time.Now().Add(3 * time.Second))
	if _, rerr := cStream.Read(bannerBuf[:]); rerr == nil {
		t.Fatal("SECURITY FAILURE: expected live grant revocation to terminate active HOST_SSH stream")
	}
	_ = cStream.Close()

	// 9. Live self-policy kill-switch cuts active same-account HOST_SSH stream immediately!
	aStream, _, err := peerA.OpenPeerStream(ctx, peerB.SelfNodeID(), proto.StreamOpenRequest{Kind: proto.StreamHostSSH})
	if err != nil {
		t.Fatalf("open same-account HOST_SSH stream: %v", err)
	}
	_ = aStream.SetReadDeadline(time.Now().Add(3 * time.Second))
	n, err = aStream.Read(bannerBuf[:])
	if err != nil || !bytes.Contains(bannerBuf[:n], []byte("SSH-2.0-MacHostSSHD_1.0")) {
		t.Fatalf("expected banner on same-account HOST_SSH stream, got %q err=%v", string(bannerBuf[:n]), err)
	}
	if err := peerB.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     false,
		HostSSHPort:      sshPort,
	}); err != nil {
		t.Fatal(err)
	}
	_ = aStream.SetReadDeadline(time.Now().Add(3 * time.Second))
	if _, rerr := aStream.Read(bannerBuf[:]); rerr == nil {
		t.Fatal("SECURITY FAILURE: expected disabling AllowHostSSH to immediately terminate active HOST_SSH stream")
	}
	_ = aStream.Close()
}

func TestHostSSHLegacyServerCompatAndExplicitError(t *testing.T) {
	dir := shortTempDir(t, "sm-hostssh-legacy-")
	d, err := NewDaemon(Config{StateDir: dir, SandboxInProcess: true})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	defer d.Close()

	// 1. Legacy WSS policy_updated frame missing the "allowHostSSH" JSON key MUST NOT clobber local AllowHostSSH.
	if err := d.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		HostSSHPort:      2222,
	}); err != nil {
		t.Fatalf("SetSelfPolicyLocal: %v", err)
	}
	legacyRaw := []byte(fmt.Sprintf(`{"type":"policy_updated","node":{"id":%q,"allowHostMetrics":true,"allowHostPTY":false,"actAsConnector":false}}`, d.SelfNodeID()))
	if signalPolicyHasHostSSHField(legacyRaw) {
		t.Fatal("expected legacy policy_updated JSON without allowHostSSH key to return false")
	}
	var legacyEnv proto.SignalEnvelope
	if err := json.Unmarshal(legacyRaw, &legacyEnv); err != nil {
		t.Fatalf("unmarshal legacy env: %v", err)
	}
	d.processSignalEnvelopeWithMeta(legacyEnv, signalPolicyHasHostSSHField(legacyRaw))
	afterLegacy := d.GetSelfPolicy()
	if !afterLegacy.AllowHostSSH || afterLegacy.EffectiveHostSSHPort() != 2222 {
		t.Fatalf("expected legacy policy_updated without allowHostSSH key to preserve local AllowHostSSH=true port 2222, got %+v", afterLegacy)
	}

	// 2. New WSS policy_updated frame explicitly carrying "allowHostSSH": false MUST still act as emergency kill-switch.
	killRaw := []byte(fmt.Sprintf(`{"type":"policy_updated","node":{"id":%q,"allowHostMetrics":true,"allowHostPTY":false,"allowHostSSH":false,"actAsConnector":false}}`, d.SelfNodeID()))
	if !signalPolicyHasHostSSHField(killRaw) {
		t.Fatal("expected new policy_updated JSON with explicit allowHostSSH:false to return true")
	}
	var killEnv proto.SignalEnvelope
	if err := json.Unmarshal(killRaw, &killEnv); err != nil {
		t.Fatalf("unmarshal kill env: %v", err)
	}
	d.processSignalEnvelopeWithMeta(killEnv, signalPolicyHasHostSSHField(killRaw))
	afterKill := d.GetSelfPolicy()
	if afterKill.AllowHostSSH || afterKill.EffectiveHostSSHPort() != 2222 {
		t.Fatalf("expected explicit allowHostSSH:false kill-switch to disable AllowHostSSH while preserving port 2222, got %+v", afterKill)
	}

	// 3. PUT /v1/self-policy against a legacy coordination server (200 OK omitting allowHostSSH) must surface
	// a clear HTTP 409 error and roll back local AllowHostSSH instead of silently snapping back to false.
	var mode atomic.Int32 // 0 = legacy 200 without allowHostSSH, 1 = upgraded 200 with allowHostSSH:true
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if mode.Load() == 0 {
			_, _ = w.Write([]byte(fmt.Sprintf(`{"id":%q,"allowHostMetrics":true,"allowHostPTY":false,"actAsConnector":false}`, d.SelfNodeID())))
			return
		}
		_, _ = w.Write([]byte(fmt.Sprintf(`{"id":%q,"allowHostMetrics":true,"allowHostPTY":false,"allowHostSSH":true,"hostSSHPort":22,"actAsConnector":false}`, d.SelfNodeID())))
	}))
	defer srv.Close()

	d.stateMu.Lock()
	d.session = &persistedSession{
		LoggedIn:    true,
		ServerURL:   srv.URL,
		AccessToken: "test-access-token",
		ExpiresAt:   time.Now().Add(time.Hour).Unix(),
	}
	d.stateMu.Unlock()
	d.SetHTTPClientForTest(srv.Client())

	handler := d.ControlHandler()
	enableBody, _ := json.Marshal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		HostSSHPort:      22,
	})

	recLegacy := httptest.NewRecorder()
	reqLegacy := httptest.NewRequest(http.MethodPut, "/v1/self-policy", bytes.NewReader(enableBody))
	handler.ServeHTTP(recLegacy, reqLegacy)
	if recLegacy.Code != http.StatusConflict {
		t.Fatalf("expected HTTP 409 against legacy server omitting allowHostSSH, got %d body=%s", recLegacy.Code, recLegacy.Body.String())
	}
	if !strings.Contains(recLegacy.Body.String(), "sshmon-server") {
		t.Fatalf("expected explicit sshmon-server upgrade guidance, got %s", recLegacy.Body.String())
	}
	if d.GetSelfPolicy().AllowHostSSH {
		t.Fatal("expected local AllowHostSSH to roll back to false when legacy server dropped it")
	}

	// 4. Once coordination server is upgraded (returns allowHostSSH:true), PUT /v1/self-policy succeeds cleanly.
	mode.Store(1)
	recNew := httptest.NewRecorder()
	reqNew := httptest.NewRequest(http.MethodPut, "/v1/self-policy", bytes.NewReader(enableBody))
	handler.ServeHTTP(recNew, reqNew)
	if recNew.Code != http.StatusOK {
		t.Fatalf("expected HTTP 200 against upgraded server, got %d body=%s", recNew.Code, recNew.Body.String())
	}
	if !d.GetSelfPolicy().AllowHostSSH {
		t.Fatal("expected local AllowHostSSH=true after upgraded server accepted policy")
	}
}
