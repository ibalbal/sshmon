//go:build darwin || linux

package e2e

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
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc"
	"sshmon/mesh/frame"
	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
	"sshmon/mesh/sshcore"
)

func testOpenSSHMaintenance(t *testing.T, root string) {
	t.Helper()
	dir, client := maintenanceDaemon(t, root, connsvc.Hooks{
		Caps: conn.PlatformCaps{OpenSSH: true}, Executable: filepath.Join(root, "netd"),
		PTYHost: ptyhost.NewHost(),
	})
	pair, err := sshcore.GenerateEd25519KeyPair("q49-local-fixture", "", false)
	if err != nil {
		t.Fatal(err)
	}
	var deployScript string
	if _, err := sshcore.DeployPublicKeyWithCommand(pair.PublicKey, func(command, _ string) (string, error) {
		deployScript = command
		return "INSTALLED", nil
	}); err != nil {
		t.Fatal(err)
	}
	var dials, passwordCalls, publicKeyLogins atomic.Int32
	config := &ssh.ServerConfig{
		PasswordCallback: func(meta ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
			passwordCalls.Add(1)
			if meta.User() != "fixture" || string(password) != fixturePassword {
				return nil, errors.New("incorrect fixture credential")
			}
			return nil, nil
		},
		PublicKeyCallback: func(meta ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			keys, err := os.ReadFile(filepath.Join(dir, ".ssh", "authorized_keys"))
			if err != nil {
				return nil, err
			}
			installed, _, _, _, err := ssh.ParseAuthorizedKey(keys)
			if err != nil || meta.User() != "fixture" || !bytes.Equal(installed.Marshal(), key.Marshal()) {
				return nil, errors.New("public key is not installed")
			}
			return nil, nil
		},
		AuthLogCallback: func(_ ssh.ConnMetadata, method string, err error) {
			if method == "publickey" && err == nil {
				publicKeyLogins.Add(1)
			}
		},
	}
	const fixturePayload = "AirTTY ssh multiplexed forward"
	destination := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, fixturePayload+r.URL.Path)
	}))
	t.Cleanup(destination.Close)
	destinationPort := destination.Listener.Addr().(*net.TCPAddr).Port
	listener, signer := startSSHFixture(t, config, func() { dials.Add(1) },
		func(channel ssh.Channel, requests <-chan *ssh.Request) {
			serveMaintenanceSession(t.Context(), dir, deployScript, channel, requests)
		}, func(channel ssh.NewChannel) {
			serveMaintenanceForward(t.Context(), channel, destinationPort)
		})
	addr := listener.Addr().(*net.TCPAddr)
	target := conn.Target{
		ServerID: "open-maintenance", Host: addr.IP.String(), Port: addr.Port, Username: "fixture",
		Engine: conn.EnginePreferOpenSSH, AuthMethod: "password", BypassOverride: proto.BypassOff,
	}
	maintenanceTrust(t, client, target, signer.PublicKey())
	events := maintenanceEvents(t, client)
	pty, ticket := maintenancePTY(t, client, target)
	prompts, err := completeSharedTransportAuth(t.Context(), client, events.Body, map[string]conn.StreamKind{ticket.SessionID: conn.StreamKindPTY})
	if err != nil || prompts != 1 {
		t.Fatalf("interactive OpenSSH startup: %d prompts, %v", prompts, err)
	}
	maintenanceReadPTY(t, pty)

	interactive := false
	var probe conn.TestResponse
	req := conn.TestRequest{Target: target, Interactive: &interactive}
	if err := sharedTransportPost(t.Context(), client, "/test", req, &probe); err != nil || !probe.OK ||
		probe.Engine != proto.EngineOpenSSH || len(probe.Stages) == 0 || probe.RemoteSystemSummary != "fixture system" {
		t.Fatalf("OpenSSH probe: %+v, %v", probe, err)
	}
	deploy := conn.DeployKeyRequest{Target: target, PublicKey: pair.PublicKey, Interactive: &interactive}
	for _, installed := range []bool{false, true} {
		var deployed conn.DeployKeyResponse
		if err := sharedTransportPost(t.Context(), client, "/deploy-key", deploy, &deployed); err != nil ||
			!deployed.OK || deployed.AlreadyInstalled != installed || deployed.Fingerprint != pair.Fingerprint {
			t.Fatalf("OpenSSH deploy-key: %+v, %v", deployed, err)
		}
	}

	rules := []sshcore.PortForwardRule{{
		ID: "maintenance", Enabled: true, Kind: "local", BindHost: "127.0.0.1",
		TargetHost: "127.0.0.1", TargetPort: destinationPort,
	}}
	syncReq := conn.ForwardsSyncRequest{ServerID: target.ServerID, Rules: rules, Target: &target, Interactive: &interactive}
	bound := maintenanceSync(t, client, syncReq)
	resp, err := http.Get("http://" + bound + "/q49")
	if err != nil {
		t.Fatal(err)
	}
	data, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil || resp.StatusCode != http.StatusOK || string(data) != fixturePayload+"/q49" {
		t.Fatalf("OpenSSH forwarding: %s, %q, %v", resp.Status, data, err)
	}
	statuses := maintenanceStatuses(t, client, target.ServerID)
	if len(statuses) != 1 || statuses[0].BoundAddress != bound || statuses[0].State != "active" {
		t.Fatalf("OpenSSH status before clearing: %+v", statuses)
	}
	clear := conn.ForwardsSyncRequest{ServerID: target.ServerID, Rules: []sshcore.PortForwardRule{}}
	maintenanceSync(t, client, clear)
	maintenanceAssertClosed(t, bound)

	// Recreate the forward and evict its actual master. Status must reflect
	// the listener's loss without opening a replacement SSH transport.
	bound = maintenanceSync(t, client, syncReq)
	var evicted conn.EvictResponse
	evict := sharedTransportRequest(t.Context(), "/servers/"+target.ServerID+"/evict", nil)
	evict.Method = http.MethodPost
	if err := maintenanceResponse(client, evict, http.StatusOK, &evicted); err != nil || evicted.Evicted != 1 {
		t.Fatalf("evict OpenSSH master: %+v, %v", evicted, err)
	}
	maintenanceAwaitPTYExit(t, pty)
	statuses = maintenanceStatuses(t, client, target.ServerID)
	if len(statuses) != 1 || statuses[0].State != "stopped" {
		t.Fatalf("OpenSSH status after master exit: %+v", statuses)
	}
	maintenanceAssertClosed(t, bound)
	if dials.Load() != 1 || passwordCalls.Load() != 1 || publicKeyLogins.Load() != 0 {
		t.Fatalf("PTY, probe, deploy and forward: TCP dials=%d password calls=%d public key logins=%d", dials.Load(), passwordCalls.Load(), publicKeyLogins.Load())
	}
	t.Logf("forced OpenSSH: terminal, probe, deploy, idempotent deploy, TCP forwarding, empty sync and master exit passed on one TCP dial, one password callback and one SSE prompt")

	keyTarget := target
	keyTarget.AuthMethod, keyTarget.PrivateKeyPEM = "privateKey", pair.PrivateKeyPEM
	req.Target = keyTarget
	if err := sharedTransportPost(t.Context(), client, "/test", req, &probe); err != nil || !probe.OK || publicKeyLogins.Load() != 1 ||
		dials.Load() != 2 || passwordCalls.Load() != 1 {
		t.Fatalf("fresh OpenSSH login with deployed key: report=%+v, err=%v, dials=%d, password=%d, publickey=%d",
			probe, err, dials.Load(), passwordCalls.Load(), publicKeyLogins.Load())
	}
	t.Log("fresh OpenSSH login using only the deployed key succeeded on a second transport with no additional password authentication")
}

func maintenanceDaemon(t *testing.T, root string, hooks connsvc.Hooks) (string, *fixtureControlClient) {
	t.Helper()
	dir, err := os.MkdirTemp(root, "q49-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	socket := filepath.Join(dir, "netd.sock")
	hooks.StateDir, hooks.ControlSocket = dir, socket
	service, err := connsvc.New(hooks)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(service.Close)
	startFixtureDaemon(t, netd.Config{
		StateDir: dir, ControlSocket: socket, ConnService: service,
		LANMulticastPort: -1, DisableHardwareMachineID: true,
	})
	return dir, fixtureSocketClient(t, socket)
}

func maintenanceTrust(t *testing.T, client *fixtureControlClient, target conn.Target, key ssh.PublicKey) {
	t.Helper()
	host, port, _ := conn.TrustName(target)
	trust := conn.TrustAcceptRequest{Host: host, Port: port, PublicKey: string(ssh.MarshalAuthorizedKey(key))}
	if err := sharedTransportPost(t.Context(), client, "/trust", trust, nil); err != nil {
		t.Fatal(err)
	}
}

func maintenanceEvents(t *testing.T, client *fixtureControlClient) *http.Response {
	t.Helper()
	events, err := client.do(sharedTransportRequest(t.Context(), "/events", nil))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = events.Body.Close() })
	if events.StatusCode != http.StatusOK {
		t.Fatalf("events status = %s", events.Status)
	}
	if epoch := events.Header.Get("AirTTY-Event-Epoch"); epoch != client.instanceID {
		t.Fatalf("events AirTTY-Event-Epoch = %q, want %q", epoch, client.instanceID)
	}
	return events
}

func maintenancePTY(t *testing.T, client *fixtureControlClient, target conn.Target) (io.ReadWriteCloser, conn.TicketResponse) {
	t.Helper()
	req := conn.TicketRequest{
		Target: target, Kind: conn.StreamKindPTY,
		PTY: &conn.PTYTicketOptions{Cols: 80, Rows: 24, Term: "xterm"},
	}
	var ticket conn.TicketResponse
	if err := sharedTransportPost(t.Context(), client, "/ticket", req, &ticket); err != nil {
		t.Fatal(err)
	}
	wire, err := openSharedTransportStream(t.Context(), client, conn.StreamKindPTY, ticket.Ticket)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = wire.Close() })
	return wire, ticket
}

func maintenanceReadPTY(t *testing.T, wire io.Reader) {
	t.Helper()
	text := []byte(nil)
	for !bytes.Contains(text, []byte("fixture PTY")) {
		kind, data, err := frame.Read(wire)
		if err != nil {
			t.Fatal(err)
		}
		if kind == proto.PTYFrameData {
			text = append(text, data...)
		}
	}
}

func maintenanceAwaitPTYExit(t *testing.T, wire io.Reader) {
	t.Helper()
	if _, err := io.Copy(io.Discard, wire); err != nil {
		t.Fatal(err)
	}
}

func maintenanceSync(t *testing.T, client *fixtureControlClient, req conn.ForwardsSyncRequest) string {
	t.Helper()
	var result conn.ForwardsSyncResponse
	if err := sharedTransportPost(t.Context(), client, "/forwards/sync", req, &result); err != nil || !result.OK {
		t.Fatalf("OpenSSH forward sync: %+v, %v", result, err)
	}
	if len(req.Rules) == 0 {
		if len(result.Statuses) != 0 {
			t.Fatalf("empty sync kept forwarding: %+v", result.Statuses)
		}
		return ""
	}
	if len(result.Statuses) != 1 || result.Statuses[0].State != "active" {
		t.Fatalf("forward not active: %+v", result.Statuses)
	}
	bound := result.Statuses[0].BoundAddress
	if host, port, err := net.SplitHostPort(bound); err != nil || host != "127.0.0.1" || port == "0" {
		t.Fatalf("invalid local listener address: %q", bound)
	}
	return bound
}

func maintenanceStatuses(t *testing.T, client *fixtureControlClient, serverID string) []sshcore.PortForwardStatus {
	t.Helper()
	req := sharedTransportRequest(t.Context(), "/forwards/status?serverId="+url.QueryEscape(serverID), nil)
	var result conn.ForwardsStatusResponse
	if err := maintenanceResponse(client, req, http.StatusOK, &result); err != nil || !result.OK {
		t.Fatalf("forward statuses: %+v, %v", result, err)
	}
	return result.Statuses
}

func maintenanceAssertClosed(t *testing.T, address string) {
	t.Helper()
	var dialer net.Dialer
	if wire, err := dialer.DialContext(t.Context(), "tcp", address); err == nil {
		wire.Close()
		t.Fatalf("listener %s remained active", address)
	}
}

func maintenanceResponse(client *fixtureControlClient, request *http.Request, status int, result any) error {
	res, err := client.do(request)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != status {
		body, readErr := io.ReadAll(res.Body)
		return fmt.Errorf("%s %s: %s, %q (%v)", request.Method, request.URL.Path, res.Status, body, readErr)
	}
	if result != nil {
		return json.NewDecoder(res.Body).Decode(result)
	}
	return nil
}

func serveMaintenanceSession(ctx context.Context, dir, deployScript string, channel ssh.Channel, requests <-chan *ssh.Request) {
	defer channel.Close()
	for req := range requests {
		switch req.Type {
		case "pty-req", "env":
			_ = req.Reply(true, nil)
		case "shell":
			_ = req.Reply(true, nil)
			_, _ = io.WriteString(channel, ptyMarker)
		case "exec":
			var payload struct{ Command string }
			if ssh.Unmarshal(req.Payload, &payload) != nil {
				_ = req.Reply(false, nil)
				return
			}
			_ = req.Reply(true, nil)
			var status uint32
			switch payload.Command {
			case "uname -srm":
				_, _ = io.WriteString(channel, "fixture system\n")
			case deployScript:
				command := exec.CommandContext(ctx, "/bin/sh", "-c", deployScript)
				command.Dir, command.Env = dir, []string{"HOME=" + dir, "PATH=/usr/bin:/bin"}
				command.Stdin, command.Stdout, command.Stderr = channel, channel, channel.Stderr()
				if err := command.Run(); err != nil {
					status = 1
				}
			default:
				status = 2
			}
			_, _ = channel.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{status}))
			return
		default:
			_ = req.Reply(false, nil)
		}
	}
}

func serveMaintenanceForward(ctx context.Context, incoming ssh.NewChannel, expectedPort int) {
	var endpoint struct {
		Host       string
		Port       uint32
		OriginHost string
		OriginPort uint32
	}
	if ssh.Unmarshal(incoming.ExtraData(), &endpoint) != nil || endpoint.Host != "127.0.0.1" || endpoint.Port != uint32(expectedPort) {
		_ = incoming.Reject(ssh.Prohibited, "unexpected fixture endpoint")
		return
	}
	var dialer net.Dialer
	local, err := dialer.DialContext(ctx, "tcp4", net.JoinHostPort(endpoint.Host, strconv.Itoa(expectedPort)))
	if err != nil {
		_ = incoming.Reject(ssh.ConnectionFailed, err.Error())
		return
	}
	defer local.Close()
	wire, requests, err := incoming.Accept()
	if err != nil {
		return
	}
	defer wire.Close()
	go ssh.DiscardRequests(requests)
	upstream := make(chan struct{})
	go func() {
		_, _ = io.Copy(local, wire)
		_ = local.(*net.TCPConn).CloseWrite()
		close(upstream)
	}()
	_, _ = io.Copy(wire, local)
	_ = wire.CloseWrite()
	<-upstream
}

func testScopedTrustReset(t *testing.T, root string) {
	t.Helper()
	const peerID, privateHost = "subnet-fixture", "192.168.47.19"
	listener, signer := startSSHFixture(t, &ssh.ServerConfig{NoClientAuth: true}, nil, serveSharedTransportChannel, nil)
	var dials atomic.Int32
	_, client := maintenanceDaemon(t, root, connsvc.Hooks{
		PeerLookup: func(peer string) (conn.PeerRouteState, bool) {
			return conn.PeerRouteState{LAN: true, Online: true}, peer == peerID
		},
		DialPeerSubnet: func(ctx context.Context, peer, addr string) (net.Conn, error) {
			if peer != peerID || addr != privateHost+":22" {
				return nil, fmt.Errorf("unexpected subnet endpoint %s on %s", addr, peer)
			}
			dials.Add(1)
			var dialer net.Dialer
			return dialer.DialContext(ctx, "tcp4", listener.Addr().String())
		},
	})
	target := conn.Target{
		ServerID: "private-subnet-maintenance", Host: privateHost, Port: 22, Username: "fixture",
		PeerNodeID: peerID, PeerService: proto.PeerServiceSubnet, Engine: conn.EnginePreferSSHCore,
	}
	canonical, _, scope := conn.TrustName(target)
	if canonical == privateHost || scope == "" {
		t.Fatalf("fixture target has no separate subnet trust scope: %s (%s)", canonical, scope)
	}
	maintenanceTrust(t, client, target, signer.PublicKey())
	direct := target
	direct.PeerNodeID, direct.PeerService = "", ""
	maintenanceTrust(t, client, direct, signer.PublicKey())
	first, ticket := maintenancePTY(t, client, target)
	maintenanceReadPTY(t, first)
	closePTY := sharedTransportRequest(t.Context(), "/sessions/"+ticket.SessionID+"/close", nil)
	closePTY.Method = http.MethodPost
	var closed conn.SessionCloseResponse
	if err := maintenanceResponse(client, closePTY, http.StatusOK, &closed); err != nil || !closed.Closed {
		t.Fatalf("close trusted subnet terminal: %+v, %v", closed, err)
	}
	maintenanceAwaitPTYExit(t, first)

	resetTarget := target
	resetTarget.ServerID = "" // The canonical trust scope, not the App's server ID, owns the key.
	payload, err := json.Marshal(struct {
		Target conn.Target `json:"target"`
	}{resetTarget})
	if err != nil {
		t.Fatal(err)
	}
	reset := sharedTransportRequest(t.Context(), "/trust", payload)
	reset.Method = http.MethodDelete
	if err := maintenanceResponse(client, reset, http.StatusNoContent, nil); err != nil {
		t.Fatal(err)
	}
	req := sharedTransportRequest(t.Context(), "/trust", nil)
	var trusted []conn.TrustEntry
	if err := maintenanceResponse(client, req, http.StatusOK, &trusted); err != nil {
		t.Fatal(err)
	}
	directTrustPresent := false
	for _, entry := range trusted {
		if entry.Host == canonical {
			t.Fatalf("scoped entry remained trusted: %+v", entry)
		}
		if entry.Host == privateHost && entry.Port == target.Port && entry.FingerprintSHA256 == ssh.FingerprintSHA256(signer.PublicKey()) {
			directTrustPresent = true
		}
	}
	if !directTrustPresent {
		t.Fatal("reset removed the direct trust entry for the same address")
	}

	events := maintenanceEvents(t, client)
	reconnected, ticket := maintenancePTY(t, client, target)
	wantFingerprint := ssh.FingerprintSHA256(signer.PublicKey())
	prompt, err := maintenanceReadPrompt(events.Body, ticket.SessionID)
	if err != nil || prompt.Kind != sshcore.PromptHostKeyUnknown || prompt.Fingerprint != wantFingerprint {
		t.Fatalf("subnet host key prompt: %+v, %v", prompt, err)
	}
	answer := conn.PromptRespondRequest{Accepted: true}
	if err := sharedTransportPost(t.Context(), client, "/prompts/"+url.PathEscape(prompt.PromptID), answer, nil); err != nil {
		t.Fatal(err)
	}
	maintenanceReadPTY(t, reconnected)
	if dials.Load() != 2 {
		t.Fatalf("expected one trusted dial and one verification dial, got %d", dials.Load())
	}
	t.Log("private subnet fixture: real netd reset by target without a server ID removed only the scoped trust record; the next SSH connection requested the same host fingerprint again")
}

func maintenanceReadPrompt(events io.Reader, sessionID string) (conn.PromptEvent, error) {
	scanner := bufio.NewScanner(events)
	inPrompt := false
	for scanner.Scan() {
		line := scanner.Text()
		if name, ok := strings.CutPrefix(line, "event: "); ok {
			inPrompt = name == string(conn.SSEEventPrompt)
		}
		if data, ok := strings.CutPrefix(line, "data: "); inPrompt && ok {
			var prompt conn.PromptEvent
			if err := json.Unmarshal([]byte(data), &prompt); err != nil {
				return conn.PromptEvent{}, err
			}
			if prompt.SessionID == sessionID {
				return prompt, nil
			}
		}
	}
	return conn.PromptEvent{}, errors.Join(scanner.Err(), io.ErrUnexpectedEOF)
}
