package mobile

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"

	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func startLoopbackMockSSHDForMobile(t *testing.T, user, pass string) int {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("gen host key: %v", err)
	}
	hostSigner, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatalf("new signer: %v", err)
	}

	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen loopback mock sshd: %v", err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			c, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			go func(conn net.Conn) {
				cfg := &ssh.ServerConfig{
					ServerVersion: "SSH-2.0-MobileHostSSHMock_1.0",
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
						for req := range reqCh {
							switch req.Type {
							case "pty-req", "window-change":
								if req.WantReply {
									_ = req.Reply(true, nil)
								}
							case "shell":
								if req.WantReply {
									_ = req.Reply(true, nil)
								}
								go func() {
									defer channel.Close()
									_, _ = io.WriteString(channel, "PROMPT> ")
									buf := make([]byte, 1024)
									for {
										n, rerr := channel.Read(buf)
										if n > 0 {
											_, _ = channel.Write(buf[:n])
										}
										if rerr != nil {
											return
										}
									}
								}()
							case "exec":
								if req.WantReply {
									_ = req.Reply(true, nil)
								}
								go func() {
									defer channel.Close()
									var cmdStr string
									if len(req.Payload) >= 4 {
										n := binary.BigEndian.Uint32(req.Payload[:4])
										if int(4+n) <= len(req.Payload) {
											cmdStr = string(req.Payload[4 : 4+n])
										}
									}
									if strings.Contains(cmdStr, "uname") {
										_, _ = io.WriteString(channel, "Darwin mobile-host-mac arm64\n")
									} else {
										scriptBytes, _ := io.ReadAll(channel)
										script := strings.TrimSpace(string(scriptBytes))
										if strings.Contains(script, "SM2") {
											_, _ = io.WriteString(channel, "SM2\t{\"kind\":\"basic\",\"seq\":1}\n")
										} else {
											_, _ = io.WriteString(channel, "OUT:"+script+"\n")
										}
									}
									var status [4]byte
									_, _ = channel.SendRequest("exit-status", false, status[:])
								}()
							case "subsystem":
								if len(req.Payload) >= 4 && string(req.Payload[4:]) == "sftp" {
									if req.WantReply {
										_ = req.Reply(true, nil)
									}
									go func() {
										defer channel.Close()
										srv, serr := sftp.NewServer(channel)
										if serr == nil {
											_ = srv.Serve()
											_ = srv.Close()
										}
									}()
								} else if req.WantReply {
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
	return ln.Addr().(*net.TCPAddr).Port
}

func TestMobileInProcessHostSSHTunnelEndToEndAndHostKeyIsolation(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	sshPort1 := startLoopbackMockSSHDForMobile(t, "macuser", "macpass1")
	sshPort2 := startLoopbackMockSSHDForMobile(t, "macuser", "macpass2")

	// Peer 1: sandboxed Mac host running netd.Daemon in-process mode with AllowHostSSH=true
	host1, err := netd.NewDaemon(netd.Config{
		StateDir:         filepath.Join(t.TempDir(), "host1"),
		SandboxInProcess: true,
	})
	if err != nil {
		t.Fatalf("NewDaemon host1: %v", err)
	}
	defer host1.Close()
	if err := host1.Start(); err != nil {
		t.Fatalf("Start host1: %v", err)
	}
	host1.SetOwnerUserForTest(proto.UserInfo{ID: "u-1", Username: "alice"})
	if err := host1.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		HostSSHPort:      sshPort1,
	}); err != nil {
		t.Fatalf("SetSelfPolicyLocal host1: %v", err)
	}

	// Peer 2: second sandboxed Mac host with a DIFFERENT SSH host key
	host2, err := netd.NewDaemon(netd.Config{
		StateDir:         filepath.Join(t.TempDir(), "host2"),
		SandboxInProcess: true,
	})
	if err != nil {
		t.Fatalf("NewDaemon host2: %v", err)
	}
	defer host2.Close()
	if err := host2.Start(); err != nil {
		t.Fatalf("Start host2: %v", err)
	}
	host2.SetOwnerUserForTest(proto.UserInfo{ID: "u-1", Username: "alice"})
	if err := host2.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostSSH:     true,
		HostSSHPort:      sshPort2,
	}); err != nil {
		t.Fatalf("SetSelfPolicyLocal host2: %v", err)
	}

	// Client: in-process BridgeManager (iOS / MAS macOS)
	mgr := &BridgeManager{}
	if err := mgr.Init(filepath.Join(t.TempDir(), "mobile-client")); err != nil {
		t.Fatalf("BridgeManager.Init: %v", err)
	}
	eng := mgr.getEngineOrNil()
	defer eng.Close()

	clientDaemon, err := eng.EnsureDaemon()
	if err != nil {
		t.Fatalf("EnsureDaemon: %v", err)
	}
	clientDaemon.SetOwnerUserForTest(proto.UserInfo{ID: "u-1", Username: "alice"})

	clientEP := []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", clientDaemon.UDPPort()), Kind: "lan"}}
	host1EP := []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", host1.UDPPort()), Kind: "lan"}}
	host2EP := []proto.CandidateEndpoint{{Addr: fmt.Sprintf("127.0.0.1:%d", host2.UDPPort()), Kind: "lan"}}

	host1.UpsertPeer(proto.NodeInfo{
		ID:          clientDaemon.SelfNodeID(),
		OwnerUserID: "u-1",
		PublicKey:   clientDaemon.SelfPublicKeyBase64(),
		Online:      true,
		Endpoints:   clientEP,
	})
	host2.UpsertPeer(proto.NodeInfo{
		ID:          clientDaemon.SelfNodeID(),
		OwnerUserID: "u-1",
		PublicKey:   clientDaemon.SelfPublicKeyBase64(),
		Online:      true,
		Endpoints:   clientEP,
	})
	clientDaemon.UpsertPeer(proto.NodeInfo{
		ID:           host1.SelfNodeID(),
		OwnerUserID:  "u-1",
		Name:         "Mac-Studio",
		PublicKey:    host1.SelfPublicKeyBase64(),
		Online:       true,
		Endpoints:    host1EP,
		AllowHostSSH: true,
		HostSSHPort:  sshPort1,
	})
	clientDaemon.UpsertPeer(proto.NodeInfo{
		ID:           host2.SelfNodeID(),
		OwnerUserID:  "u-1",
		Name:         "MacBook-Air",
		PublicKey:    host2.SelfPublicKeyBase64(),
		Online:       true,
		Endpoints:    host2EP,
		AllowHostSSH: true,
		HostSSHPort:  sshPort2,
	})

	// 1. meshControl GET /v1/host-ssh/probe?port=<sshPort1> works in-process
	probeCall, _ := json.Marshal(map[string]any{
		"action": "meshControl",
		"method": "GET",
		"path":   fmt.Sprintf("/v1/host-ssh/probe?port=%d", sshPort1),
	})
	probeRaw := mgr.MeshCall(string(probeCall))
	var probeEnv struct {
		OK         bool                       `json:"ok"`
		StatusCode int                        `json:"statusCode"`
		Body       proto.HostSSHProbeResponse `json:"body"`
	}
	if err := json.Unmarshal([]byte(probeRaw), &probeEnv); err != nil || !probeEnv.OK || probeEnv.StatusCode != 200 || !probeEnv.Body.Reachable {
		t.Fatalf("meshControl /v1/host-ssh/probe failed: raw=%s err=%v", probeRaw, err)
	}

	// Helper to auto-approve SSH prompts on a prompt session
	approvePrompts := func(sessionID string) chan struct{} {
		done := make(chan struct{})
		go func() {
			defer close(done)
			for i := 0; i < 20; i++ {
				pollRaw := mgr.MeshCall(fmt.Sprintf(`{"action":"pollSSHPrompts","sessionId":%q,"timeoutMs":250}`, sessionID))
				var pr struct {
					OK      bool                 `json:"ok"`
					Prompts []sshcore.PromptItem `json:"prompts"`
				}
				if json.Unmarshal([]byte(pollRaw), &pr) == nil && len(pr.Prompts) > 0 {
					for _, item := range pr.Prompts {
						respJSON, _ := json.Marshal(map[string]any{
							"action":   "respondSSHPrompt",
							"promptId": item.PromptID,
							"accepted": true,
							"remember": true,
						})
						_ = mgr.MeshCall(string(respJSON))
					}
					return
				}
			}
		}()
		return done
	}

	// 2. testSSH over HOST_SSH to host1 AND host2 (both with Host=127.0.0.1, Port=22) -> NO host key collision!
	done1 := approvePrompts("hssh-probe-1")
	test1Req, _ := json.Marshal(map[string]any{
		"action":          "testSSH",
		"promptSessionId": "hssh-probe-1",
		"connection": sshcore.ConnectionRequest{
			ServerID:       "srv-mac-1",
			Host:           "127.0.0.1",
			Port:           22,
			Username:       "macuser",
			AuthMethod:     "password",
			Password:       "macpass1",
			TimeoutSeconds: 10,
			PeerNodeID:     host1.SelfNodeID(),
			PeerRoute:      sshcore.PeerRouteHostSSH,
		},
	})
	var rep1 sshcore.ProbeReport
	_ = json.Unmarshal([]byte(mgr.MeshCall(string(test1Req))), &rep1)
	<-done1
	if !rep1.OK || !rep1.Authenticated {
		t.Fatalf("testSSH host1 over HOST_SSH failed: %+v", rep1)
	}

	done2 := approvePrompts("hssh-probe-2")
	test2Req, _ := json.Marshal(map[string]any{
		"action":          "testSSH",
		"promptSessionId": "hssh-probe-2",
		"connection": sshcore.ConnectionRequest{
			ServerID:       "srv-mac-2",
			Host:           "127.0.0.1",
			Port:           22,
			Username:       "macuser",
			AuthMethod:     "password",
			Password:       "macpass2",
			TimeoutSeconds: 10,
			PeerNodeID:     host2.SelfNodeID(),
			PeerRoute:      sshcore.PeerRouteHostSSH,
		},
	})
	var rep2 sshcore.ProbeReport
	_ = json.Unmarshal([]byte(mgr.MeshCall(string(test2Req))), &rep2)
	<-done2
	if !rep2.OK || !rep2.Authenticated {
		t.Fatalf("testSSH host2 over HOST_SSH failed (possible host key collision): %+v", rep2)
	}

	// Verify FileTrustStore keys are mesh-host-ssh-<lowercased-nodeId> (NEVER 127.0.0.1:22)
	expectedScope1 := "mesh-host-ssh:" + strings.ToLower(host1.SelfNodeID())
	expectedAlias1 := sshcore.HostSSHKnownHostAlias(host1.SelfNodeID())
	expectedAlias2 := sshcore.HostSSHKnownHostAlias(host2.SelfNodeID())
	hasAlias := func(alias string) bool {
		entries, lerr := eng.TrustStore().List()
		if lerr != nil {
			t.Fatalf("TrustStore.List: %v", lerr)
		}
		for _, entry := range entries {
			if strings.EqualFold(entry.Host, alias) {
				return true
			}
		}
		return false
	}
	if !hasAlias(expectedAlias1) {
		entries, _ := eng.TrustStore().List()
		t.Fatalf("expected trust store alias %q, got %+v", expectedAlias1, entries)
	}
	if !hasAlias(expectedAlias2) {
		entries, _ := eng.TrustStore().List()
		t.Fatalf("expected trust store alias %q, got %+v", expectedAlias2, entries)
	}
	allEntries, err := eng.TrustStore().List()
	if err != nil {
		t.Fatalf("TrustStore.List: %v", err)
	}
	for _, entry := range allEntries {
		if strings.Contains(entry.Host, "127.0.0.1") {
			t.Fatalf("SECURITY FAILURE: TrustStore keyed HOST_SSH entry on 127.0.0.1: %+v", entry)
		}
	}

	// 3. ExecScript over transport: "mesh_host_ssh" (reusing trusted host key, no prompt)
	execReq, _ := json.Marshal(map[string]any{
		"transport":  "mesh_host_ssh",
		"peerNodeId": host1.SelfNodeID(),
		"connection": sshcore.ConnectionRequest{
			ServerID:       "srv-mac-1",
			Host:           "127.0.0.1",
			Port:           22,
			Username:       "macuser",
			AuthMethod:     "password",
			Password:       "macpass1",
			TimeoutSeconds: 10,
		},
		"script": "echo host-ssh-exec-ok",
	})
	var execResp ExecScriptResponse
	_ = json.Unmarshal([]byte(mgr.ExecScript(string(execReq))), &execResp)
	if !execResp.OK || execResp.ExitCode != 0 || !strings.Contains(execResp.Stdout, "host-ssh-exec-ok") {
		t.Fatalf("ExecScript over mesh_host_ssh failed: %+v", execResp)
	}

	// 4. OpenTerminal over transport: "mesh_host_ssh" (legacy iOS SSHConnectConfig path too!)
	termReq, _ := json.Marshal(TerminalOpenRequest{
		Transport:  "mesh_host_ssh",
		PeerNodeID: host1.SelfNodeID(),
		SSH: SSHConnectConfig{
			Identifier:     "srv-mac-1-term",
			Host:           "127.0.0.1",
			Port:           22,
			TimeoutSeconds: 10,
			Transport:      "mesh_host_ssh",
			PeerNodeID:     host1.SelfNodeID(),
			Auth: SSHAuthConfig{
				Method:   "password",
				Username: "macuser",
				Password: "macpass1",
			},
		},
		Cols: 80,
		Rows: 24,
		Term: "xterm-256color",
	})
	termID := mgr.OpenTerminal(string(termReq))
	connected := false
	gotEcho := false
	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		kind, data, metaJSON := mgr.ReadTerminal(termID, 200)
		if kind == 2 {
			var ev TerminalMetaEvent
			_ = json.Unmarshal([]byte(metaJSON), &ev)
			if ev.State == "error" {
				t.Fatalf("OpenTerminal mesh_host_ssh error: %s", ev.Error)
			}
			if ev.State == "connected" {
				connected = true
				_ = mgr.WriteTerminal(termID, []byte("hello-hostssh\n"))
			}
		} else if kind == 1 && strings.Contains(string(data), "hello-hostssh") {
			gotEcho = true
			break
		}
	}
	mgr.CloseTerminal(termID)
	if !connected || !gotEcho {
		t.Fatalf("expected OpenTerminal mesh_host_ssh connected+echo (connected=%v gotEcho=%v)", connected, gotEcho)
	}

	// 5. OpenSFTPFD over transport: "mesh_host_ssh" (must open SSH SFTP subsystem, NOT zero-sshd PEER_SFTP!)
	sftpReq, _ := json.Marshal(SFTPOpenRequest{
		Transport:  "mesh_host_ssh",
		PeerNodeID: host1.SelfNodeID(),
		Connection: &sshcore.ConnectionRequest{
			ServerID:       "srv-mac-1",
			Host:           "127.0.0.1",
			Port:           22,
			Username:       "macuser",
			AuthMethod:     "password",
			Password:       "macpass1",
			TimeoutSeconds: 10,
			PeerNodeID:     host1.SelfNodeID(),
			PeerRoute:      sshcore.PeerRouteHostSSH,
		},
	})
	fd, err := mgr.OpenSFTPFD(string(sftpReq))
	if err != nil || fd < 0 {
		t.Fatalf("OpenSFTPFD over mesh_host_ssh failed: fd=%d err=%v", fd, err)
	}
	f := os.NewFile(uintptr(fd), "sftp-hostssh-test")
	// Send SSH_FXP_INIT (type=1, version=3) and verify SSH_FXP_VERSION (type=2)
	initPkt := make([]byte, 9)
	binary.BigEndian.PutUint32(initPkt[0:4], 5)
	initPkt[4] = 1
	binary.BigEndian.PutUint32(initPkt[5:9], 3)
	if _, err := f.Write(initPkt); err != nil {
		_ = f.Close()
		t.Fatalf("write SFTP INIT over mesh_host_ssh: %v", err)
	}
	var lenHdr [4]byte
	if _, err := io.ReadFull(f, lenHdr[:]); err != nil {
		_ = f.Close()
		t.Fatalf("read SFTP VERSION len over mesh_host_ssh: %v", err)
	}
	pktLen := binary.BigEndian.Uint32(lenHdr[:])
	payload := make([]byte, pktLen)
	if _, err := io.ReadFull(f, payload); err != nil {
		_ = f.Close()
		t.Fatalf("read SFTP VERSION payload over mesh_host_ssh: %v", err)
	}
	_ = f.Close()
	if len(payload) < 5 || payload[0] != 2 {
		t.Fatalf("expected SSH_FXP_VERSION (2) over mesh_host_ssh, got %x", payload)
	}
	_ = syscall.Errno(0)

	// 6. StartCollector over transport: "mesh_host_ssh" (runs SM2 collector script over SSH, NOT PEER_METRICS)
	colReq, _ := json.Marshal(CollectorStartRequest{
		Transport:  "mesh_host_ssh",
		PeerNodeID: host1.SelfNodeID(),
		Connection: &sshcore.ConnectionRequest{
			ServerID:       "srv-mac-1",
			Host:           "127.0.0.1",
			Port:           22,
			Username:       "macuser",
			AuthMethod:     "password",
			Password:       "macpass1",
			TimeoutSeconds: 10,
			PeerNodeID:     host1.SelfNodeID(),
			PeerRoute:      sshcore.PeerRouteHostSSH,
		},
		Basic: "echo 'SM2\t{\"kind\":\"basic\",\"seq\":1}'",
	})
	colID := mgr.StartCollector(string(colReq))
	gotSM2 := false
	colDeadline := time.Now().Add(6 * time.Second)
	for time.Now().Before(colDeadline) {
		var poll CollectorPollResponse
		_ = json.Unmarshal([]byte(mgr.PollCollector(colID, 250)), &poll)
		if poll.State == "error" {
			t.Fatalf("StartCollector mesh_host_ssh error: %s", poll.Error)
		}
		for _, line := range poll.Lines {
			if strings.HasPrefix(line, "SM2\t") {
				gotSM2 = true
				break
			}
		}
		if gotSM2 {
			break
		}
	}
	mgr.StopCollector(colID)
	if !gotSM2 {
		t.Fatal("expected SM2 telemetry frame from StartCollector over mesh_host_ssh")
	}

	// 7. resetKnownHost clears ONLY host1's mesh-host-ssh:<nodeId> entry, keeping host2 intact
	resetReq, _ := json.Marshal(map[string]any{
		"action": "resetKnownHost",
		"host":   expectedScope1,
		"port":   22,
	})
	var resetResp struct {
		OK      bool `json:"ok"`
		Removed int  `json:"removed"`
	}
	_ = json.Unmarshal([]byte(mgr.MeshCall(string(resetReq))), &resetResp)
	if !resetResp.OK || resetResp.Removed != 1 {
		t.Fatalf("resetKnownHost for %q failed: %+v", expectedScope1, resetResp)
	}
	if hasAlias(expectedAlias1) {
		t.Fatalf("expected %q to be removed", expectedAlias1)
	}
	if !hasAlias(expectedAlias2) {
		t.Fatalf("expected %q to remain after removing host1", expectedAlias2)
	}
	_ = context.Background()
}
