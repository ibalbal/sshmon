package mobile

import (
	"context"
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"

	"sshmon/mesh/conn"
	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestMobileMeshCallGenerateTestAndPromptFlow(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	router := newMemRouter()
	srv := newMockSSHServer(t, "mobileops", "mobpass", nil, router)
	router.register("10.20.0.8:22", srv.serveConn)

	prevHook := tcpDialHook
	tcpDialHook = func(ctx context.Context, addr string, _ time.Duration) (net.Conn, error) {
		return router.dial(ctx, addr)
	}
	defer func() { tcpDialHook = prevHook }()

	mgr := &BridgeManager{}
	if err := mgr.Init(t.TempDir()); err != nil {
		t.Fatalf("BridgeManager.Init: %v", err)
	}

	// 1. generateSSHKey
	genRaw := mgr.MeshCall(`{"action":"generateSSHKey","comment":"iphone-test"}`)
	var genResp struct {
		OK bool `json:"ok"`
		sshcore.GeneratedKeyPair
	}
	if err := json.Unmarshal([]byte(genRaw), &genResp); err != nil || !genResp.OK {
		t.Fatalf("generateSSHKey failed: raw=%s err=%v", genRaw, err)
	}
	if !strings.HasPrefix(genResp.PublicKey, "ssh-ed25519 ") || !strings.HasPrefix(genResp.Fingerprint, "SHA256:") {
		t.Fatalf("unexpected generated key: %+v", genResp.GeneratedKeyPair)
	}

	// 2. testSSH with pollSSHPrompts + respondSSHPrompt approving unknown host key
	sessionID := "ios-probe-1"
	pollDone := make(chan struct{})
	go func() {
		defer close(pollDone)
		for i := 0; i < 6; i++ {
			pollRaw := mgr.MeshCall(`{"action":"pollSSHPrompts","sessionId":"` + sessionID + `","timeoutMs":500}`)
			var pr struct {
				OK      bool                 `json:"ok"`
				Prompts []sshcore.PromptItem `json:"prompts"`
			}
			if json.Unmarshal([]byte(pollRaw), &pr) == nil && len(pr.Prompts) > 0 {
				for _, item := range pr.Prompts {
					respPayload, _ := json.Marshal(map[string]any{
						"action":   "respondSSHPrompt",
						"promptId": item.PromptID,
						"accepted": true,
						"remember": true,
					})
					_ = mgr.MeshCall(string(respPayload))
				}
				return
			}
		}
	}()

	testReqBytes, _ := json.Marshal(map[string]any{
		"action":          "testSSH",
		"promptSessionId": sessionID,
		"connection": sshcore.ConnectionRequest{
			ServerID:       "ios-srv-1",
			Host:           "10.20.0.8",
			Port:           22,
			Username:       "mobileops",
			AuthMethod:     "password",
			Password:       "mobpass",
			TimeoutSeconds: 10,
		},
	})
	testRaw := mgr.MeshCall(string(testReqBytes))
	<-pollDone

	var report sshcore.ProbeReport
	if err := json.Unmarshal([]byte(testRaw), &report); err != nil {
		t.Fatalf("unmarshal testSSH report: %v (raw=%s)", err, testRaw)
	}
	if !report.OK || !report.Authenticated {
		t.Fatalf("testSSH failed: stage=%s err=%s stages=%+v", report.FailedStage, report.Error, report.Stages)
	}
	if !strings.HasPrefix(report.HostKeyFingerprint, "SHA256:") {
		t.Fatalf("missing host key fingerprint: %+v", report)
	}

	// 3. deploySSHKey (mock server echoes EXEC_OK and exits 0; host key is now already trusted in store!)
	deployReqBytes, _ := json.Marshal(map[string]any{
		"action":    "deploySSHKey",
		"publicKey": genResp.PublicKey,
		"connection": sshcore.ConnectionRequest{
			ServerID:       "ios-srv-1",
			Host:           "10.20.0.8",
			Port:           22,
			Username:       "mobileops",
			AuthMethod:     "password",
			Password:       "mobpass",
			TimeoutSeconds: 10,
		},
	})
	deployRaw := mgr.MeshCall(string(deployReqBytes))
	var deployRes sshcore.DeployKeyResult
	if err := json.Unmarshal([]byte(deployRaw), &deployRes); err != nil || !deployRes.OK {
		t.Fatalf("deploySSHKey failed: err=%v raw=%s", err, deployRaw)
	}
	if deployRes.Fingerprint != genResp.Fingerprint {
		t.Fatalf("deploy fingerprint mismatch: got %s want %s", deployRes.Fingerprint, genResp.Fingerprint)
	}
}

// ============================================================================
// In-Process macOS / MAS Native SSH Engine Tests
// ============================================================================

type inProcMockSSHServer struct {
	hostSigner   ssh.Signer
	expectedUser string
	expectedPass string
	router       *memRouter

	connCount      atomic.Int32
	slowStarts     atomic.Int32
	slowCloses     atomic.Int32
	sftpStarts     atomic.Int32
	sftpCloses     atomic.Int32
	rejectSessions atomic.Bool
	rejectReason   atomic.Uint32

	connMu   sync.Mutex
	lastConn *ssh.ServerConn
}

func newInProcMockSSHServer(t *testing.T, user, pass string, router *memRouter) *inProcMockSSHServer {
	t.Helper()
	hostSigner, _, _ := generateTestEd25519(t, "")
	return &inProcMockSSHServer{
		hostSigner:   hostSigner,
		expectedUser: user,
		expectedPass: pass,
		router:       router,
	}
}

func (s *inProcMockSSHServer) serveConn(raw net.Conn) {
	cfg := &ssh.ServerConfig{
		PasswordCallback: func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
			if c.User() == s.expectedUser && string(pass) == s.expectedPass {
				return nil, nil
			}
			return nil, errors.New("password rejected")
		},
	}
	cfg.AddHostKey(s.hostSigner)

	sc, chans, reqs, err := ssh.NewServerConn(raw, cfg)
	if err != nil {
		_ = raw.Close()
		return
	}
	s.connCount.Add(1)
	s.connMu.Lock()
	s.lastConn = sc
	s.connMu.Unlock()
	defer sc.Close()

	go func() {
		for req := range reqs {
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
		}
	}()

	for newCh := range chans {
		switch newCh.ChannelType() {
		case "direct-tcpip":
			var dPayload struct {
				DestHost   string
				DestPort   uint32
				OriginHost string
				OriginPort uint32
			}
			if err := ssh.Unmarshal(newCh.ExtraData(), &dPayload); err != nil {
				_ = newCh.Reject(ssh.Prohibited, "bad payload")
				continue
			}
			destAddr := fmt.Sprintf("%s:%d", dPayload.DestHost, dPayload.DestPort)
			if s.router == nil {
				_ = newCh.Reject(ssh.ConnectionFailed, "no router")
				continue
			}
			upstream, err := s.router.dial(context.Background(), destAddr)
			if err != nil {
				_ = newCh.Reject(ssh.ConnectionFailed, err.Error())
				continue
			}
			ch, chReqs, err := newCh.Accept()
			if err != nil {
				_ = upstream.Close()
				continue
			}
			go ssh.DiscardRequests(chReqs)
			go func() {
				defer ch.Close()
				defer upstream.Close()
				done := make(chan struct{}, 2)
				go func() { _, _ = io.Copy(upstream, ch); done <- struct{}{} }()
				go func() { _, _ = io.Copy(ch, upstream); done <- struct{}{} }()
				<-done
			}()

		case "session":
			if s.rejectSessions.Load() {
				reason := ssh.RejectionReason(s.rejectReason.Load())
				if reason == 0 {
					reason = ssh.ResourceShortage
				}
				_ = newCh.Reject(reason, "MaxSessions exceeded")
				continue
			}
			ch, chReqs, err := newCh.Accept()
			if err != nil {
				continue
			}
			go s.handleSession(ch, chReqs)

		default:
			_ = newCh.Reject(ssh.UnknownChannelType, "unsupported")
		}
	}
}

func (s *inProcMockSSHServer) handleSession(ch ssh.Channel, reqs <-chan *ssh.Request) {
	for req := range reqs {
		switch req.Type {
		case "subsystem":
			if len(req.Payload) < 4 {
				if req.WantReply {
					_ = req.Reply(false, nil)
				}
				continue
			}
			nameLen := binary.BigEndian.Uint32(req.Payload[:4])
			if uint32(len(req.Payload)) < 4+nameLen {
				if req.WantReply {
					_ = req.Reply(false, nil)
				}
				continue
			}
			subsys := string(req.Payload[4 : 4+nameLen])
			if subsys != "sftp" {
				if req.WantReply {
					_ = req.Reply(false, nil)
				}
				continue
			}
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
			s.sftpStarts.Add(1)
			go func() {
				defer s.sftpCloses.Add(1)
				defer ch.Close()
				srv, err := sftp.NewServer(ch)
				if err != nil {
					return
				}
				defer srv.Close()
				_ = srv.Serve()
			}()

		case "pty-req", "window-change":
			if req.WantReply {
				_ = req.Reply(true, nil)
			}

		case "shell":
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
			go func() {
				defer ch.Close()
				_, _ = ch.Write([]byte("PTY_READY$ "))
				_, _ = io.Copy(io.Discard, ch)
			}()

		case "exec":
			if req.WantReply {
				_ = req.Reply(true, nil)
			}
			go func() {
				scriptBytes, _ := io.ReadAll(ch)
				script := strings.TrimSpace(string(scriptBytes))
				exitCode := uint32(0)

				switch {
				case strings.Contains(script, "STREAM=basic"):
					for i := 0; i < 200; i++ {
						line := fmt.Sprintf("SM2\t{\"kind\":\"basic\",\"sequence\":%d,\"uptime\":100.%d,\"bootID\":\"b1\",\"hostname\":\"mac-test\",\"cpuPercent\":12.5}\n", i, i)
						if _, werr := ch.Write([]byte(line)); werr != nil {
							break
						}
						time.Sleep(25 * time.Millisecond)
					}

				case strings.Contains(script, "STREAM=slow"):
					s.slowStarts.Add(1)
					defer s.slowCloses.Add(1)
					for i := 0; i < 200; i++ {
						line := fmt.Sprintf("SM2\t{\"kind\":\"containers\",\"sequence\":%d,\"uptime\":100.%d,\"bootID\":\"b1\",\"containerList\":[]}\n", i, i)
						if _, werr := ch.Write([]byte(line)); werr != nil {
							break
						}
						time.Sleep(25 * time.Millisecond)
					}

				case strings.Contains(script, "FAIL_CODE=42"):
					_, _ = ch.Write([]byte("partial-out\n"))
					_, _ = ch.Stderr().Write([]byte("remote-stderr-42\n"))
					exitCode = 42

				default:
					_, _ = ch.Write([]byte("EXEC_OK:" + script + "\n"))
				}

				var status [4]byte
				binary.BigEndian.PutUint32(status[:], exitCode)
				_, _ = ch.SendRequest("exit-status", false, status[:])
				_ = ch.Close()
			}()

		default:
			if req.WantReply {
				_ = req.Reply(false, nil)
			}
		}
	}
}

func startPromptAutoApprover(mgr *BridgeManager, sessionID string) (stop func()) {
	done := make(chan struct{})
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		for {
			select {
			case <-done:
				return
			default:
			}
			pollRaw := mgr.MeshCall(`{"action":"pollSSHPrompts","sessionId":"` + sessionID + `","timeoutMs":200}`)
			var pr struct {
				OK      bool                 `json:"ok"`
				Prompts []sshcore.PromptItem `json:"prompts"`
			}
			if json.Unmarshal([]byte(pollRaw), &pr) == nil && len(pr.Prompts) > 0 {
				for _, item := range pr.Prompts {
					respPayload, _ := json.Marshal(map[string]any{
						"action":   "respondSSHPrompt",
						"promptId": item.PromptID,
						"accepted": true,
						"remember": true,
					})
					_ = mgr.MeshCall(string(respPayload))
				}
			}
		}
	}()
	return func() {
		close(done)
		wg.Wait()
	}
}

func TestInProcessCollectorSetCollectorDetailLiveToggle(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	router := newMemRouter()
	srv := newInProcMockSSHServer(t, "ops", "secret123", router)
	router.register("10.30.0.10:22", srv.serveConn)

	prevHook := tcpDialHook
	tcpDialHook = func(ctx context.Context, addr string, _ time.Duration) (net.Conn, error) {
		return router.dial(ctx, addr)
	}
	defer func() { tcpDialHook = prevHook }()

	mgr := &BridgeManager{}
	if err := mgr.Init(t.TempDir()); err != nil {
		t.Fatalf("Init: %v", err)
	}
	defer mgr.sshPool().Close()

	// Unknown handle returns false
	if mgr.SetCollectorDetail(999999, true) {
		t.Fatal("expected SetCollectorDetail on unknown handle to return false")
	}

	promptSID := "col-detail-1"
	stopApprover := startPromptAutoApprover(mgr, promptSID)
	defer stopApprover()

	detailInit := false
	reqBytes, _ := json.Marshal(CollectorStartRequest{
		Connection: &sshcore.ConnectionRequest{
			ServerID:       "mac-col-1",
			Host:           "10.30.0.10",
			Port:           22,
			Username:       "ops",
			AuthMethod:     "password",
			Password:       "secret123",
			TimeoutSeconds: 10,
		},
		Basic:                 "STREAM=basic",
		Slow:                  "STREAM=slow",
		DetailInitiallyActive: &detailInit,
		PromptSessionID:       promptSID,
	})
	handle := mgr.StartCollector(string(reqBytes))
	defer mgr.StopCollector(handle)

	// 1. Wait for basic frames while detail is initially false -> zero slow frames!
	gotBasic := false
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) && !gotBasic {
		raw := mgr.PollCollector(handle, 200)
		var poll CollectorPollResponse
		if err := json.Unmarshal([]byte(raw), &poll); err != nil {
			t.Fatalf("unmarshal poll: %v", err)
		}
		if poll.State == "error" {
			t.Fatalf("collector error: %s", poll.Error)
		}
		for _, line := range poll.Lines {
			if strings.Contains(line, `"kind":"basic"`) {
				gotBasic = true
			}
			if strings.Contains(line, `"kind":"containers"`) {
				t.Fatalf("received slow frame while detailInitiallyActive=false: %s", line)
			}
		}
	}
	if !gotBasic {
		t.Fatal("timed out waiting for basic SM2 frame")
	}
	if srv.slowStarts.Load() != 0 {
		t.Fatalf("expected 0 slow starts while hibernated, got %d", srv.slowStarts.Load())
	}

	// 2. Wake slow channel live -> slow frames arrive on the SAME pooled SSH transport!
	if !mgr.SetCollectorDetail(handle, true) {
		t.Fatal("SetCollectorDetail(true) returned false")
	}
	gotSlow := false
	deadline = time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) && !gotSlow {
		raw := mgr.PollCollector(handle, 200)
		var poll CollectorPollResponse
		_ = json.Unmarshal([]byte(raw), &poll)
		for _, line := range poll.Lines {
			if strings.Contains(line, `"kind":"containers"`) {
				gotSlow = true
			}
		}
	}
	if !gotSlow || srv.slowStarts.Load() != 1 {
		t.Fatalf("expected slow frames after SetCollectorDetail(true); gotSlow=%v starts=%d", gotSlow, srv.slowStarts.Load())
	}
	if srv.connCount.Load() != 1 {
		t.Fatalf("expected slow channel multiplexed on 1 pooled SSH connection, got %d connections", srv.connCount.Load())
	}

	// 3. Hibernate slow channel live -> server closes slow session cleanly!
	if !mgr.SetCollectorDetail(handle, false) {
		t.Fatal("SetCollectorDetail(false) returned false")
	}
	deadline = time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) && srv.slowCloses.Load() < 1 {
		time.Sleep(20 * time.Millisecond)
	}
	if srv.slowCloses.Load() < 1 {
		t.Fatalf("expected slow session to close after SetCollectorDetail(false), closes=%d", srv.slowCloses.Load())
	}

	// 4. Re-wake slow channel live -> starts a second multiplexed slow session on the same connection!
	if !mgr.SetCollectorDetail(handle, true) {
		t.Fatal("SetCollectorDetail(true) second wake returned false")
	}
	deadline = time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) && srv.slowStarts.Load() < 2 {
		time.Sleep(20 * time.Millisecond)
	}
	if srv.slowStarts.Load() < 2 {
		t.Fatalf("expected second slow session after re-enabling detail, starts=%d", srv.slowStarts.Load())
	}
	if srv.connCount.Load() != 1 {
		t.Fatalf("expected still 1 pooled SSH connection, got %d", srv.connCount.Load())
	}
}

func TestInProcessExecScriptAndOpenSFTPFDOverSocketpair(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	router := newMemRouter()
	srv := newInProcMockSSHServer(t, "macops", "macpass", router)
	router.register("10.30.0.11:22", srv.serveConn)

	prevHook := tcpDialHook
	tcpDialHook = func(ctx context.Context, addr string, _ time.Duration) (net.Conn, error) {
		return router.dial(ctx, addr)
	}
	defer func() { tcpDialHook = prevHook }()

	mgr := &BridgeManager{}
	if err := mgr.Init(t.TempDir()); err != nil {
		t.Fatalf("Init: %v", err)
	}
	defer mgr.sshPool().Close()

	promptSID := "exec-sftp-1"
	stopApprover := startPromptAutoApprover(mgr, promptSID)
	defer stopApprover()

	connReq := sshcore.ConnectionRequest{
		ServerID:       "mac-exec-sftp-1",
		Host:           "10.30.0.11",
		Port:           22,
		Username:       "macops",
		AuthMethod:     "password",
		Password:       "macpass",
		TimeoutSeconds: 10,
	}

	// 1. ExecScript success (exit 0)
	execReq, _ := json.Marshal(map[string]any{
		"connection":      connReq,
		"script":          "uname -srm",
		"promptSessionId": promptSID,
		"timeoutSeconds":  10,
	})
	var execResp ExecScriptResponse
	if err := json.Unmarshal([]byte(mgr.ExecScript(string(execReq))), &execResp); err != nil {
		t.Fatalf("unmarshal ExecScript: %v", err)
	}
	if !execResp.OK || execResp.ExitCode != 0 || !strings.Contains(execResp.Stdout, "EXEC_OK:uname -srm") {
		t.Fatalf("unexpected ExecScript success response: %+v", execResp)
	}

	// 2. ExecScript non-zero exit code preserves stdout/stderr/exitCode
	failReq, _ := json.Marshal(map[string]any{
		"connection": connReq,
		"script":     "FAIL_CODE=42",
	})
	var failResp ExecScriptResponse
	if err := json.Unmarshal([]byte(mgr.ExecScript(string(failReq))), &failResp); err != nil {
		t.Fatalf("unmarshal non-zero ExecScript: %v", err)
	}
	if !failResp.OK || failResp.ExitCode != 42 || !strings.Contains(failResp.Stderr, "remote-stderr-42") || !strings.Contains(failResp.Stdout, "partial-out") {
		t.Fatalf("unexpected non-zero ExecScript response: %+v", failResp)
	}

	// 3. ExecScript transport error returns ok=false
	badReq, _ := json.Marshal(map[string]any{
		"connection": sshcore.ConnectionRequest{
			ServerID:       "unreachable",
			Host:           "10.30.0.250",
			Port:           22,
			Username:       "macops",
			AuthMethod:     "password",
			Password:       "macpass",
			TimeoutSeconds: 5,
		},
		"script": "echo hi",
	})
	var badResp ExecScriptResponse
	_ = json.Unmarshal([]byte(mgr.ExecScript(string(badReq))), &badResp)
	if badResp.OK || badResp.Error == "" {
		t.Fatalf("expected failed ExecScript for unreachable host, got %+v", badResp)
	}

	// 4. OpenSFTPFD over real POSIX socketpair + real github.com/pkg/sftp server on dedicated "bulk" PoolLane
	// (shared with ExecScript so background scripts & SFTP stay off PoolLaneInteractive, and pooled across SFTP handles!)
	sftpReq, _ := json.Marshal(map[string]any{
		"connection": connReq,
	})
	peerFD, err := mgr.OpenSFTPFD(string(sftpReq))
	if err != nil || peerFD < 0 {
		t.Fatalf("OpenSFTPFD failed: fd=%d err=%v", peerFD, err)
	}
	if srv.connCount.Load() != 1 {
		t.Fatalf("expected OpenSFTPFD to reuse ExecScript's bulk PoolLane connection (total 1), got %d", srv.connCount.Load())
	}
	peerFD2, err2 := mgr.OpenSFTPFD(string(sftpReq))
	if err2 != nil || peerFD2 < 0 {
		t.Fatalf("second OpenSFTPFD failed: fd=%d err=%v", peerFD2, err2)
	}
	_ = syscall.Close(int(peerFD2))
	if srv.connCount.Load() != 1 {
		t.Fatalf("expected second OpenSFTPFD to reuse pooled bulk SSH connection (total 1), got %d", srv.connCount.Load())
	}
	// Interactive acquire must still open a dedicated PoolLaneInteractive connection isolated from bulk.
	intPC, intErr := mgr.sshPool().Acquire(context.Background(), connReq, mgr.sshDialOptions(mgr.getEngineOrNil(), connReq, promptSID))
	if intErr != nil {
		t.Fatalf("interactive Acquire failed: %v", intErr)
	}
	if intPC.Lane() != sshcore.PoolLaneInteractive {
		intPC.Release()
		t.Fatalf("expected interactive lane, got %q", intPC.Lane())
	}
	intPC.Release()
	if srv.connCount.Load() != 2 {
		t.Fatalf("expected interactive acquire to open separate connection (total 2), got %d", srv.connCount.Load())
	}

	peerFile := os.NewFile(uintptr(peerFD), "swift-sftp-peer")
	// Send real SFTP v3 SSH_FXP_INIT packet: length=5 (uint32 BE), type=1 (INIT), version=3 (uint32 BE)
	initPkt := []byte{0, 0, 0, 5, 1, 0, 0, 0, 3}
	if _, err := peerFile.Write(initPkt); err != nil {
		_ = peerFile.Close()
		t.Fatalf("write SSH_FXP_INIT to socketpair fd: %v", err)
	}

	var lenHdr [4]byte
	if _, err := io.ReadFull(peerFile, lenHdr[:]); err != nil {
		_ = peerFile.Close()
		t.Fatalf("read SSH_FXP_VERSION length header: %v", err)
	}
	pktLen := binary.BigEndian.Uint32(lenHdr[:])
	if pktLen < 5 || pktLen > 64*1024 {
		_ = peerFile.Close()
		t.Fatalf("unexpected SFTP response packet length: %d", pktLen)
	}
	payload := make([]byte, pktLen)
	if _, err := io.ReadFull(peerFile, payload); err != nil {
		_ = peerFile.Close()
		t.Fatalf("read SSH_FXP_VERSION payload: %v", err)
	}
	// Type 2 = SSH_FXP_VERSION, version 3
	if payload[0] != 2 || binary.BigEndian.Uint32(payload[1:5]) != 3 {
		_ = peerFile.Close()
		t.Fatalf("unexpected SFTP handshake reply: type=%d version=%d", payload[0], binary.BigEndian.Uint32(payload[1:5]))
	}

	// Closing peer FD must cleanly close the remote SFTP subsystem session with zero leak!
	if err := peerFile.Close(); err != nil {
		t.Fatalf("close peerFile: %v", err)
	}
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) && srv.sftpCloses.Load() < 1 {
		time.Sleep(20 * time.Millisecond)
	}
	if srv.sftpCloses.Load() < 1 {
		t.Fatalf("expected remote SFTP session to close cleanly after peer FD closed, closes=%d", srv.sftpCloses.Load())
	}

	// 5. OpenSFTPFD error path
	if badFD, berr := mgr.OpenSFTPFD(`{"connection":{"host":"10.30.0.250","port":22,"username":"ops","authMethod":"password","password":"x"}}`); badFD >= 0 || berr == nil {
		t.Fatalf("expected OpenSFTPFD failure for unreachable host, got fd=%d err=%v", badFD, berr)
	}
}

type memTestListener struct {
	addr   net.Addr
	accept chan net.Conn
	closed chan struct{}
	once   sync.Once
}

func newMemTestListener(addr string) *memTestListener {
	return &memTestListener{
		addr:   meshVirtualAddr(addr),
		accept: make(chan net.Conn, 8),
		closed: make(chan struct{}),
	}
}

func (l *memTestListener) Accept() (net.Conn, error) {
	select {
	case c := <-l.accept:
		return c, nil
	case <-l.closed:
		return nil, net.ErrClosed
	}
}

func (l *memTestListener) Close() error {
	l.once.Do(func() { close(l.closed) })
	return nil
}

func (l *memTestListener) Addr() net.Addr { return l.addr }

func (l *memTestListener) dialInMemory() (net.Conn, error) {
	c1, c2 := newBufferedConnPair("local-client", l.addr.String())
	select {
	case <-l.closed:
		_ = c1.Close()
		_ = c2.Close()
		return nil, net.ErrClosed
	case l.accept <- c2:
		return c1, nil
	}
}

func TestInProcessMeshCallRTTPortForwardsDisconnectResetKnownHostAndSandboxPolicy(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	router := newMemRouter()
	srv := newInProcMockSSHServer(t, "ops", "pass99", router)
	router.register("10.30.0.12:22", srv.serveConn)

	// Register a mock backend reachable only via SSH direct-tcpip port forwarding!
	router.register("10.30.0.99:8080", func(c net.Conn) {
		defer c.Close()
		buf := make([]byte, 64)
		n, err := c.Read(buf)
		if err == nil && n > 0 {
			_, _ = c.Write(append([]byte("FWD:"), buf[:n]...))
		}
	})

	prevHook := tcpDialHook
	tcpDialHook = func(ctx context.Context, addr string, _ time.Duration) (net.Conn, error) {
		return router.dial(ctx, addr)
	}
	defer func() { tcpDialHook = prevHook }()

	stateDir := t.TempDir()
	khPath := filepath.Join(stateDir, "known_hosts")

	mgr := &BridgeManager{}
	if err := mgr.Init(stateDir); err != nil {
		t.Fatalf("Init: %v", err)
	}
	defer mgr.sshPool().Close()
	defer mgr.sshForwards().CloseAll()

	var memLn *memTestListener
	mgr.sshForwards().LocalListen = func(_, addr string) (net.Listener, error) {
		memLn = newMemTestListener("127.0.0.1:41080")
		return memLn, nil
	}

	// Warm pooled connection & persist host key into unified conn.FileTrustStore (OpenSSH known_hosts file).
	promptSID := "ops-full-1"
	stopApprover := startPromptAutoApprover(mgr, promptSID)
	connReq := sshcore.ConnectionRequest{
		ServerID:       "srv-full-1",
		Host:           "10.30.0.12",
		Port:           22,
		Username:       "ops",
		AuthMethod:     "password",
		Password:       "pass99",
		KnownHostsPath: khPath,
		TimeoutSeconds: 10,
	}
	execReq, _ := json.Marshal(map[string]any{
		"connection":      connReq,
		"script":          "echo warm",
		"promptSessionId": promptSID,
	})
	var execResp ExecScriptResponse
	_ = json.Unmarshal([]byte(mgr.ExecScript(string(execReq))), &execResp)
	stopApprover()
	if !execResp.OK || execResp.ExitCode != 0 {
		t.Fatalf("warm ExecScript failed: %+v", execResp)
	}

	// 1. measureSSHRTT on active pooled server
	rttRaw := mgr.MeshCall(`{"action":"measureSSHRTT","serverId":"srv-full-1","timeoutMs":3000}`)
	var rttResp struct {
		OK       bool   `json:"ok"`
		ServerID string `json:"serverId"`
		RTTMs    int64  `json:"rttMs"`
		Error    string `json:"error"`
	}
	if err := json.Unmarshal([]byte(rttRaw), &rttResp); err != nil || !rttResp.OK || rttResp.ServerID != "srv-full-1" {
		t.Fatalf("measureSSHRTT failed: raw=%s err=%v", rttRaw, err)
	}

	// 2. syncPortForwards + real TCP forward traffic + listPortForwards
	syncReq, _ := json.Marshal(map[string]any{
		"action":   "syncPortForwards",
		"serverId": "srv-full-1",
		"rules": []sshcore.PortForwardRule{
			{
				ID:         "rule-http",
				Enabled:    true,
				Label:      "Internal HTTP",
				Kind:       sshcore.ForwardKindLocal,
				BindHost:   "127.0.0.1",
				BindPort:   0,
				TargetHost: "10.30.0.99",
				TargetPort: 8080,
			},
		},
	})
	syncRaw := mgr.MeshCall(string(syncReq))
	var syncResp struct {
		OK       bool                        `json:"ok"`
		ServerID string                      `json:"serverId"`
		Statuses []sshcore.PortForwardStatus `json:"statuses"`
		Error    string                      `json:"error"`
	}
	if err := json.Unmarshal([]byte(syncRaw), &syncResp); err != nil || !syncResp.OK || len(syncResp.Statuses) != 1 {
		t.Fatalf("syncPortForwards failed: raw=%s err=%v", syncRaw, err)
	}
	if syncResp.Statuses[0].State != sshcore.ForwardStateActive || syncResp.Statuses[0].BoundAddress == "" || memLn == nil {
		t.Fatalf("expected active forward with bound address, got %+v", syncResp.Statuses[0])
	}

	// Dial forwarded local port (in-memory listener) and verify echo through SSH direct-tcpip!
	fwdConn, err := memLn.dialInMemory()
	if err != nil {
		t.Fatalf("dial local forward: %v", err)
	}
	_, _ = fwdConn.Write([]byte("ping"))
	reply := make([]byte, 8)
	n, rerr := fwdConn.Read(reply)
	_ = fwdConn.Close()
	if rerr != nil || string(reply[:n]) != "FWD:ping" {
		t.Fatalf("forward echo mismatch: got %q err=%v", string(reply[:n]), rerr)
	}

	// listPortForwards
	listFwdRaw := mgr.MeshCall(`{"action":"listPortForwards","serverId":"srv-full-1"}`)
	var listFwdResp struct {
		OK       bool                        `json:"ok"`
		ServerID string                      `json:"serverId"`
		Statuses []sshcore.PortForwardStatus `json:"statuses"`
	}
	if err := json.Unmarshal([]byte(listFwdRaw), &listFwdResp); err != nil || !listFwdResp.OK || len(listFwdResp.Statuses) != 1 {
		t.Fatalf("listPortForwards failed: raw=%s err=%v", listFwdRaw, err)
	}

	// 3. disconnectSSH tears down forwards and pooled transport
	discRaw := mgr.MeshCall(`{"action":"disconnectSSH","serverId":"srv-full-1"}`)
	var discResp struct {
		OK     bool `json:"ok"`
		Closed int  `json:"closed"`
	}
	if err := json.Unmarshal([]byte(discRaw), &discResp); err != nil || !discResp.OK || discResp.Closed < 1 {
		t.Fatalf("disconnectSSH failed: raw=%s err=%v", discRaw, err)
	}

	// After disconnect, measureSSHRTT must report ok=false and listPortForwards must be empty
	rttAfterRaw := mgr.MeshCall(`{"action":"measureSSHRTT","serverId":"srv-full-1"}`)
	var rttAfter struct {
		OK bool `json:"ok"`
	}
	_ = json.Unmarshal([]byte(rttAfterRaw), &rttAfter)
	if rttAfter.OK {
		t.Fatalf("expected measureSSHRTT ok=false after disconnectSSH, got %s", rttAfterRaw)
	}
	listAfterRaw := mgr.MeshCall(`{"action":"listPortForwards","serverId":"srv-full-1"}`)
	var listAfter struct {
		OK       bool                        `json:"ok"`
		Statuses []sshcore.PortForwardStatus `json:"statuses"`
	}
	_ = json.Unmarshal([]byte(listAfterRaw), &listAfter)
	if !listAfter.OK || len(listAfter.Statuses) != 0 {
		t.Fatalf("expected 0 port forwards after disconnectSSH, got %s", listAfterRaw)
	}

	// 4. listKnownHosts + resetKnownHost (unified FileTrustStore: removes plain pin, lists & preserves hashed |1| entry per P1-00 §8 Q14)
	listKHRaw := mgr.MeshCall(`{"action":"listKnownHosts"}`)
	var listKHResp struct {
		OK      bool              `json:"ok"`
		Entries []conn.TrustEntry `json:"entries"`
	}
	if err := json.Unmarshal([]byte(listKHRaw), &listKHResp); err != nil || !listKHResp.OK || len(listKHResp.Entries) != 1 {
		t.Fatalf("listKnownHosts expected 1 entry, got raw=%s err=%v", listKHRaw, err)
	}

	// Also append an OpenSSH |1| hashed line for 10.30.0.12 + an unrelated host line that must survive!
	salt := []byte("01234567890123456789")
	mac := hmac.New(sha1.New, salt)
	_, _ = mac.Write([]byte("10.30.0.12"))
	hashedToken := "|1|" + base64.StdEncoding.EncodeToString(salt) + "|" + base64.StdEncoding.EncodeToString(mac.Sum(nil))
	extraLines := knownhosts.Line([]string{hashedToken}, srv.hostSigner.PublicKey()) + "\n" +
		knownhosts.Line([]string{"keep.example.com"}, srv.hostSigner.PublicKey()) + "\n"
	existingKH, _ := os.ReadFile(khPath)
	if err := os.WriteFile(khPath, append(existingKH, []byte(extraLines)...), 0o600); err != nil {
		t.Fatalf("write known_hosts test lines: %v", err)
	}

	resetRaw := mgr.MeshCall(`{"action":"resetKnownHost","host":"10.30.0.12","port":22}`)
	var resetResp struct {
		OK      bool `json:"ok"`
		Removed int  `json:"removed"`
	}
	if err := json.Unmarshal([]byte(resetRaw), &resetResp); err != nil || !resetResp.OK || resetResp.Removed != 1 {
		t.Fatalf("resetKnownHost expected 1 plain entry removed, got raw=%s err=%v", resetRaw, err)
	}

	// listKnownHosts must list the preserved hashed entry (hashed: true, host: "(hashed)") and keep.example.com,
	// with no plain 10.30.0.12 entry remaining.
	listKHRaw2 := mgr.MeshCall(`{"action":"listKnownHosts"}`)
	var listKHResp2 struct {
		OK      bool              `json:"ok"`
		Entries []conn.TrustEntry `json:"entries"`
	}
	if err := json.Unmarshal([]byte(listKHRaw2), &listKHResp2); err != nil || !listKHResp2.OK {
		t.Fatalf("listKnownHosts after reset failed: raw=%s err=%v", listKHRaw2, err)
	}
	var sawHashed, sawKeep bool
	for _, entry := range listKHResp2.Entries {
		if entry.Host == "10.30.0.12" {
			t.Fatalf("plain 10.30.0.12 entry should have been removed, got %+v", listKHResp2.Entries)
		}
		if entry.Hashed && entry.Host == "(hashed)" {
			sawHashed = true
		}
		if !entry.Hashed && entry.Host == "keep.example.com" {
			sawKeep = true
		}
	}
	if !sawHashed || !sawKeep || len(listKHResp2.Entries) != 2 {
		t.Fatalf("expected preserved hashed entry + keep.example.com, got %+v", listKHResp2.Entries)
	}

	// Resetting again when only the hashed |1| entry remains must report ok=false (non-deletable per P1-00 §8 Q14).
	resetAgainRaw := mgr.MeshCall(`{"action":"resetKnownHost","host":"10.30.0.12","port":22}`)
	var resetAgain struct {
		OK    bool   `json:"ok"`
		Error string `json:"error"`
	}
	if err := json.Unmarshal([]byte(resetAgainRaw), &resetAgain); err != nil || resetAgain.OK {
		t.Fatalf("expected ok=false when only hashed entry matches, got raw=%s err=%v", resetAgainRaw, err)
	}

	// known_hosts file must have removed the plain 10.30.0.12 line while preserving the hashed |1| line and keep.example.com!
	afterKH, err := os.ReadFile(khPath)
	if err != nil {
		t.Fatalf("read known_hosts after reset: %v", err)
	}
	if strings.Contains(string(afterKH), "10.30.0.12") {
		t.Fatalf("resetKnownHost left plain target entry in known_hosts:\n%s", string(afterKH))
	}
	if !strings.Contains(string(afterKH), hashedToken) {
		t.Fatalf("resetKnownHost should preserve hashed |1| entry per P1-00 §8 Q14:\n%s", string(afterKH))
	}
	if !strings.Contains(string(afterKH), "keep.example.com") {
		t.Fatalf("resetKnownHost accidentally removed unrelated host:\n%s", string(afterKH))
	}

	// 5. Sandboxed in-process bridge keeps AllowHostPTY disabled by default
	ctrlRaw := mgr.MeshCall(`{"action":"meshControl","method":"GET","path":"/v1/status"}`)
	var ctrlResp struct {
		OK         bool               `json:"ok"`
		StatusCode int                `json:"statusCode"`
		Body       proto.DaemonStatus `json:"body"`
		Error      string             `json:"error"`
	}
	if err := json.Unmarshal([]byte(ctrlRaw), &ctrlResp); err != nil || !ctrlResp.OK || ctrlResp.StatusCode != 200 {
		t.Fatalf("meshControl /v1/status failed: raw=%s err=%v", ctrlRaw, err)
	}
	if ctrlResp.Body.SelfPolicy.AllowHostPTY {
		t.Fatal("expected AllowHostPTY to be disabled by default on macOS sandboxed in-process bridge")
	}

	// 6. meshControl accepts JSON-string-encoded request bodies (exact Swift InProcessSSHClient wire shape)
	strBodyReq, _ := json.Marshal(map[string]any{
		"action": "meshControl",
		"method": "PUT",
		"path":   "/v1/self-policy",
		"body":   `{"allowHostMetrics":false,"allowHostPty":false,"actAsConnector":false}`,
	})
	putRaw := mgr.MeshCall(string(strBodyReq))
	var putResp struct {
		OK         bool               `json:"ok"`
		StatusCode int                `json:"statusCode"`
		Body       proto.DaemonStatus `json:"body"`
		Error      string             `json:"error"`
	}
	if err := json.Unmarshal([]byte(putRaw), &putResp); err != nil || !putResp.OK || putResp.StatusCode != 200 {
		t.Fatalf("meshControl PUT /v1/self-policy with string body failed: raw=%s err=%v", putRaw, err)
	}
	// Cleanly close embedded daemon
	if eng := mgr.getEngineOrNil(); eng != nil {
		_ = eng.Close()
	}
}

func TestInProcessMonitorAndExecScriptUseBulkLaneIsolatedFromInteractivePTY(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	router := newMemRouter()
	srv := newInProcMockSSHServer(t, "ops", "secret", router)
	router.register("10.30.0.21:22", srv.serveConn)

	prevHook := tcpDialHook
	tcpDialHook = func(ctx context.Context, addr string, _ time.Duration) (net.Conn, error) {
		return router.dial(ctx, addr)
	}
	defer func() { tcpDialHook = prevHook }()

	mgr := &BridgeManager{}
	if err := mgr.Init(t.TempDir()); err != nil {
		t.Fatalf("Init: %v", err)
	}
	defer mgr.sshPool().Close()

	promptSID := "lane-iso-1"
	stopApprover := startPromptAutoApprover(mgr, promptSID)
	defer stopApprover()

	connReq := sshcore.ConnectionRequest{
		ServerID:       "srv-lane-iso",
		Host:           "10.30.0.21",
		Port:           22,
		Username:       "ops",
		AuthMethod:     "password",
		Password:       "secret",
		TimeoutSeconds: 10,
	}

	// 1. StartCollector (req.Connection path) defaults to PoolLaneBulk.
	detailOff := false
	colReq, _ := json.Marshal(CollectorStartRequest{
		Connection:            &connReq,
		Basic:                 "STREAM=basic",
		DetailInitiallyActive: &detailOff,
		PromptSessionID:       promptSID,
	})
	colHandle := mgr.StartCollector(string(colReq))
	defer mgr.StopCollector(colHandle)

	gotBasic := false
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) && !gotBasic {
		var poll CollectorPollResponse
		_ = json.Unmarshal([]byte(mgr.PollCollector(colHandle, 200)), &poll)
		if poll.State == "error" {
			t.Fatalf("collector error: %s", poll.Error)
		}
		for _, line := range poll.Lines {
			if strings.Contains(line, `"kind":"basic"`) {
				gotBasic = true
			}
		}
	}
	if !gotBasic {
		t.Fatal("timed out waiting for basic frame on bulk lane")
	}
	if active, ok := mgr.sshPool().ActiveClient("srv-lane-iso"); !ok {
		t.Fatal("expected active pooled client after StartCollector")
	} else {
		lane := active.Lane()
		active.Release()
		if lane != sshcore.PoolLaneBulk {
			t.Fatalf("expected StartCollector to acquire bulk lane, got %q", lane)
		}
	}
	if srv.connCount.Load() != 1 {
		t.Fatalf("expected 1 bulk connection after StartCollector, got %d", srv.connCount.Load())
	}

	// 2. ExecScript shares the exact same PoolLaneBulk connection (connCount stays 1).
	execReq, _ := json.Marshal(map[string]any{
		"connection": connReq,
		"script":     "whoami",
	})
	var execResp ExecScriptResponse
	if err := json.Unmarshal([]byte(mgr.ExecScript(string(execReq))), &execResp); err != nil || !execResp.OK {
		t.Fatalf("ExecScript failed: err=%v resp=%+v", err, execResp)
	}
	if srv.connCount.Load() != 1 {
		t.Fatalf("expected ExecScript to reuse collector bulk connection (total 1), got %d", srv.connCount.Load())
	}

	// 3. OpenTerminal opens a dedicated PoolLaneInteractive connection (connCount becomes 2)
	// and reuses the trusted host key without prompting again.
	termReq, _ := json.Marshal(TerminalOpenRequest{
		Connection: &connReq,
		Cols:       100,
		Rows:       30,
		Term:       "xterm-256color",
	})
	termHandle := mgr.OpenTerminal(string(termReq))
	defer mgr.CloseTerminal(termHandle)

	gotConnected := false
	deadline = time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) && !gotConnected {
		kind, _, metaJSON := mgr.ReadTerminal(termHandle, 200)
		if kind == 2 {
			var ev TerminalMetaEvent
			_ = json.Unmarshal([]byte(metaJSON), &ev)
			if ev.State == "error" {
				t.Fatalf("OpenTerminal error: %s", ev.Error)
			}
			if ev.State == "connected" {
				gotConnected = true
			}
		}
	}
	if !gotConnected {
		t.Fatal("timed out waiting for interactive terminal connected event")
	}
	if srv.connCount.Load() != 2 {
		t.Fatalf("expected OpenTerminal to open separate interactive connection (total 2), got %d", srv.connCount.Load())
	}
	if active, ok := mgr.sshPool().ActiveClient("srv-lane-iso"); !ok {
		t.Fatal("expected active client")
	} else {
		lane := active.Lane()
		active.Release()
		if lane != sshcore.PoolLaneInteractive {
			t.Fatalf("expected ActiveClient to prefer interactive lane when both exist, got %q", lane)
		}
	}

	// 4. Legacy/iOS req.SSH collector branch also defaults to PoolLaneBulk (reuses bulk conn, total stays 2).
	iosColReq, _ := json.Marshal(CollectorStartRequest{
		Transport: "direct",
		SSH: SSHConnectConfig{
			Identifier:     "srv-lane-iso",
			Host:           "10.30.0.21",
			Port:           22,
			TimeoutSeconds: 10,
			Transport:      "direct",
			Auth: SSHAuthConfig{
				Method:   "password",
				Username: "ops",
				Password: "secret",
			},
		},
		Basic:                 "STREAM=basic",
		DetailInitiallyActive: &detailOff,
	})
	iosHandle := mgr.StartCollector(string(iosColReq))
	defer mgr.StopCollector(iosHandle)

	gotIOSBasic := false
	deadline = time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) && !gotIOSBasic {
		var poll CollectorPollResponse
		_ = json.Unmarshal([]byte(mgr.PollCollector(iosHandle, 200)), &poll)
		if poll.State == "error" {
			t.Fatalf("iOS req.SSH collector error: %s", poll.Error)
		}
		for _, line := range poll.Lines {
			if strings.Contains(line, `"kind":"basic"`) {
				gotIOSBasic = true
			}
		}
	}
	if !gotIOSBasic {
		t.Fatal("timed out waiting for req.SSH collector basic frame")
	}
	if srv.connCount.Load() != 2 {
		t.Fatalf("expected req.SSH collector to reuse existing bulk connection (total 2), got %d", srv.connCount.Load())
	}
}

func TestExecScriptOpenChannelErrorDoesNotInvalidateLivePooledClient(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	router := newMemRouter()
	srv := newInProcMockSSHServer(t, "ops", "secret", router)
	router.register("10.30.0.22:22", srv.serveConn)

	prevHook := tcpDialHook
	tcpDialHook = func(ctx context.Context, addr string, _ time.Duration) (net.Conn, error) {
		return router.dial(ctx, addr)
	}
	defer func() { tcpDialHook = prevHook }()

	mgr := &BridgeManager{}
	if err := mgr.Init(t.TempDir()); err != nil {
		t.Fatalf("Init: %v", err)
	}
	defer mgr.sshPool().Close()

	promptSID := "openchan-1"
	stopApprover := startPromptAutoApprover(mgr, promptSID)
	defer stopApprover()

	connReq := sshcore.ConnectionRequest{
		ServerID:       "srv-openchan",
		Host:           "10.30.0.22",
		Port:           22,
		Username:       "ops",
		AuthMethod:     "password",
		Password:       "secret",
		TimeoutSeconds: 10,
	}

	// 1. Warm the bulk pooled connection and hold a sibling ref to observe liveness directly.
	warmReq, _ := json.Marshal(map[string]any{
		"connection":      connReq,
		"script":          "echo warm",
		"promptSessionId": promptSID,
	})
	var warmResp ExecScriptResponse
	if err := json.Unmarshal([]byte(mgr.ExecScript(string(warmReq))), &warmResp); err != nil || !warmResp.OK {
		t.Fatalf("warm ExecScript failed: err=%v resp=%+v", err, warmResp)
	}
	bulkPC, ok := mgr.sshPool().ActiveClient("srv-openchan")
	if !ok {
		t.Fatal("expected active bulk pooled client")
	}
	defer bulkPC.Release()

	// 2. Reject session channel opens with ssh.ResourceShortage (MaxSessions) and ssh.Prohibited.
	for _, reason := range []ssh.RejectionReason{ssh.ResourceShortage, ssh.Prohibited} {
		srv.rejectReason.Store(uint32(reason))
		srv.rejectSessions.Store(true)

		var rejResp ExecScriptResponse
		_ = json.Unmarshal([]byte(mgr.ExecScript(string(warmReq))), &rejResp)
		if rejResp.OK || rejResp.Error == "" {
			t.Fatalf("expected ExecScript rejection for reason=%v, got %+v", reason, rejResp)
		}
		if !bulkPC.IsAlive() {
			t.Fatalf("ExecScript invalidated live pooled *ssh.Client on OpenChannelError reason=%v", reason)
		}
		if mgr.sshPool().ActiveCount() != 1 {
			t.Fatalf("expected pooled client kept in pool (ActiveCount=1), got %d", mgr.sshPool().ActiveCount())
		}
	}

	// 3. Clearing rejection lets the next ExecScript succeed on the SAME underlying TCP connection.
	srv.rejectSessions.Store(false)
	var afterResp ExecScriptResponse
	if err := json.Unmarshal([]byte(mgr.ExecScript(string(warmReq))), &afterResp); err != nil || !afterResp.OK {
		t.Fatalf("ExecScript after transient MaxSessions failed: err=%v resp=%+v", err, afterResp)
	}
	if srv.connCount.Load() != 1 {
		t.Fatalf("expected same SSH connection reused after OpenChannelError (connCount=1), got %d", srv.connCount.Load())
	}

	// 4. Verify shouldInvalidateOnSessionError classifier for genuine transport failures vs OpenChannelError.
	if shouldInvalidateOnSessionError(bulkPC, &ssh.OpenChannelError{Reason: ssh.ResourceShortage, Message: "eof in message"}) {
		t.Fatal("OpenChannelError must never trigger invalidation regardless of Message text")
	}
	for _, deadErr := range []error{
		io.EOF,
		io.ErrUnexpectedEOF,
		io.ErrClosedPipe,
		net.ErrClosed,
		&net.OpError{Op: "write", Net: "tcp", Err: errors.New("broken pipe")},
		errors.New("ssh: disconnect, reason 11: bye"),
	} {
		if !shouldInvalidateOnSessionError(bulkPC, deadErr) {
			t.Fatalf("expected genuine transport error %v to trigger invalidation", deadErr)
		}
	}

	// 5. Genuine server-side transport close MUST evict the dead connection so the next ExecScript redials cleanly.
	srv.connMu.Lock()
	sc := srv.lastConn
	srv.connMu.Unlock()
	if sc != nil {
		_ = sc.Close()
	}
	select {
	case <-bulkPC.Done():
	case <-time.After(2 * time.Second):
		t.Fatal("expected dead pooled client to be evicted on transport close")
	}
	if bulkPC.IsAlive() {
		t.Fatal("expected IsAlive()==false after transport close")
	}
	var redialResp ExecScriptResponse
	if err := json.Unmarshal([]byte(mgr.ExecScript(string(warmReq))), &redialResp); err != nil || !redialResp.OK {
		t.Fatalf("ExecScript failed to redial after dead transport eviction: err=%v resp=%+v", err, redialResp)
	}
	if srv.connCount.Load() != 2 {
		t.Fatalf("expected fresh redial (connCount=2) after genuine transport close, got %d", srv.connCount.Load())
	}
}

func TestMobilePlannerConsistentBypassAndPoolKeyAcrossPTYExecSFTP(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	stateDir := t.TempDir()

	mgr := &BridgeManager{}
	if err := mgr.Init(stateDir); err != nil {
		t.Fatalf("BridgeManager.Init: %v", err)
	}
	eng := mgr.getEngineOrNil()
	if eng == nil {
		t.Fatal("expected initialized MeshMobileEngine")
	}

	wantSupported := runtime.GOOS != "ios"
	if got := eng.connPreferences().BypassTUNSupported; got != wantSupported {
		t.Fatalf("connPreferences (nil daemon) BypassTUNSupported=%v, want %v", got, wantSupported)
	}

	d, err := netd.NewDaemon(netd.Config{
		StateDir:         stateDir,
		SandboxInProcess: true,
		LANMulticastPort: -1,
	})
	if err != nil {
		t.Fatalf("netd.NewDaemon: %v", err)
	}
	eng.mu.Lock()
	eng.daemon = d
	eng.mu.Unlock()
	defer func() { _ = eng.Close() }()

	if got := eng.connPreferences().BypassTUNSupported; got != wantSupported {
		t.Fatalf("connPreferences (with daemon) BypassTUNSupported=%v, want %v", got, wantSupported)
	}

	ctx := context.Background()
	if _, _, err := planSSHConnectConfig(ctx, nil, SSHConnectConfig{
		Identifier: "srv-nil-planner",
		Host:       "203.0.113.10",
		Port:       22,
		Auth:       SSHAuthConfig{Method: "password", Username: "ops", Password: "secret"},
	}, conn.StreamKindPTY); !errors.Is(err, ErrInvalidConfig) {
		t.Fatalf("expected ErrInvalidConfig for nil planner, got %v", err)
	}

	cases := []struct {
		name      string
		prefs     conn.Preferences
		serverID  string
		wantOnMac bool
	}{
		{
			name:      "global-off",
			prefs:     conn.Preferences{BypassTUN: false},
			serverID:  "srv-bypass-1",
			wantOnMac: false,
		},
		{
			name:      "global-on",
			prefs:     conn.Preferences{BypassTUN: true},
			serverID:  "srv-bypass-1",
			wantOnMac: true,
		},
		{
			name: "global-on-per-host-off",
			prefs: conn.Preferences{
				BypassTUN: true,
				PerHost:   map[string]proto.BypassOverride{"srv-override-off": proto.BypassOff},
			},
			serverID:  "srv-override-off",
			wantOnMac: false,
		},
		{
			name: "global-off-per-host-on",
			prefs: conn.Preferences{
				BypassTUN: false,
				PerHost:   map[string]proto.BypassOverride{"srv-override-on": proto.BypassOn},
			},
			serverID:  "srv-override-on",
			wantOnMac: true,
		},
		{
			name: "global-on-other-host-unaffected",
			prefs: conn.Preferences{
				BypassTUN: true,
				PerHost:   map[string]proto.BypassOverride{"srv-override-off": proto.BypassOff},
			},
			serverID:  "srv-bypass-1",
			wantOnMac: true,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := d.UpdateConnPreferences(ctx, tc.prefs); err != nil {
				t.Fatalf("UpdateConnPreferences: %v", err)
			}
			wantBypass := tc.wantOnMac && runtime.GOOS != "ios"
			planner := mgr.planner(eng)

			for _, rawClientBypass := range []bool{false, true} {
				baseConn := func(lane string) sshcore.ConnectionRequest {
					return sshcore.ConnectionRequest{
						ServerID:       tc.serverID,
						Host:           "203.0.113.10",
						Port:           22,
						Username:       "ops",
						AuthMethod:     "password",
						Password:       "secret",
						TimeoutSeconds: 15,
						PoolLane:       lane,
						BypassTUN:      rawClientBypass, // must be ignored in favor of netPrefs + perHost
					}
				}
				baseSSH := func(lane string) SSHConnectConfig {
					return SSHConnectConfig{
						Identifier:     tc.serverID,
						Host:           "203.0.113.10",
						Port:           22,
						TimeoutSeconds: 15,
						PoolLane:       lane,
						Auth: SSHAuthConfig{
							Method:   "password",
							Username: "ops",
							Password: "secret",
						},
					}
				}

				_, ptyConn, err := mgr.planSSHRequest(ctx, eng, baseConn(sshcore.PoolLaneInteractive), "", conn.StreamKindPTY)
				if err != nil {
					t.Fatalf("planSSHRequest PTY (rawBypass=%v): %v", rawClientBypass, err)
				}
				_, execConn, err := mgr.planSSHRequest(ctx, eng, baseConn(sshcore.PoolLaneBulk), "", conn.StreamKindExec)
				if err != nil {
					t.Fatalf("planSSHRequest Exec (rawBypass=%v): %v", rawClientBypass, err)
				}
				_, sftpConn, err := mgr.planSSHRequest(ctx, eng, baseConn(sshcore.PoolLaneBulk), "", conn.StreamKindSFTP)
				if err != nil {
					t.Fatalf("planSSHRequest SFTP (rawBypass=%v): %v", rawClientBypass, err)
				}

				_, ptySSH, err := planSSHConnectConfig(ctx, planner, baseSSH(sshcore.PoolLaneInteractive), conn.StreamKindPTY)
				if err != nil {
					t.Fatalf("planSSHConnectConfig PTY: %v", err)
				}
				_, execSSH, err := planSSHConnectConfig(ctx, planner, baseSSH(sshcore.PoolLaneBulk), conn.StreamKindExec)
				if err != nil {
					t.Fatalf("planSSHConnectConfig Exec: %v", err)
				}
				_, sftpSSH, err := planSSHConnectConfig(ctx, planner, baseSSH(sshcore.PoolLaneBulk), conn.StreamKindSFTP)
				if err != nil {
					t.Fatalf("planSSHConnectConfig SFTP: %v", err)
				}

				for label, got := range map[string]bool{
					"conn.pty":  ptyConn.BypassTUN,
					"conn.exec": execConn.BypassTUN,
					"conn.sftp": sftpConn.BypassTUN,
					"ssh.pty":   ptySSH.BypassTUN,
					"ssh.exec":  execSSH.BypassTUN,
					"ssh.sftp":  sftpSSH.BypassTUN,
				} {
					if got != wantBypass {
						t.Fatalf("rawBypass=%v %s BypassTUN=%v, want %v", rawClientBypass, label, got, wantBypass)
					}
				}

				// Exec and SFTP (bulk lane) must share the exact same ConnectionFingerprint across both input shapes.
				fpExecConn := sshcore.ConnectionFingerprint(execConn)
				fpSFTPConn := sshcore.ConnectionFingerprint(sftpConn)
				fpExecSSH := sshcore.ConnectionFingerprint(execSSH)
				fpSFTPSSH := sshcore.ConnectionFingerprint(sftpSSH)
				if fpExecConn != fpSFTPConn || fpExecConn != fpExecSSH || fpExecConn != fpSFTPSSH {
					t.Fatalf("bulk fingerprint mismatch (rawBypass=%v): execConn=%s sftpConn=%s execSSH=%s sftpSSH=%s",
						rawClientBypass, fpExecConn, fpSFTPConn, fpExecSSH, fpSFTPSSH)
				}

				// PTY matches across input shapes on interactive lane, and matches bulk fingerprint on the same lane.
				if sshcore.ConnectionFingerprint(ptyConn) != sshcore.ConnectionFingerprint(ptySSH) {
					t.Fatalf("PTY fingerprint mismatch across ConnectionRequest vs SSHConnectConfig (rawBypass=%v)", rawClientBypass)
				}
				ptyOnBulk := ptyConn
				ptyOnBulk.PoolLane = sshcore.PoolLaneBulk
				if got := sshcore.ConnectionFingerprint(ptyOnBulk); got != fpExecConn {
					t.Fatalf("PTY fingerprint on bulk lane (%s) != Exec/SFTP fingerprint (%s) (rawBypass=%v)", got, fpExecConn, rawClientBypass)
				}
			}
		})
	}
}
