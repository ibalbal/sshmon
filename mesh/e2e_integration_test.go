package mesh_test

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
	"sshmon/mesh/server"
)

func unixHTTPClient(sock string) *http.Client {
	return &http.Client{
		Timeout: 10 * time.Second,
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				var d net.Dialer
				return d.DialContext(ctx, "unix", sock)
			},
		},
	}
}

func doUnixJSON(t *testing.T, cli *http.Client, method, path string, reqBody any, respOut any) int {
	t.Helper()
	var body io.Reader
	if reqBody != nil {
		raw, err := json.Marshal(reqBody)
		if err != nil {
			t.Fatal(err)
		}
		body = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, "http://unix"+path, body)
	if err != nil {
		t.Fatal(err)
	}
	if reqBody != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := cli.Do(req)
	if err != nil {
		t.Fatalf("%s %s failed: %v", method, path, err)
	}
	defer resp.Body.Close()
	rawResp, _ := io.ReadAll(resp.Body)
	if resp.StatusCode >= 200 && resp.StatusCode < 300 && respOut != nil {
		if err := json.Unmarshal(rawResp, respOut); err != nil {
			t.Fatalf("decode %s %s (%s): %v", method, path, string(rawResp), err)
		}
	}
	return resp.StatusCode
}

func findLocalNonLoopbackIPv4() string {
	ifaces, _ := net.Interfaces()
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, _ := iface.Addrs()
		for _, a := range addrs {
			if ipnet, ok := a.(*net.IPNet); ok && ipnet.IP != nil {
				if ip4 := ipnet.IP.To4(); ip4 != nil && !ip4.IsLoopback() && !ip4.IsLinkLocalUnicast() {
					return ip4.String()
				}
			}
		}
	}
	return ""
}

func TestFullSystemServerAndMultiPeerE2E(t *testing.T) {
	// Use /tmp short directory so Unix domain socket paths stay well under macOS 104-byte sun_path limit.
	shortTmp, err := os.MkdirTemp("/tmp", "sm-e2e-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(shortTmp)

	// 1. Boot REAL sshmon-server (SQLite WAL + Dual STUN + WSS Signal + Zero-Knowledge Relay)
	srv, err := server.New(server.Config{
		DBDriver:  "sqlite",
		DBDSN:     filepath.Join(shortTmp, "server.db"),
		STUNPort1: 0,
		STUNPort2: 0,
	})
	if err != nil {
		t.Fatalf("server.New: %v", err)
	}
	defer srv.Close()

	httpSrv := httptest.NewServer(srv.Handler())
	defer httpSrv.Close()

	stun1 := fmt.Sprintf("127.0.0.1:%d", srv.STUNPort1())
	stun2 := fmt.Sprintf("127.0.0.1:%d", srv.STUNPort2())

	startPeer := func(name string) (*netd.Daemon, string, *http.Client) {
		stateDir := filepath.Join(shortTmp, name+"-state")
		sock := filepath.Join(shortTmp, name+".sock")
		d, err := netd.NewDaemon(netd.Config{
			StateDir:        stateDir,
			ControlSocket:   sock,
			UDPPort:         0,
			STUNAddr1:       stun1,
			STUNAddr2:       stun2,
			MetricsInterval: 200 * time.Millisecond,
		})
		if err != nil {
			t.Fatalf("NewDaemon(%s): %v", name, err)
		}
		if err := d.Start(); err != nil {
			t.Fatalf("Start(%s): %v", name, err)
		}
		t.Cleanup(func() { _ = d.Close() })
		return d, sock, unixHTTPClient(sock)
	}

	_, sockA, cliA := startPeer("macA")
	_, _, cliB := startPeer("macB")
	_, sockC, cliC := startPeer("macC")

	// 2. Register Alice on MacB and login Alice on MacA
	var statusB proto.DaemonStatus
	if code := doUnixJSON(t, cliB, http.MethodPost, "/v1/auth/register", map[string]string{
		"serverUrl":  httpSrv.URL,
		"username":   "alice",
		"password":   "AliceStrong#2026",
		"deviceName": "Alice-Office-Mac",
	}, &statusB); code != http.StatusOK {
		t.Fatalf("register alice on macB failed: %d", code)
	}
	nodeBID := statusB.SelfNodeID
	if nodeBID == "" {
		t.Fatal("expected non-empty SelfNodeID on macB")
	}

	// Start a mock internal LAN TCP server if this machine has a non-loopback IPv4
	lanIP := findLocalNonLoopbackIPv4()
	var lanTarget string
	var allowedRules []string
	if lanIP != "" {
		ln, err := net.Listen("tcp", net.JoinHostPort(lanIP, "0"))
		if err == nil {
			defer ln.Close()
			lanTarget = ln.Addr().String()
			allowedRules = append(allowedRules, lanTarget)
			go func() {
				for {
					c, err := ln.Accept()
					if err != nil {
						return
					}
					go func(conn net.Conn) {
						defer conn.Close()
						_, _ = conn.Write([]byte("SSH-2.0-InnerLANMock\r\n"))
						_, _ = io.Copy(conn, conn)
					}(c)
				}
			}()
		}
	}

	// Enable Host Metrics + Host PTY + Subnet Connector on MacB
	if code := doUnixJSON(t, cliB, http.MethodPut, "/v1/self-policy", proto.NodeSelfPolicy{
		AllowHostMetrics: true,
		AllowHostPTY:     true,
		ActAsConnector:   true,
		SubnetPolicy: proto.SubnetPolicy{
			Mode:         proto.SubnetCustomList,
			AllowedRules: allowedRules,
		},
	}, &statusB); code != http.StatusOK {
		t.Fatalf("update macB self-policy failed: %d", code)
	}

	var statusA proto.DaemonStatus
	if code := doUnixJSON(t, cliA, http.MethodPost, "/v1/auth/login", map[string]string{
		"serverUrl":  httpSrv.URL,
		"username":   "alice",
		"password":   "AliceStrong#2026",
		"deviceName": "Alice-Home-MacBook",
	}, &statusA); code != http.StatusOK {
		t.Fatalf("login alice on macA failed: %d", code)
	}

	// Wait until MacA sees MacB online via real WebSocket signaling
	deadline := time.Now().Add(5 * time.Second)
	seenB := false
	for time.Now().Before(deadline) {
		_ = doUnixJSON(t, cliA, http.MethodGet, "/v1/status", nil, &statusA)
		for _, p := range statusA.Peers {
			if p.Node.ID == nodeBID && p.Node.Online {
				seenB = true
				break
			}
		}
		if seenB {
			break
		}
		time.Sleep(80 * time.Millisecond)
	}
	if !seenB {
		t.Fatalf("macA did not discover online macB (%s); peers=%+v", nodeBID, statusA.Peers)
	}

	// 3. Ping MacB from MacA and verify connection succeeds
	var pingRes proto.PeerRuntimeStatus
	if code := doUnixJSON(t, cliA, http.MethodPost, "/v1/peers/ping", map[string]string{
		"nodeId": nodeBID,
	}, &pingRes); code != http.StatusOK {
		t.Fatalf("ping macB failed: %d", code)
	}
	if pingRes.LinkType != proto.LinkDirect && pingRes.LinkType != proto.LinkRelay {
		t.Fatalf("unexpected linkType: %s", pingRes.LinkType)
	}

	// 4. Stream real SM2 metrics from MacB to MacA (without sshd!)
	mCtx, mCancel := context.WithTimeout(context.Background(), 5*time.Second)
	pr, pw := io.Pipe()
	go func() {
		_ = netd.RunStreamMetrics(mCtx, sockA, nodeBID, pw)
		_ = pw.Close()
	}()
	scanner := bufio.NewScanner(pr)
	scanner.Buffer(make([]byte, 64*1024), 512*1024)
	if !scanner.Scan() {
		mCancel()
		t.Fatalf("expected SM2 metrics frame from MacB, scan err=%v", scanner.Err())
	}
	firstLine := scanner.Text()
	mCancel()
	if !strings.HasPrefix(firstLine, "SM2\t{") {
		t.Fatalf("unexpected metrics frame format: %s", firstLine)
	}

	// 5. Verify loopback 127.0.0.1 is ALWAYS blocked via SUBNET_TCP, while allowed LAN IP works!
	var dummyOut bytes.Buffer
	if err := netd.RunDialTCP(context.Background(), sockA, nodeBID, "127.0.0.1:22", strings.NewReader(""), &dummyOut); err == nil {
		t.Fatal("expected 127.0.0.1 loopback target via SUBNET_TCP to be strictly rejected!")
	}
	if lanTarget != "" {
		tCtx, tCancel := context.WithTimeout(context.Background(), 5*time.Second)
		inR, inW := io.Pipe()
		outR, outW := io.Pipe()
		errCh := make(chan error, 1)
		go func() {
			errCh <- netd.RunDialTCP(tCtx, sockA, nodeBID, lanTarget, inR, outW)
			_ = outW.Close()
		}()
		banner, err := bufio.NewReader(outR).ReadString('\n')
		_ = inW.Close()
		tCancel()
		if err != nil || !strings.Contains(banner, "SSH-2.0-InnerLANMock") {
			t.Fatalf("expected SSH banner via SUBNET_TCP (%s), got %q err=%v", lanTarget, banner, err)
		}
	}

	// 6. Cross-Account Share Code + MaxUses=1 + HostPTY=false + Live Revocation!
	var shareInfo proto.ShareCodeInfo
	if code := doUnixJSON(t, cliB, http.MethodPost, "/v1/shares", proto.CreateShareRequest{
		NodeID:           nodeBID,
		Note:             "Share metrics only to Bob",
		AllowHostMetrics: true,
		AllowHostPTY:     false,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
		MaxUses:          1,
		ExpiresInSeconds: 3600,
	}, &shareInfo); code != http.StatusOK && code != http.StatusCreated {
		t.Fatalf("create share on macB failed: %d", code)
	}
	if !strings.HasPrefix(shareInfo.Code, proto.ShareCodePrefix) {
		t.Fatalf("expected %sXXXX-XXXX share code, got %q", proto.ShareCodePrefix, shareInfo.Code)
	}

	// Register Bob on MacC and redeem Alice's share code!
	var statusC proto.DaemonStatus
	if code := doUnixJSON(t, cliC, http.MethodPost, "/v1/auth/register", map[string]string{
		"serverUrl":  httpSrv.URL,
		"username":   "bob",
		"password":   "BobStrong#2026",
		"deviceName": "Bob-MacBook-Air",
	}, &statusC); code != http.StatusOK {
		t.Fatalf("register bob on macC failed: %d", code)
	}

	var grantInfo proto.ShareGrantInfo
	if code := doUnixJSON(t, cliC, http.MethodPost, "/v1/shares/redeem", map[string]string{
		"serverUrl": httpSrv.URL,
		"code":      shareInfo.Code,
	}, &grantInfo); code != http.StatusOK {
		t.Fatalf("bob redeem share code failed: %d", code)
	}

	// Refresh peers on MacC and verify Bob can stream metrics from Alice's MacB...
	_ = doUnixJSON(t, cliC, http.MethodPost, "/v1/peers/refresh", nil, &statusC)
	bCtx, bCancel := context.WithTimeout(context.Background(), 6*time.Second)
	bPR, bPW := io.Pipe()
	streamErrCh := make(chan error, 1)
	go func() {
		streamErrCh <- netd.RunStreamMetrics(bCtx, sockC, nodeBID, bPW)
		_ = bPW.Close()
	}()
	bScan := bufio.NewScanner(bPR)
	bScan.Buffer(make([]byte, 64*1024), 512*1024)
	if !bScan.Scan() || !strings.HasPrefix(bScan.Text(), "SM2\t{") {
		bCancel()
		t.Fatalf("expected Bob to receive SM2 metrics from Alice's shared MacB, err=%v", bScan.Err())
	}

	// ...while Bob MUST be denied interactive PTY on Alice's MacB (AllowHostPTY=false)!
	ptyInR, ptyInW, err := os.Pipe()
	if err != nil {
		bCancel()
		t.Fatal(err)
	}
	_, _ = ptyInW.WriteString("exit\n")
	_ = ptyInW.Close()
	ptyCode, ptyErr := netd.RunAttachPTY(context.Background(), sockC, nodeBID, ptyInR, &dummyOut)
	_ = ptyInR.Close()
	if ptyErr == nil && ptyCode == 0 {
		bCancel()
		t.Fatal("expected Bob's PEER_PTY attempt to be rejected because AllowHostPTY=false!")
	}

	// 7. Alice revokes the Share Code -> MacB receives live grant_revoked via WSS and terminates Bob's active stream!
	if code := doUnixJSON(t, cliB, http.MethodPost, "/v1/shares/revoke", map[string]string{
		"shareId": shareInfo.ID,
	}, nil); code != http.StatusOK {
		bCancel()
		t.Fatalf("revoke share on macB failed: %d", code)
	}

	// Drain bScan until EOF (must close promptly without waiting for 6s timeout!)
	revokedDone := make(chan struct{})
	go func() {
		for bScan.Scan() {
		}
		close(revokedDone)
	}()
	select {
	case <-revokedDone:
		// Stream terminated promptly upon live revocation!
	case <-time.After(3 * time.Second):
		bCancel()
		t.Fatal("expected active shared stream to terminate promptly after share revocation!")
	}
	bCancel()
}
