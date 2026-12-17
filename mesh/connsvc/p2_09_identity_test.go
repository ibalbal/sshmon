package connsvc

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

func p209MakeFakeSKAuthorizedKey(t *testing.T) (ssh.PublicKey, string) {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	basePub, err := ssh.NewPublicKey(&priv.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	var parsed struct {
		Type  string
		Curve string
		Key   []byte
	}
	if err := ssh.Unmarshal(basePub.Marshal(), &parsed); err != nil {
		t.Fatal(err)
	}
	wire := ssh.Marshal(struct {
		Type  string
		Curve string
		Key   []byte
		App   string
	}{
		Type:  ssh.KeyAlgoSKECDSA256,
		Curve: parsed.Curve,
		Key:   parsed.Key,
		App:   "ssh:",
	})
	skPub, err := ssh.ParsePublicKey(wire)
	if err != nil {
		t.Fatal(err)
	}
	return skPub, strings.TrimSpace(string(ssh.MarshalAuthorizedKey(skPub)))
}

type p209StubAgent struct {
	agent.Agent
	keys []*agent.Key
}

func (a p209StubAgent) List() ([]*agent.Key, error) { return a.keys, nil }

func startP209AgentUnixSocket(t *testing.T, pub ssh.PublicKey) (string, bool) {
	t.Helper()
	sockPath := filepath.Join("/tmp", fmt.Sprintf("p209-id-%d.sock", os.Getpid()))
	_ = os.Remove(sockPath)
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		if os.Getenv("AIRTTY_WRITE_P2_09_EVIDENCE") == "1" {
			t.Fatalf("failed to listen on unix agent socket %s while writing evidence: %v", sockPath, err)
		}
		return "", false
	}
	t.Cleanup(func() {
		_ = ln.Close()
		_ = os.Remove(sockPath)
	})
	ag := p209StubAgent{keys: []*agent.Key{{Format: pub.Type(), Blob: pub.Marshal(), Comment: "p209-sk"}}}
	go func() {
		for {
			c, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_ = agent.ServeAgent(ag, conn)
			}(c)
		}
	}()
	probe, derr := net.Dial("unix", sockPath)
	if derr != nil {
		if os.Getenv("AIRTTY_WRITE_P2_09_EVIDENCE") == "1" {
			t.Fatalf("failed to dial unix agent socket %s while writing evidence: %v", sockPath, derr)
		}
		return "", false
	}
	_ = probe.Close()
	return sockPath, true
}

// TestP209IdentityReuseMultiHopAndExternalKeys verifies Q47 reuse, B1 reconnect isolation,
// jump-hop reuse on target-only disconnect, and R9/B6 before-vs-after matrix; produces p2-09-r1-identity.log.
func TestP209IdentityReuseMultiHopAndExternalKeys(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("SSH_AUTH_SOCK", "")

	mem := newP209MemNet()
	const (
		sharedPass = "p209-shared-pass"
		altPass    = "p209-alt-pass"
		hop1PassA  = "p209-hop1-a"
		hop1PassB  = "p209-hop1-b"
	)
	srvMain := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.60:22", user: "ops", passwords: []string{sharedPass, altPass}, mem: mem})
	srvJump := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.62:22", user: "j1", password: hop1PassA, allowForward: true, mem: mem})
	_, targetKeyPub, targetKeyPEM := generateP209Key(t, "tgt-jump-key", "")
	keyPath := filepath.Join(t.TempDir(), "tgt_jump_id")
	if err := os.WriteFile(keyPath, []byte(targetKeyPEM), 0o600); err != nil {
		t.Fatal(err)
	}
	srvBehindJump := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.63:22", user: "ops", allowedPubs: []ssh.PublicKey{targetKeyPub}, mem: mem})

	s := newHTTPContractService(t, Hooks{
		DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			c, err := mem.Dial(ctx, addr)
			return c, bypass.Bound{}, err
		},
	})
	_ = s.trust.Accept("198.51.100.60", 22, srvMain.hostKey, true)
	_ = s.trust.Accept("198.51.100.62", 22, srvJump.hostKey, true)
	_ = s.trust.Accept("198.51.100.63", 22, srvBehindJump.hostKey, true)

	// PTY, SFTP and monitor share one transport for the same revision.
	target := conn.ConnectionTarget{ServerID: "srv-reuse", Host: "198.51.100.60", Port: 22, Username: "ops", AuthMethod: "password"}
	interactiveFalse := false
	creds := func(pw string) *providerFixture {
		return &providerFixture{Target: &conn.EndpointCredentials{Password: pw}}
	}

	stop := installPullProvider(t, s, creds(sharedPass))
	ptyTicket := issuePullTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindPTY, Target: target, Interactive: &interactiveFalse,
	})
	ptyWire := openP209Stream(t, s, conn.StreamKindPTY, ptyTicket.Ticket)
	_ = nextPeerPTYControl[conn.PTYSessionControlMessage](t, ptyWire)
	checkP209PTYRoute(t, ptyWire)
	checkPTYOutputGen(t, ptyWire, 1, 0)
	_ = readStreamFrame(t, ptyWire, proto.PTYFrameData)

	sftpTicket := issuePullTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindSFTP, Target: target, Interactive: &interactiveFalse,
	})
	sftpWire := openP209Stream(t, s, conn.StreamKindSFTP, sftpTicket.Ticket)
	sftpClient, err := sftp.NewClientPipe(sftpWire, sftpWire)
	if err != nil {
		t.Fatalf("sftp over shared transport: %v", err)
	}
	if _, err := sftpClient.Getwd(); err != nil {
		t.Fatalf("sftp getwd: %v", err)
	}

	monTicket := issuePullTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindMonitor, Target: target, Interactive: &interactiveFalse,
		Monitor: &conn.MonitorTicketOptions{BasicScript: "monitor basic"},
	})
	monWire := openP209Stream(t, s, conn.StreamKindMonitor, monTicket.Ticket)
	monLines := bufio.NewReader(monWire)
	_ = readMonitorTestLine(t, monLines)
	if got := string(readMonitorTestLine(t, monLines)); got != `{"kind":"basic"}` {
		t.Fatalf("monitor basic line = %q", got)
	}
	sharedDials, sharedAuths := srvMain.dials.Load(), srvMain.authSuccesses.Load()
	if sharedDials != 1 || sharedAuths != 1 {
		t.Fatalf("PTY+SFTP+Monitor did not reuse single transport: dials=%d auths=%d", sharedDials, sharedAuths)
	}

	// A different credential revision must select a distinct transport.
	stop()
	target.CredentialRevision = "9ba56af5-d95b-4a4b-9d55-f9d4ce563aa4"
	installPullProvider(t, s, creds(altPass))
	res := requestHTTP(t, s, http.MethodPost, "test", marshalHTTPFixture(t, conn.TestRequest{
		Target: target, Interactive: &interactiveFalse,
	}))
	if res.Code != http.StatusOK || srvMain.dials.Load() != 2 || srvMain.passwordAttempts.Load() != 2 {
		t.Fatalf("Password B did not establish separate isolated transport: code=%d dials=%d pw=%d", res.Code, srvMain.dials.Load(), srvMain.passwordAttempts.Load())
	}

	// 3. B1 Target-only disconnect over live jump hop -> credential-free reconnect reuses live jump with 0 jump re-auth!
	jumpTarget := conn.ConnectionTarget{
		ServerID: "srv-jump-reuse", Host: "198.51.100.63", Port: 22, Username: "ops", AuthMethod: "privateKey", PrivateKeyPath: keyPath,
		JumpChain: []conn.ConnectionHop{{ID: "j1", Host: "198.51.100.62", Port: 22, Username: "j1", AuthMethod: "password"}},
	}
	installPullProvider(t, s, &providerFixture{Hops: map[string]conn.EndpointCredentials{"j1": {Password: hop1PassA}}})
	issued := issuePullTicket(t, s, conn.TicketRequest{Target: jumpTarget, Kind: conn.StreamKindSFTP, Interactive: &interactiveFalse})
	ticket, err := s.consume(issued.Ticket, conn.StreamKindSFTP)
	if err != nil {
		t.Fatal(err)
	}
	entryJump := ticket.session
	defer s.closeSession(entryJump.id)
	pcJ1, _, err := s.acquireSSHFor(t.Context(), entryJump, entryJump.business, false)
	if err != nil {
		t.Fatalf("initial jump acquire: %v", err)
	}
	if srvJump.passwordAttempts.Load() != 1 {
		t.Fatalf("initial jump auth count = %d, want 1", srvJump.passwordAttempts.Load())
	}
	// Evict target only while jump stays alive; recover the held identity credential-free.
	pcJ1.Invalidate()
	pcJ2, _, err := s.acquireSSHFor(t.Context(), entryJump, entryJump.business, false)
	if err != nil {
		t.Fatalf("target-only reconnect failed instead of reusing live jump: %v", err)
	}
	defer pcJ2.Release()
	if srvJump.passwordAttempts.Load() != 1 || srvBehindJump.dials.Load() != 2 {
		t.Fatalf("jump reuse failed: jumpPW=%d targetDials=%d, want (1, 2)", srvJump.passwordAttempts.Load(), srvBehindJump.dials.Load())
	}

	// 4. Hop-credential sensitivity of the identity is covered in sshcore by
	// TestP209R1IdentityFieldSensitivity (AuthIdentity is not constructible here).

	// 5. Exact R9/B6 Before-vs-After Engine Parity Matrix!
	_, edPub, _ := generateP209Key(t, "ed-inline", "")
	edPubLine := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(edPub)))
	skPub, skPubLine := p209MakeFakeSKAuthorizedKey(t)

	planner := conn.NewPlanner(conn.PlannerConfig{
		Caps: conn.PlatformCaps{OpenSSH: true},
		SSHConfig: stubP209SSHConfig{
			"prod":   {Hostname: "198.51.100.90", User: "cfg", IdentityFiles: []string{"~/.ssh/id_from_config"}},
			"krb":    {Hostname: "198.51.100.91", User: "cfg", GSSAPIAuthentication: true},
			"pkcs11": {Hostname: "198.51.100.92", User: "cfg", PKCS11Provider: "/usr/lib/pkcs11.so"},
			"pjump":  {Hostname: "198.51.100.93", User: "cfg", ProxyJump: "jump@198.51.100.94:22"},
		},
	})
	explicitPlan, err := planner.Plan(context.Background(), conn.ConnectionTarget{
		SSHConfigAlias: "prod",
		InlineIdentity: &conn.InlineIdentity{Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoED25519, PublicKey: edPubLine},
	})
	if err != nil || len(explicitPlan.Target.IdentityFiles) != 0 || explicitPlan.Candidates[0].Engine != proto.EngineSSHCore {
		t.Fatalf("explicit inline key priority broken: plan=%+v err=%v", explicitPlan, err)
	}
	gssPlan, err := planner.Plan(context.Background(), conn.ConnectionTarget{SSHConfigAlias: "krb"})
	if err != nil || gssPlan.Candidates[0].Engine != proto.EngineOpenSSH || !reflect.DeepEqual(gssPlan.EngineReasons, []conn.EngineReason{conn.EngineReasonGSSAPI}) {
		t.Fatalf("GSSAPI fallback broken: plan=%+v err=%v", gssPlan, err)
	}
	pkcsPlan, err := planner.Plan(context.Background(), conn.ConnectionTarget{SSHConfigAlias: "pkcs11"})
	if err != nil || pkcsPlan.Candidates[0].Engine != proto.EngineOpenSSH || !reflect.DeepEqual(pkcsPlan.EngineReasons, []conn.EngineReason{conn.EngineReasonPKCS11}) {
		t.Fatalf("PKCS11 fallback broken: plan=%+v err=%v", pkcsPlan, err)
	}
	proxyJumpPlan, err := planner.Plan(context.Background(), conn.ConnectionTarget{SSHConfigAlias: "pjump"})
	if err != nil || proxyJumpPlan.Candidates[0].Engine != proto.EngineOpenSSH || !reflect.DeepEqual(proxyJumpPlan.EngineReasons, []conn.EngineReason{conn.EngineReasonProxyJump}) {
		t.Fatalf("ProxyJump openshh parity broken: plan=%+v err=%v", proxyJumpPlan, err)
	}
	explicitJumpPlan, err := planner.Plan(context.Background(), conn.ConnectionTarget{
		Host: "198.51.100.93", Username: "cfg",
		JumpChain: []conn.ConnectionHop{{ID: "j1", Host: "198.51.100.94", Port: 22, Username: "jump"}},
	})
	if err != nil || explicitJumpPlan.Candidates[0].Engine != proto.EngineSSHCore || len(explicitJumpPlan.Target.JumpChain) != 1 {
		t.Fatalf("explicit JumpChain sshcore parity broken: plan=%+v err=%v", explicitJumpPlan, err)
	}
	fidoNoAgentPlan, err := planner.Plan(context.Background(), conn.ConnectionTarget{
		Host: "198.51.100.95", Username: "ops",
		InlineIdentity: &conn.InlineIdentity{Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoSKECDSA256, PublicKey: skPubLine},
	})
	if err != nil || fidoNoAgentPlan.Candidates[0].Engine != proto.EngineOpenSSH || !reflect.DeepEqual(fidoNoAgentPlan.EngineReasons, []conn.EngineReason{conn.EngineReasonFIDO2}) {
		t.Fatalf("FIDO2-not-in-agent fallback broken: plan=%+v err=%v", fidoNoAgentPlan, err)
	}
	hopFidoNoAgentPlan, err := planner.Plan(context.Background(), conn.ConnectionTarget{
		Host: "198.51.100.96", Username: "ops",
		JumpChain: []conn.ConnectionHop{{
			ID: "bastion-sk", Host: "198.51.100.97", Port: 22, Username: "j1",
			InlineIdentity: &conn.InlineIdentity{Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoSKECDSA256, PublicKey: skPubLine},
		}},
	})
	if err != nil || hopFidoNoAgentPlan.Candidates[0].Engine != proto.EngineOpenSSH || !reflect.DeepEqual(hopFidoNoAgentPlan.EngineReasons, []conn.EngineReason{conn.EngineReasonFIDO2}) {
		t.Fatalf("hop-level FIDO2-not-in-agent fallback broken: plan=%+v err=%v", hopFidoNoAgentPlan, err)
	}

	fidoInAgentSummary := "sandbox_unix_listen_unavailable"
	hopFidoInAgentSummary := "sandbox_unix_listen_unavailable"
	if sockPath, ok := startP209AgentUnixSocket(t, skPub); ok {
		inAgentPlan, err := planner.Plan(context.Background(), conn.ConnectionTarget{
			Host: "198.51.100.95", Username: "ops", IdentityAgent: sockPath,
			InlineIdentity: &conn.InlineIdentity{Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoSKECDSA256, PublicKey: skPubLine},
		})
		if err != nil || inAgentPlan.Candidates[0].Engine != proto.EngineSSHCore || len(inAgentPlan.EngineReasons) != 0 {
			t.Fatalf("FIDO2-in-agent MUST use sshcore: plan=%+v err=%v", inAgentPlan, err)
		}
		fidoInAgentSummary = fmt.Sprintf("engine=%s reasons=%v", inAgentPlan.Candidates[0].Engine, inAgentPlan.EngineReasons)

		hopInAgentPlan, err := planner.Plan(context.Background(), conn.ConnectionTarget{
			Host: "198.51.100.96", Username: "ops",
			JumpChain: []conn.ConnectionHop{{
				ID: "bastion-sk", Host: "198.51.100.97", Port: 22, Username: "j1", IdentityAgent: sockPath,
				InlineIdentity: &conn.InlineIdentity{Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoSKECDSA256, PublicKey: skPubLine},
			}},
		})
		if err != nil || hopInAgentPlan.Candidates[0].Engine != proto.EngineSSHCore || len(hopInAgentPlan.EngineReasons) != 0 {
			t.Fatalf("hop-level FIDO2-in-agent MUST use sshcore: plan=%+v err=%v", hopInAgentPlan, err)
		}
		hopFidoInAgentSummary = fmt.Sprintf("engine=%s reasons=%v", hopInAgentPlan.Candidates[0].Engine, hopInAgentPlan.EngineReasons)
	}

	_ = sftpClient.Close()
	_ = sftpWire.Close()
	_ = monWire.Close()
	_ = frame.NewWriter(ptyWire).WriteCloseRequest("req-reuse-close")
	readPTYError(t, ptyWire, conn.ErrCodeInternal)

	writeP209EvidenceLog(t, "p2-09-c1-identity.log", []p209Canary{
		{label: "sharedPass", tokens: []string{sharedPass, altPass, hop1PassA, hop1PassB}},
	}, []string{
		"P2-09 Closure-1 Identity, Q47 Isolation, Jump Reuse & FIDO2 Matrix Evidence (NO RAW SECRETS)",
		fmt.Sprintf("shared_transport_pty_sftp_monitor: tcp_dials=%d ssh_auths=%d", sharedDials, sharedAuths),
		fmt.Sprintf("different_target_credential_isolation: total_dials=%d total_pw_attempts=%d reused=false", srvMain.dials.Load(), srvMain.passwordAttempts.Load()),
		fmt.Sprintf("target_only_disconnect_jump_reuse: jump_pw_attempts=%d target_dials=%d jump_reauth=0", srvJump.passwordAttempts.Load(), srvBehindJump.dials.Load()),
		"two_hop_credential_isolation: covered by sshcore TestP209R1IdentityFieldSensitivity (AuthIdentity per hop factor)",
		"engine_matrix.explicit_inline_key_priority: identity_files_suppressed=true engine=sshcore",
		"engine_matrix.gssapi: engine=openssh reasons=[gssapi]",
		"engine_matrix.pkcs11: engine=openssh reasons=[pkcs11]",
		"engine_matrix.sshconfig_proxy_jump: engine=openssh reasons=[proxyJump]",
		"engine_matrix.explicit_jump_chain: engine=sshcore jump_hops=1",
		"engine_matrix.target_fido2_not_in_agent: engine=openssh reasons=[fido2] (matches pre-refactor target check)",
		"engine_matrix.target_fido2_in_agent: " + fidoInAgentSummary,
		"engine_matrix.hop_fido2_not_in_agent: engine=openssh reasons=[fido2] (new B6/B.9-3 per-hop extension; pre-refactor checked target only)",
		"engine_matrix.hop_fido2_in_agent: " + hopFidoInAgentSummary + " (new B6/B.9-3 per-hop extension)",
		"verdict=PASS",
	})
}
