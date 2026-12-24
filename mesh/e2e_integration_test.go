package mesh_test

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
	"sshmon/mesh/server"
)

type e2eControlClient struct {
	sock       string
	httpClient *http.Client
	once       sync.Once
	instanceID string
	helloErr   error
}

func newE2EControlClient(sock string) *e2eControlClient {
	return &e2eControlClient{
		sock: sock,
		httpClient: &http.Client{
			Timeout: 10 * time.Second,
			Transport: &http.Transport{
				DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
					var d net.Dialer
					return d.DialContext(ctx, "unix", sock)
				},
			},
		},
	}
}

func (c *e2eControlClient) newRequest(method, path string, body io.Reader) (*http.Request, error) {
	req, err := http.NewRequest(method, "http://unix"+path, body)
	if err != nil {
		return nil, err
	}
	proto.SetControlRequestHeaders(req.Header, "cli", "e2e-test")
	return req, nil
}

func (c *e2eControlClient) ensureHello(t *testing.T) {
	t.Helper()
	c.once.Do(func() {
		req, err := c.newRequest(http.MethodGet, proto.ControlHelloPath, nil)
		if err != nil {
			c.helloErr = err
			return
		}
		resp, err := c.httpClient.Do(req)
		if err != nil {
			c.helloErr = fmt.Errorf("control hello failed: %w", err)
			return
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			raw, _ := io.ReadAll(resp.Body)
			c.helloErr = fmt.Errorf("control hello returned HTTP %d: %s", resp.StatusCode, string(raw))
			return
		}
		var hello proto.ControlHello
		if err := json.NewDecoder(resp.Body).Decode(&hello); err != nil {
			c.helloErr = fmt.Errorf("decode control hello: %w", err)
			return
		}
		instance := resp.Header.Get(proto.ControlInstanceHeader)
		upgrade, err := proto.ValidateControlHello(proto.ControlProtocolHandshake("cli", "e2e-test"), hello, instance)
		if err != nil {
			c.helloErr = err
			return
		}
		if upgrade != nil {
			c.helloErr = fmt.Errorf("control hello upgrade required: %+v", *upgrade)
			return
		}
		c.instanceID = instance
	})
	if c.helloErr != nil {
		t.Fatal(c.helloErr)
	}
}

func (c *e2eControlClient) assertInstance(t *testing.T, label string, resp *http.Response) {
	t.Helper()
	if got := resp.Header.Get(proto.ControlInstanceHeader); got != c.instanceID {
		t.Fatalf("%s: %s = %q, want %q", label, proto.ControlInstanceHeader, got, c.instanceID)
	}
}

func doUnixJSON(t *testing.T, cli *e2eControlClient, method, path string, reqBody any, respOut any) int {
	t.Helper()
	cli.ensureHello(t)
	var body io.Reader
	if reqBody != nil {
		raw, err := json.Marshal(reqBody)
		if err != nil {
			t.Fatal(err)
		}
		body = bytes.NewReader(raw)
	}
	req, err := cli.newRequest(method, path, body)
	if err != nil {
		t.Fatal(err)
	}
	if reqBody != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := cli.httpClient.Do(req)
	if err != nil {
		t.Fatalf("%s %s failed: %v", method, path, err)
	}
	defer resp.Body.Close()
	cli.assertInstance(t, method+" "+path, resp)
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
	serverURL, startPeer := startE2ESystem(t)
	daemonA, cliA := startPeer("macA")
	_, cliB := startPeer("macB")
	_, cliC := startPeer("macC")

	var statusB proto.DaemonStatus
	if code := doUnixJSON(t, cliB, http.MethodPost, "/v1/auth/register", map[string]string{
		"serverUrl":  serverURL,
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

	lanTarget := startE2ELANServer(t)
	var allowedRules []string
	if lanTarget != "" {
		allowedRules = []string{lanTarget}
	}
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

	if code := doUnixJSON(t, cliA, http.MethodPost, "/v1/auth/login", map[string]string{
		"serverUrl":  serverURL,
		"username":   "alice",
		"password":   "AliceStrong#2026",
		"deviceName": "Alice-Home-MacBook",
	}, nil); code != http.StatusOK {
		t.Fatalf("login alice on macA failed: %d", code)
	}
	assertE2EPeerReachable(t, cliA, nodeBID)

	metrics, reader, _ := openE2EPeerStream(t, cliA, nodeBID, conn.StreamKindMonitor)
	readE2EPeerMonitor(t, reader, nodeBID)
	_ = metrics.Close()

	testE2ESubnetDial(t, daemonA, nodeBID, lanTarget)
	testE2ECrossAccountShare(t, cliB, cliC, nodeBID, serverURL)
}

func startE2ESystem(t *testing.T) (string, func(string) (*netd.Daemon, *e2eControlClient)) {
	t.Helper()
	// Use /tmp short directory so Unix domain socket paths stay well under macOS 104-byte sun_path limit.
	shortTmp, err := os.MkdirTemp("/tmp", "sm-e2e-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(shortTmp) })

	srv, err := server.New(server.Config{
		DBDriver:  "sqlite",
		DBDSN:     filepath.Join(shortTmp, "server.db"),
		STUNPort1: 0,
		STUNPort2: 0,
	})
	if err != nil {
		t.Fatalf("server.New: %v", err)
	}
	t.Cleanup(func() { _ = srv.Close() })

	httpSrv := httptest.NewServer(srv.Handler())
	t.Cleanup(httpSrv.Close)

	stun1 := fmt.Sprintf("127.0.0.1:%d", srv.STUNPort1())
	stun2 := fmt.Sprintf("127.0.0.1:%d", srv.STUNPort2())

	startPeer := func(name string) (*netd.Daemon, *e2eControlClient) {
		t.Helper()
		stateDir := filepath.Join(shortTmp, name+"-state")
		sock := filepath.Join(shortTmp, name+".sock")
		d, err := netd.NewDaemon(t.Context(), netd.Config{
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
		t.Cleanup(func() { _ = d.Close() })
		if err := d.Start(); err != nil {
			t.Fatalf("Start(%s): %v", name, err)
		}
		return d, newE2EControlClient(sock)
	}
	return httpSrv.URL, startPeer
}

func startE2ELANServer(t *testing.T) string {
	t.Helper()
	lanIP := findLocalNonLoopbackIPv4()
	if lanIP == "" {
		return ""
	}
	ln, err := net.Listen("tcp", net.JoinHostPort(lanIP, "0"))
	if err != nil {
		return ""
	}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				_, _ = c.Write([]byte("SSH-2.0-InnerLANMock\r\n"))
				_, _ = io.Copy(c, c)
			}()
		}
	}()
	return ln.Addr().String()
}

func assertE2EPeerReachable(t *testing.T, cliA *e2eControlClient, nodeBID string) {
	t.Helper()
	var statusA proto.DaemonStatus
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

	var pingRes proto.PeerRuntimeStatus
	if code := doUnixJSON(t, cliA, http.MethodPost, "/v1/peers/ping", map[string]string{
		"nodeId": nodeBID,
	}, &pingRes); code != http.StatusOK {
		t.Fatalf("ping macB failed: %d", code)
	}
	if pingRes.Route == nil || (pingRes.Route.Kind != proto.RouteLAN && pingRes.Route.Kind != proto.RouteMeshDirect && pingRes.Route.Kind != proto.RouteMeshRelay) {
		t.Fatalf("unexpected peer route: %+v", pingRes.Route)
	}
}

func testE2ECrossAccountShare(t *testing.T, cliB, cliC *e2eControlClient, nodeBID, serverURL string) {
	t.Helper()
	if code := doUnixJSON(t, cliC, http.MethodPost, "/v1/auth/register", map[string]string{
		"serverUrl":  serverURL,
		"username":   "bob",
		"password":   "BobStrong#2026",
		"deviceName": "Bob-MacBook-Air",
	}, nil); code != http.StatusOK {
		t.Fatalf("register bob on macC failed: %d", code)
	}

	monitorRevoked := t.Run("RevokeMonitor", func(t *testing.T) {
		shareID := redeemE2EShare(t, cliB, cliC, nodeBID, serverURL, conn.StreamKindMonitor)
		events := openE2EStateEvents(t, cliC)
		metrics, reader, monitorID := openE2EPeerStream(t, cliC, nodeBID, conn.StreamKindMonitor)
		metricsScan := readE2EPeerMonitor(t, reader, nodeBID)
		assertE2EState(t, events, monitorID, conn.SessionStateConnecting)
		assertE2EState(t, events, monitorID, conn.SessionStateConnected)

		pty, ptyReader, deniedID := openE2EPeerStream(t, cliC, nodeBID, conn.StreamKindPTY)
		wireDenial := readE2EPTYFailure(t, ptyReader, false)
		_ = pty.Close()
		assertE2EState(t, events, deniedID, conn.SessionStateConnecting)
		sseDenial := assertE2EPolicyClosed(t, events, deniedID, proto.DenyNotPermitted)
		if !reflect.DeepEqual(wireDenial, *sseDenial) {
			t.Fatalf("metrics-only PTY denial: stream=%+v SSE=%+v", wireDenial, *sseDenial)
		}

		// Confirm the monitor remains active after the PTY denial, before revoking its grant.
		readE2EPeerMetric(t, metricsScan)
		assertE2ERevocation(t, cliB, shareID, metrics, reader, events, monitorID, false)
		// The owner resets the stream immediately. The grantee's directory updates via signaling.
		testkit.WaitForCondition(t, 3*time.Second, "revoked peer removed from grantee directory", func() bool {
			var status proto.DaemonStatus
			if code := doUnixJSON(t, cliC, http.MethodGet, "/v1/status", nil, &status); code != http.StatusOK {
				t.Fatalf("get grantee status: HTTP %d", code)
			}
			for _, peer := range status.Peers {
				if peer.Node.ID == nodeBID {
					return false
				}
			}
			return true
		})
		request := conn.TicketRequest{Target: conn.ConnectionTarget{PeerNodeID: nodeBID, PeerService: proto.PeerServicePeer}, Kind: conn.StreamKindMonitor}
		if code := doUnixJSON(t, cliC, http.MethodPost, "/v1/conn/ticket", request, nil); code != http.StatusBadGateway {
			t.Fatalf("expected the revoked peer to be unavailable for a new monitor ticket, got HTTP %d", code)
		}
	})
	if !monitorRevoked {
		return
	}
	t.Run("RevokePTY", func(t *testing.T) {
		configureE2EPTYShell(t)
		shareID := redeemE2EShare(t, cliB, cliC, nodeBID, serverURL, conn.StreamKindPTY)
		events := openE2EStateEvents(t, cliC)
		pty, reader, sessionID := openE2EPeerStream(t, cliC, nodeBID, conn.StreamKindPTY)
		assertE2EState(t, events, sessionID, conn.SessionStateConnecting)
		assertE2EState(t, events, sessionID, conn.SessionStateConnected)
		verifyE2EPTYShell(t, pty, reader)
		assertE2ERevocation(t, cliB, shareID, pty, reader, events, sessionID, true)
	})
}

func redeemE2EShare(t *testing.T, cliB, cliC *e2eControlClient, nodeBID, serverURL string, kind conn.StreamKind) string {
	t.Helper()
	var shareInfo proto.ShareCodeInfo
	if code := doUnixJSON(t, cliB, http.MethodPost, "/v1/shares", proto.CreateShareRequest{
		NodeID:           nodeBID,
		Note:             "Share " + string(kind) + " with Bob",
		AllowHostMetrics: kind == conn.StreamKindMonitor,
		AllowHostPTY:     kind == conn.StreamKindPTY,
		SubnetPolicy:     proto.SubnetPolicy{Mode: proto.SubnetNone},
		MaxUses:          1,
		ExpiresInSeconds: 3600,
	}, &shareInfo); code != http.StatusOK && code != http.StatusCreated {
		t.Fatalf("create share on macB failed: %d", code)
	}
	if !strings.HasPrefix(shareInfo.Code, proto.ShareCodePrefix) {
		t.Fatalf("expected %sXXXX-XXXX share code, got %q", proto.ShareCodePrefix, shareInfo.Code)
	}
	if code := doUnixJSON(t, cliC, http.MethodPost, "/v1/shares/redeem", map[string]string{
		"serverUrl": serverURL,
		"code":      shareInfo.Code,
	}, nil); code != http.StatusOK {
		t.Fatalf("bob redeem share code failed: %d", code)
	}
	if code := doUnixJSON(t, cliC, http.MethodPost, "/v1/peers/refresh", nil, nil); code != http.StatusOK {
		t.Fatalf("refresh shared peer on macC failed: %d", code)
	}
	return shareInfo.ID
}

const e2ePTYReadyPrompt = "airtty-e2e-ready> "

func configureE2EPTYShell(t *testing.T) {
	t.Helper()
	dir := t.TempDir()
	shell, startup := filepath.Join(dir, "shell"), filepath.Join(dir, "sh-env")
	// Start a real interactive shell without the machine's login profile.
	if err := os.WriteFile(shell, []byte("#!/bin/sh\nexec /bin/sh -i\n"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(startup, []byte("PS1='"+e2ePTYReadyPrompt+"'\n"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("SHELL", shell)
	t.Setenv("ENV", startup)
}

func verifyE2EPTYShell(t *testing.T, wire net.Conn, reader io.Reader) {
	t.Helper()
	waitE2EPTYMarker(t, reader, e2ePTYReadyPrompt)
	if err := frame.NewWriter(wire).WriteData([]byte(testkit.StepOneCmd())); err != nil {
		t.Fatalf("write to shared shell: %v", err)
	}
	waitE2EPTYMarker(t, reader, "STEP_OK_ONE")
}

func waitE2EPTYMarker(t *testing.T, reader io.Reader, marker string) {
	t.Helper()
	var output bytes.Buffer
	for {
		kind, payload, err := frame.Read(reader)
		if err != nil || kind == proto.PTYFrameExit {
			t.Fatalf("shared shell ended before printing %q: output=%q frame=%d err=%v", marker, output.String(), kind, err)
		}
		if kind == proto.PTYFrameData {
			output.Write(payload)
			if strings.Contains(output.String(), marker) {
				return
			}
		}
	}
}

func assertE2ERevocation(t *testing.T, owner *e2eControlClient, shareID string, wire net.Conn, reader io.Reader, events *bufio.Scanner, sessionID string, requireTime bool) {
	t.Helper()
	started := time.Now()
	if code := doUnixJSON(t, owner, http.MethodPost, "/v1/shares/revoke", map[string]string{
		"shareId": shareID,
	}, nil); code != http.StatusOK {
		t.Fatalf("revoke share on macB failed: %d", code)
	}
	if err := wire.SetReadDeadline(started.Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	var wireDenial conn.APIError
	if requireTime {
		wireDenial = readE2EPTYFailure(t, reader, true)
	} else {
		wireDenial = readE2EMonitorFailure(t, reader)
	}
	denial := assertE2EPolicyClosed(t, events, sessionID, proto.DenyRevoked)
	if !reflect.DeepEqual(wireDenial, *denial) {
		t.Fatalf("revocation: stream=%+v SSE=%+v", wireDenial, *denial)
	}
	if requireTime && (denial.Detail == nil || denial.Detail.RevokedAt == nil ||
		denial.Detail.RevokedAt.Before(started.Truncate(time.Second)) || denial.Detail.RevokedAt.After(time.Now())) {
		t.Fatalf("expected PTY revoke time between %s and now, got %+v", started, denial.Detail)
	}
}

func readE2EPTYFailure(t *testing.T, reader io.Reader, allowOutput bool) conn.APIError {
	t.Helper()
	for {
		kind, payload, err := frame.Read(reader)
		if err != nil {
			t.Fatalf("expected PTY failure frame: %v", err)
		}
		if kind == proto.PTYFrameControl {
			var terminal conn.PTYErrorControlMessage
			if err := json.Unmarshal(payload, &terminal); err != nil {
				t.Fatalf("decode PTY control: %v", err)
			}
			if terminal.Type == conn.PTYControlTypeError {
				if _, _, err := frame.Read(reader); !errors.Is(err, io.EOF) {
					t.Fatalf("expected EOF after PTY failure: %v", err)
				}
				return terminal.Error
			}
		}
		if !allowOutput || kind == proto.PTYFrameExit {
			t.Fatalf("expected PTY failure, got frame %d: %s", kind, payload)
		}
	}
}

func readE2EMonitorFailure(t *testing.T, reader io.Reader) conn.APIError {
	t.Helper()
	scanner := bufio.NewScanner(reader)
	scanner.Buffer(make([]byte, 4096), 2*1024*1024)
	for scanner.Scan() {
		payload, ok := strings.CutPrefix(scanner.Text(), conn.MonitorLinePrefix)
		if !ok {
			t.Fatalf("invalid monitor line: %q", scanner.Text())
		}
		var terminal conn.MonitorErrorMessage
		if err := json.Unmarshal([]byte(payload), &terminal); err != nil {
			t.Fatalf("decode monitor line: %v", err)
		}
		if terminal.Kind == conn.MonitorKindError {
			if scanner.Scan() || scanner.Err() != nil {
				t.Fatalf("expected EOF after monitor failure: %v", scanner.Err())
			}
			return terminal.Error
		}
	}
	t.Fatalf("monitor ended before its failure line: %v", scanner.Err())
	return conn.APIError{}
}

func openE2EStateEvents(t *testing.T, client *e2eControlClient) *bufio.Scanner {
	t.Helper()
	client.ensureHello(t)
	req, err := client.newRequest(http.MethodGet, "/v1/conn/events", nil)
	if err != nil {
		t.Fatalf("build connection SSE request: %v", err)
	}
	resp, err := client.httpClient.Do(req)
	if err != nil {
		t.Fatalf("open connection SSE: %v", err)
	}
	t.Cleanup(func() { _ = resp.Body.Close() })
	client.assertInstance(t, "GET /v1/conn/events", resp)
	if resp.StatusCode != http.StatusOK || !strings.HasPrefix(resp.Header.Get("Content-Type"), "text/event-stream") {
		t.Fatalf("unexpected connection SSE response: %s, Content-Type %q", resp.Status, resp.Header.Get("Content-Type"))
	}
	if epoch := resp.Header.Get("AirTTY-Event-Epoch"); epoch != client.instanceID {
		t.Fatalf("SSE AirTTY-Event-Epoch = %q, want %q", epoch, client.instanceID)
	}
	return bufio.NewScanner(resp.Body)
}

func assertE2EPolicyClosed(t *testing.T, events *bufio.Scanner, sessionID string, reason proto.DenyReason) *conn.APIError {
	t.Helper()
	failure := assertE2EState(t, events, sessionID, conn.SessionStateFailed)
	if failure.Error == nil || failure.Error.Code != conn.ErrCodePolicyDenied || failure.Error.Retryable || failure.Error.Stage != conn.StageRoute || failure.Error.Reason != reason {
		t.Fatalf("session %s failure = %+v, want non-retryable policyDenied/%s at route stage", sessionID, failure.Error, reason)
	}
	assertE2EState(t, events, sessionID, conn.SessionStateClosed)
	return failure.Error
}

func assertE2EState(t *testing.T, events *bufio.Scanner, sessionID string, want conn.SessionState) conn.StateEvent {
	t.Helper()
	for events.Scan() {
		if events.Text() != "event: "+string(conn.SSEEventState) {
			continue
		}
		if !events.Scan() {
			t.Fatalf("missing state event data: %v", events.Err())
		}
		data, ok := strings.CutPrefix(events.Text(), "data: ")
		var event conn.StateEvent
		if !ok || json.Unmarshal([]byte(data), &event) != nil {
			t.Fatalf("invalid state event data: %q", events.Text())
		}
		if event.SessionID != sessionID {
			continue
		}
		if event.State != want {
			t.Fatalf("session %s state = %s, want %s (error: %+v)", sessionID, event.State, want, event.Error)
		}
		return event
	}
	t.Fatalf("session %s did not emit state %s: %v", sessionID, want, events.Err())
	return conn.StateEvent{}
}

func testE2ESubnetDial(t *testing.T, daemon *netd.Daemon, peerID, lanTarget string) {
	t.Helper()
	hooks := netd.ConnServiceHooks(func() (*netd.Daemon, error) { return daemon, nil }, connsvc.Hooks{})
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	loopback, err := hooks.DialPeerSubnet(ctx, peerID, "127.0.0.1:22")
	if err == nil {
		_ = loopback.Close()
		t.Fatal("expected a loopback target via SUBNET_TCP to be rejected")
	}
	if lanTarget == "" {
		return
	}
	lan, err := hooks.DialPeerSubnet(ctx, peerID, lanTarget)
	if err != nil {
		t.Fatalf("dial LAN target through Mesh: %v", err)
	}
	defer lan.Close()
	deadline, _ := ctx.Deadline()
	if err := lan.SetReadDeadline(deadline); err != nil {
		t.Fatal(err)
	}
	banner, err := bufio.NewReader(lan).ReadString('\n')
	if err != nil || banner != "SSH-2.0-InnerLANMock\r\n" {
		t.Fatalf("expected SSH banner via SUBNET_TCP (%s), got %q err=%v", lanTarget, banner, err)
	}
}

func openE2EPeerStream(t *testing.T, cli *e2eControlClient, peerID string, kind conn.StreamKind) (net.Conn, *bufio.Reader, string) {
	t.Helper()
	cli.ensureHello(t)
	var ticket conn.TicketResponse
	request := conn.TicketRequest{Target: conn.ConnectionTarget{PeerNodeID: peerID, PeerService: proto.PeerServicePeer}, Kind: kind}
	if status := doUnixJSON(t, cli, http.MethodPost, "/v1/conn/ticket", request, &ticket); status != http.StatusOK {
		t.Fatalf("issue peer %s ticket: HTTP %d", kind, status)
	}
	path := "/v1/conn/stream/" + string(kind) + "?ticket=" + url.QueryEscape(ticket.Ticket)
	req, err := cli.newRequest(http.MethodGet, path, nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "sshmon-bridge")
	wire, err := net.DialTimeout("unix", cli.sock, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = wire.Close() })
	if err := wire.SetDeadline(time.Now().Add(10 * time.Second)); err != nil {
		t.Fatal(err)
	}
	if err := req.Write(wire); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(wire)
	resp, err := http.ReadResponse(reader, req)
	if err != nil {
		t.Fatal(err)
	}
	cli.assertInstance(t, "GET "+path, resp)
	if resp.StatusCode != http.StatusSwitchingProtocols {
		_ = resp.Body.Close()
		t.Fatalf("upgrade peer %s stream: %s", kind, resp.Status)
	}
	return wire, reader, ticket.SessionID
}

func readE2EPeerMonitor(t *testing.T, reader io.Reader, peerID string) *bufio.Scanner {
	t.Helper()
	scanner := bufio.NewScanner(reader)
	scanner.Buffer(make([]byte, 64*1024), 512*1024)
	if !scanner.Scan() {
		t.Fatalf("expected SM2 route line, err=%v", scanner.Err())
	}
	line, ok := strings.CutPrefix(scanner.Text(), "SM2\t")
	var route conn.MonitorRouteMessage
	if !ok || json.Unmarshal([]byte(line), &route) != nil || route.Kind != conn.MonitorKindRoute ||
		route.Route.Engine != proto.EngineNetd || route.Route.PeerService != proto.PeerServicePeer ||
		len(route.Route.Via) == 0 || route.Route.Via[len(route.Route.Via)-1] != peerID {
		t.Fatalf("unexpected monitor route line: %s", scanner.Text())
	}
	readE2EPeerMetric(t, scanner)
	return scanner
}

func readE2EPeerMetric(t *testing.T, scanner *bufio.Scanner) {
	t.Helper()
	for scanner.Scan() {
		line, ok := strings.CutPrefix(scanner.Text(), "SM2\t")
		var metrics netd.SM2RawFrame
		if !ok || json.Unmarshal([]byte(line), &metrics) != nil || metrics.Kind == "" {
			t.Fatalf("unexpected metrics line: %s", scanner.Text())
		}
		if metrics.Kind == conn.MonitorKindRoute {
			continue
		}
		if metrics.BootID == "" {
			t.Fatalf("missing bootID in metrics line: %s", scanner.Text())
		}
		return
	}
	t.Fatalf("expected SM2 metrics from peer, err=%v", scanner.Err())
}
