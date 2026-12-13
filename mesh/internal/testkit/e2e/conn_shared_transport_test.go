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
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
)

const (
	fixturePassword      = "fixture-only"
	ptyMarker            = "fixture PTY\n"
	execMarker           = "fixture exec\n"
	monitorMarker        = "SM2\t{\"kind\":\"fixture\"}\n"
	fixtureClientKind    = "cli"
	fixtureClientVersion = "e2e-test"
)

func testSharedPasswordTransport(t *testing.T, root string) {
	var dials, authCalls atomic.Int32
	config := &ssh.ServerConfig{
		PasswordCallback: func(meta ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
			authCalls.Add(1)
			if meta.User() != "fixture" || string(password) != fixturePassword {
				return nil, errors.New("incorrect fixture credential")
			}
			return nil, nil
		},
	}
	listener, signer := startSSHFixture(t, config, func() { dials.Add(1) }, serveSharedTransportChannel, nil)
	target := conn.Target{
		Host: "127.0.0.1", Port: listener.Addr().(*net.TCPAddr).Port, Username: "fixture",
		AuthMethod: "password", BypassOverride: proto.BypassOff,
	}

	// The smoke script supplies a short temporary path for the Unix socket.
	dir, err := os.MkdirTemp(root, "q47-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	socket := filepath.Join(dir, "netd.sock")
	client := sharedTransportClient(t, dir, socket)
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	trust := conn.TrustAcceptRequest{Host: target.Host, Port: target.Port, PublicKey: string(ssh.MarshalAuthorizedKey(signer.PublicKey()))}
	if err := sharedTransportPost(ctx, client, "/trust", trust, nil); err != nil {
		t.Fatal(err)
	}
	events, err := client.do(sharedTransportRequest(ctx, "/events", nil))
	if err != nil {
		t.Fatal(err)
	}
	defer events.Body.Close()
	if events.StatusCode != http.StatusOK {
		t.Fatalf("events status = %s", events.Status)
	}
	if epoch := events.Header.Get("AirTTY-Event-Epoch"); epoch != client.instanceID {
		t.Fatalf("events AirTTY-Event-Epoch = %q, want %q", epoch, client.instanceID)
	}

	tickets := []conn.TicketRequest{
		{Target: target, Kind: conn.StreamKindPTY, PTY: &conn.PTYTicketOptions{Cols: 80, Rows: 24, Term: "xterm"}},
		{Target: target, Kind: conn.StreamKindSFTP},
		{Target: target, Kind: conn.StreamKindMonitor, Monitor: &conn.MonitorTicketOptions{BasicScript: monitorMarker}},
		{Target: target, Kind: conn.StreamKindExec, Exec: &conn.ExecTicketOptions{Command: execMarker}},
	}
	type upgradeResult struct {
		wire io.ReadWriteCloser
		kind conn.StreamKind
		err  error
	}
	opened := make(chan upgradeResult, len(tickets))
	pending := make(map[string]conn.StreamKind, len(tickets))
	for _, request := range tickets {
		var ticket conn.TicketResponse
		if err := sharedTransportPost(ctx, client, "/ticket", request, &ticket); err != nil {
			t.Fatal(err)
		}
		pending[ticket.SessionID] = request.Kind
		go func(kind conn.StreamKind, token string) {
			wire, err := openSharedTransportStream(ctx, client, kind, token)
			if wire != nil {
				context.AfterFunc(ctx, func() { _ = wire.Close() })
			}
			opened <- upgradeResult{wire, kind, err}
		}(request.Kind, ticket.Ticket)
	}
	streams := make(map[conn.StreamKind]io.ReadWriteCloser, len(tickets))
	for range tickets {
		select {
		case result := <-opened:
			if result.err != nil {
				t.Fatalf("upgrade %s: %v", result.kind, result.err)
			}
			streams[result.kind] = result.wire
			defer result.wire.Close()
		case <-ctx.Done():
			t.Fatal(ctx.Err())
		}
	}
	// None of the four concurrent upgrades was given a password in its ticket.
	// Only answer prompts once all four streams have reached netd.
	prompts, err := completeSharedTransportAuth(ctx, client, events.Body, pending)
	if err != nil {
		t.Fatal(err)
	}
	checkSharedTransportTraffic(t, streams)
	t.Logf("concurrent PTY, SFTP, monitor, exec via real netd on Unix socket: TCP dials=%d, SSH password callbacks=%d, SSE password prompts=%d", dials.Load(), authCalls.Load(), prompts)
	if dials.Load() != 1 || authCalls.Load() != 1 || prompts != 1 {
		t.Fatal("expected one TCP connection, one SSH authentication, and one password prompt")
	}
}

type fixtureControlClient struct {
	httpClient *http.Client
	once       sync.Once
	instanceID string
	helloErr   error
}

func sharedTransportClient(t *testing.T, dir, socket string) *fixtureControlClient {
	t.Helper()
	startFixtureDaemon(t, netd.Config{
		StateDir: dir, ControlSocket: socket, LANMulticastPort: -1, DisableHardwareMachineID: true,
	})
	return fixtureSocketClient(t, socket)
}

func fixtureSocketClient(t *testing.T, socket string) *fixtureControlClient {
	t.Helper()
	var dialer net.Dialer
	transport := &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			wire, err := dialer.DialContext(ctx, "unix", socket)
			if err == nil {
				// Bound reads on hijacked connections too.
				_ = wire.SetDeadline(time.Now().Add(15 * time.Second))
			}
			return wire, err
		},
	}
	t.Cleanup(transport.CloseIdleConnections)
	client := &fixtureControlClient{httpClient: &http.Client{Transport: transport}}
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	if err := client.ensureHello(ctx); err != nil {
		t.Fatal(err)
	}
	return client
}

func newControlRequest(ctx context.Context, method, fullPath string, payload []byte) *http.Request {
	var body io.Reader
	if payload != nil {
		body = bytes.NewReader(payload)
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://localhost"+fullPath, body)
	if err != nil {
		panic(err)
	}
	proto.SetControlRequestHeaders(req.Header, fixtureClientKind, fixtureClientVersion)
	if payload != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	return req
}

func (c *fixtureControlClient) ensureHello(ctx context.Context) error {
	c.once.Do(func() {
		req := newControlRequest(ctx, http.MethodGet, proto.ControlHelloPath, nil)
		res, err := c.httpClient.Do(req)
		if err != nil {
			c.helloErr = fmt.Errorf("control hello failed: %w", err)
			return
		}
		defer res.Body.Close()
		if res.StatusCode != http.StatusOK {
			var api conn.APIError
			_ = json.NewDecoder(res.Body).Decode(&api)
			c.helloErr = fmt.Errorf("GET %s: %s (%s)", proto.ControlHelloPath, res.Status, api.Code)
			return
		}
		var hello proto.ControlHello
		if err := json.NewDecoder(res.Body).Decode(&hello); err != nil {
			c.helloErr = fmt.Errorf("decode control hello: %w", err)
			return
		}
		instance := res.Header.Get(proto.ControlInstanceHeader)
		upgrade, err := proto.ValidateControlHello(
			proto.ControlProtocolHandshake(fixtureClientKind, fixtureClientVersion),
			hello,
			instance,
		)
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
	return c.helloErr
}

func (c *fixtureControlClient) do(req *http.Request) (*http.Response, error) {
	if err := c.ensureHello(req.Context()); err != nil {
		return nil, err
	}
	res, err := c.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	if got := res.Header.Get(proto.ControlInstanceHeader); got != c.instanceID {
		_ = res.Body.Close()
		return nil, fmt.Errorf("%s %s: %s = %q, want %q", req.Method, req.URL.Path, proto.ControlInstanceHeader, got, c.instanceID)
	}
	return res, nil
}

func sharedTransportRequest(ctx context.Context, path string, payload []byte) *http.Request {
	method := http.MethodGet
	if payload != nil {
		method = http.MethodPost
	}
	return newControlRequest(ctx, method, "/v1/conn"+path, payload)
}

func sharedTransportPost(ctx context.Context, client *fixtureControlClient, path string, value, out any) error {
	payload, err := json.Marshal(value)
	if err != nil {
		return err
	}
	res, err := client.do(sharedTransportRequest(ctx, path, payload))
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if out == nil && res.StatusCode == http.StatusNoContent {
		return nil
	}
	if out != nil && res.StatusCode == http.StatusOK {
		return json.NewDecoder(res.Body).Decode(out)
	}
	var api conn.APIError
	_ = json.NewDecoder(res.Body).Decode(&api)
	return fmt.Errorf("POST %s: %s (%s)", path, res.Status, api.Code)
}

func openSharedTransportStream(ctx context.Context, client *fixtureControlClient, kind conn.StreamKind, token string) (io.ReadWriteCloser, error) {
	req := sharedTransportRequest(ctx, "/stream/"+string(kind)+"?ticket="+url.QueryEscape(token), nil)
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "sshmon-bridge")
	res, err := client.do(req)
	if err != nil {
		return nil, err
	}
	if stream, ok := res.Body.(io.ReadWriteCloser); ok && res.StatusCode == http.StatusSwitchingProtocols && res.Header.Get("Upgrade") == "sshmon-bridge" {
		return stream, nil
	}
	_ = res.Body.Close()
	return nil, fmt.Errorf("invalid stream upgrade: %s", res.Status)
}

func completeSharedTransportAuth(ctx context.Context, client *fixtureControlClient, events io.Reader, pending map[string]conn.StreamKind) (int, error) {
	scanner := bufio.NewScanner(events)
	var event string
	var prompts int
	for scanner.Scan() {
		line := scanner.Text()
		if kind, ok := strings.CutPrefix(line, "event: "); ok {
			event = kind
		}
		data, ok := strings.CutPrefix(line, "data: ")
		if !ok {
			continue
		}
		switch event {
		case string(conn.SSEEventPrompt):
			var prompt conn.PromptEvent
			if err := json.Unmarshal([]byte(data), &prompt); err != nil {
				return prompts, err
			}
			if _, ok := pending[prompt.SessionID]; !ok || prompt.Kind != "password" {
				return prompts, fmt.Errorf("unexpected prompt %q for %s", prompt.Kind, prompt.SessionID)
			}
			prompts++
			answer := conn.PromptRespondRequest{Accepted: true, Secret: fixturePassword}
			if err := sharedTransportPost(ctx, client, "/prompts/"+url.PathEscape(prompt.PromptID), answer, nil); err != nil {
				return prompts, err
			}
		case string(conn.SSEEventState):
			var state conn.StateEvent
			if err := json.Unmarshal([]byte(data), &state); err != nil {
				return prompts, err
			}
			kind, ok := pending[state.SessionID]
			if !ok {
				continue
			}
			switch state.State {
			case conn.SessionStateConnected:
				delete(pending, state.SessionID)
				if len(pending) == 0 {
					return prompts, nil
				}
			case conn.SessionStateFailed, conn.SessionStateClosed:
				return prompts, fmt.Errorf("stream %s ended before connecting: %v", kind, state.Error)
			}
		}
	}
	return prompts, fmt.Errorf("events ended with %d streams pending: %w", len(pending), errors.Join(scanner.Err(), ctx.Err(), io.ErrUnexpectedEOF))
}

func checkSharedTransportTraffic(t *testing.T, streams map[conn.StreamKind]io.ReadWriteCloser) {
	t.Helper()
	for {
		kind, data, err := frame.Read(streams[conn.StreamKindPTY])
		if err != nil {
			t.Fatal(err)
		}
		if kind == proto.PTYFrameData {
			if string(data) != ptyMarker {
				t.Fatalf("PTY output = %q", data)
			}
			break
		}
	}
	var stdout strings.Builder
	for {
		kind, data, err := frame.Read(streams[conn.StreamKindExec])
		if err != nil {
			t.Fatal(err)
		}
		if kind == conn.ExecFrameStdout {
			stdout.Write(data)
		}
		if kind == conn.ExecFrameExit {
			var exit conn.ExecExitPayload
			if err := json.Unmarshal(data, &exit); err != nil || exit.ExitCode == nil || *exit.ExitCode != 0 || exit.Error != nil || stdout.String() != execMarker {
				t.Fatalf("exec exit = %s, stdout = %q, decode error = %v", data, stdout.String(), err)
			}
			break
		}
	}
	monitor := bufio.NewReader(streams[conn.StreamKindMonitor])
	if route, err := monitor.ReadString('\n'); err != nil || !strings.HasPrefix(route, "SM2\t{\"kind\":\"route\"") {
		t.Fatalf("monitor route = %q, error = %v", route, err)
	}
	if sample, err := monitor.ReadString('\n'); err != nil || sample != monitorMarker {
		t.Fatalf("monitor sample = %q, error = %v", sample, err)
	}
	wire := streams[conn.StreamKindSFTP]
	client, err := sftp.NewClientPipe(wire, wire)
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	if path, err := client.Getwd(); err != nil || !filepath.IsAbs(path) {
		t.Fatalf("SFTP realpath: %q, %v", path, err)
	}
}

func serveSharedTransportChannel(channel ssh.Channel, requests <-chan *ssh.Request) {
	defer channel.Close()
	for req := range requests {
		switch req.Type {
		case "pty-req":
			_ = req.Reply(true, nil)
		case "shell":
			_ = req.Reply(true, nil)
			_, _ = io.WriteString(channel, ptyMarker)
		case "subsystem":
			var payload struct{ Name string }
			if ssh.Unmarshal(req.Payload, &payload) != nil || payload.Name != "sftp" {
				_ = req.Reply(false, nil)
				continue
			}
			server, err := sftp.NewServer(channel)
			_ = req.Reply(err == nil, nil)
			if err == nil {
				_ = server.Serve()
				_ = server.Close()
			}
			return
		case "exec":
			var payload struct{ Command string }
			if ssh.Unmarshal(req.Payload, &payload) != nil || payload.Command != "LC_ALL=C sh -s" {
				_ = req.Reply(false, nil)
				continue
			}
			_ = req.Reply(true, nil)
			data, err := io.ReadAll(io.LimitReader(channel, 256))
			switch {
			case err == nil && strings.TrimSpace(string(data)) == strings.TrimSpace(execMarker):
				_, _ = io.WriteString(channel, execMarker)
				_, _ = channel.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{}))
				return
			case err == nil && strings.TrimSpace(string(data)) == strings.TrimSpace(monitorMarker):
				_, _ = io.WriteString(channel, monitorMarker)
			default:
				_, _ = channel.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{2}))
				return
			}
		default:
			_ = req.Reply(false, nil)
		}
	}
}
