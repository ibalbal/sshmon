//go:build darwin || linux

package e2e

import (
	"bufio"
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
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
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
	destination := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, "via shared SSH")
	}))
	t.Cleanup(destination.Close)
	port := destination.Listener.Addr().(*net.TCPAddr).Port
	listener, signer := startSSHFixture(t, config, func() { dials.Add(1) }, serveSharedTransportChannel, func(channel ssh.NewChannel) {
		serveMaintenanceForward(t.Context(), channel, port)
	})
	target := conn.ConnectionTarget{
		ServerID: "shared-password", CredentialRevision: uuid.NewString(),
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
	events, err := client.do(sharedTransportRequest(ctx, "/events?provider=1", nil))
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

	// The first PTY authenticates once. Subsequent streams reuse its transport.
	pty, ticket := maintenancePTY(t, client, target)
	scanner := bufio.NewScanner(events.Body)
	prompts, err := completeSharedTransportAuth(ctx, client, scanner, map[string]conn.StreamKind{ticket.SessionID: conn.StreamKindPTY})
	if err != nil || prompts != 1 {
		t.Fatalf("shared PTY startup: prompts=%d, err=%v", prompts, err)
	}
	readPTYSession(t, pty)
	tickets := []conn.TicketRequest{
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
		request.RequestID = uuid.NewString()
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
	streams := map[conn.StreamKind]io.ReadWriteCloser{conn.StreamKindPTY: pty}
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
	extra, err := completeSharedTransportAuth(ctx, client, scanner, pending)
	prompts += extra
	if err != nil {
		t.Fatal(err)
	}
	checkSharedTransportTraffic(t, streams)
	checkSharedForward(t, ctx, client, target, port)
	t.Logf("PTY, concurrent SFTP, monitor, exec and forward on real netd on Unix socket: TCP dials=%d, SSH password callbacks=%d, SSE password prompts=%d", dials.Load(), authCalls.Load(), prompts)
	if dials.Load() != 1 || authCalls.Load() != 1 || prompts != 1 {
		t.Fatal("expected one TCP connection, one SSH authentication, and one password prompt")
	}
}

func checkSharedForward(t *testing.T, ctx context.Context, client *fixtureControlClient, target conn.ConnectionTarget, port int) {
	t.Helper()
	rule := sshcore.PortForwardRule{ID: "shared", Enabled: true, Kind: "local", BindHost: "127.0.0.1", TargetHost: "127.0.0.1", TargetPort: port}
	req := conn.ForwardsSyncRequest{ServerID: target.ServerID, Target: &target, RequestID: uuid.NewString(), Rules: []sshcore.PortForwardRule{rule}}
	var result conn.ForwardsSyncResponse
	if err := sharedTransportPost(ctx, client, "/forwards/sync", req, &result); err != nil || !result.OK || len(result.Statuses) != 1 || result.Statuses[0].State != "active" {
		t.Fatalf("shared forward: %+v, err=%v", result, err)
	}
	url := "http://" + result.Statuses[0].BoundAddress
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		t.Fatal(err)
	}
	resp, err := http.DefaultClient.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil || string(data) != "via shared SSH" {
		t.Fatalf("shared forward: %q %v", data, err)
	}
	maintenanceSync(t, client, conn.ForwardsSyncRequest{ServerID: target.ServerID, Rules: []sshcore.PortForwardRule{}})
}

func completeSharedTransportAuth(ctx context.Context, client *fixtureControlClient, scanner *bufio.Scanner, pending map[string]conn.StreamKind) (int, error) {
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
			var prompt conn.CredentialPrompt
			if err := json.Unmarshal([]byte(data), &prompt); err != nil {
				return prompts, err
			}
			if prompt.Kind != "credential" || len(prompt.Need) != 1 || prompt.Need[0] != "password" || len(prompt.RequestIDs) == 0 {
				return prompts, fmt.Errorf("unexpected prompt %q, need %v", prompt.Kind, prompt.Need)
			}
			prompts++
			answer := conn.PromptRespondRequest{Result: sshcore.CredentialAvailable, Password: fixturePassword}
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
