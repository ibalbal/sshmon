//go:build unix

package mobile

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/sys/unix"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

const (
	runtimeHTTPBase     = "http://conn.local/v1/conn/"
	runtimeTestTimeout  = 10 * time.Second
	runtimeExecScript   = "run fixture"
	runtimeExecUser     = "fixture"
	runtimeExecPassword = "test-password"
)

func TestRuntimeConnectSSHExecAndPrompt(t *testing.T) {
	target, fingerprint := startRuntimeSSHFixture(t)
	rt := newTestRuntime(t)
	client := runtimeHTTPClient(t, rt)

	var plan conn.RoutePlan
	runtimeJSON(t, client, http.MethodPost, "plan", target, http.StatusOK, &plan)
	if len(plan.Candidates) != 1 || plan.Candidates[0].Kind != proto.RouteLAN || plan.Candidates[0].Engine != proto.EngineSSHCore {
		t.Fatalf("SSH plan candidates = %+v", plan.Candidates)
	}
	events := runtimeEvents(t, client)
	ticket := runtimeExecTicket(t, client, target)
	if ticket.Ticket == "" || ticket.SessionID == "" {
		t.Fatalf("invalid exec ticket: %+v", ticket)
	}

	state := runtimeEvent[conn.StateEvent](t, events, string(conn.SSEEventState))
	if state.SessionID != ticket.SessionID || state.State != conn.SessionStateConnecting {
		t.Fatalf("SSE connection snapshot = %+v", state)
	}

	stream := openRuntimeStream(t, client, conn.StreamKindExec, ticket.Ticket)
	prompt := runtimeEvent[runtimeHostPrompt](t, events, string(conn.SSEEventPrompt))
	if prompt.SessionID != ticket.SessionID || prompt.Kind != string(conn.ErrCodeHostKeyUnknown) ||
		prompt.PromptID == "" || prompt.Fingerprint != fingerprint {
		t.Fatalf("unexpected host-key prompt: %+v", prompt)
	}
	runtimeJSON(t, client, http.MethodPost, "prompts/"+url.PathEscape(prompt.PromptID),
		conn.PromptRespondRequest{Accepted: true, Remember: true}, http.StatusNoContent, nil)
	closed := runtimeEvent[conn.PromptClosedEvent](t, events, string(conn.SSEEventPromptClosed))
	if closed.SessionID != ticket.SessionID || closed.PromptID != prompt.PromptID || closed.Reason != conn.PromptClosedAnswered {
		t.Fatalf("host-key prompt closed event = %+v", closed)
	}
	answerRuntimeCredential(t, client, events)
	assertRuntimeExecFrames(t, stream)
}

func TestRuntimeConnectReleasesDescriptorsAndGoroutines(t *testing.T) {
	rt := newTestRuntime(t)
	beforeFDs := runtimeDescriptorCount(t)
	beforeGoroutines := runtime.NumGoroutine()
	for i := 0; i < 100; i++ {
		fd, err := rt.Connect()
		if err != nil {
			t.Fatalf("Connect #%d: %v", i+1, err)
		}
		flags, flagErr := unix.FcntlInt(uintptr(fd), unix.F_GETFD, 0)
		closeErr := unix.Close(fd)
		if flagErr != nil || closeErr != nil || flags&unix.FD_CLOEXEC == 0 {
			t.Fatalf("Swift socket #%d flags=%#x, get=%v, close=%v", i+1, flags, flagErr, closeErr)
		}
	}
	for deadline := time.Now().Add(runtimeTestTimeout); ; {
		afterFDs, afterGoroutines := runtimeDescriptorCount(t), runtime.NumGoroutine()
		if afterFDs <= beforeFDs && afterGoroutines <= beforeGoroutines {
			t.Logf("100 connections closed, descriptors %d → %d, goroutines %d → %d",
				beforeFDs, afterFDs, beforeGoroutines, afterGoroutines)
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("descriptors %d → %d, goroutines %d → %d after closing 100 connections",
				beforeFDs, afterFDs, beforeGoroutines, afterGoroutines)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func runtimeDescriptorCount(t *testing.T) int {
	t.Helper()
	dir, err := os.Open("/dev/fd")
	if err != nil {
		t.Fatal(err)
	}
	defer dir.Close()
	// Read names without stat calls, since an HTTP worker can close a
	// descriptor between its appearance in the directory and a lookup.
	names, err := dir.Readdirnames(-1)
	if err != nil {
		t.Fatal(err)
	}
	return len(names)
}

func newTestRuntime(t *testing.T) *Runtime {
	t.Helper()
	rt, err := newRuntime(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { rt.Close() })
	return rt
}

func runtimeHTTPClient(t *testing.T, rt *Runtime) *http.Client {
	t.Helper()
	transport := &http.Transport{
		DisableKeepAlives: true,
		DialContext: func(context.Context, string, string) (net.Conn, error) {
			fd, err := rt.Connect()
			if err != nil {
				return nil, err
			}
			file := os.NewFile(uintptr(fd), "swift-conn-test")
			defer file.Close()
			wire, err := net.FileConn(file)
			if err != nil {
				return nil, err
			}
			if err := wire.SetDeadline(time.Now().Add(runtimeTestTimeout)); err != nil {
				_ = wire.Close()
				return nil, err
			}
			return wire, nil
		},
	}
	t.Cleanup(transport.CloseIdleConnections)
	client := &http.Client{Transport: transport}
	runtimeJSON(t, client, http.MethodGet, "hello", nil, http.StatusOK, nil)
	return client
}

type runtimeHostPrompt struct {
	SessionID, PromptID, Kind, Fingerprint string
}

const runtimeRevision = "2b9f3c1e-6d4a-4e8b-9a7c-5f1e0d2c3b4a"

func runtimeExecTicket(t *testing.T, client *http.Client, target conn.ConnectionTarget) conn.TicketResponse {
	t.Helper()
	target.CredentialRevision = runtimeRevision
	var ticket conn.TicketResponse
	runtimeJSON(t, client, http.MethodPost, "ticket", conn.TicketRequest{
		RequestID: "runtime-exec", Target: target, Kind: conn.StreamKindExec,
		Exec: &conn.ExecTicketOptions{Command: runtimeExecScript},
	}, http.StatusOK, &ticket)
	return ticket
}

func answerRuntimeCredential(t *testing.T, client *http.Client, events *bufio.Scanner) {
	t.Helper()
	prompt := runtimeEvent[conn.CredentialPrompt](t, events, string(conn.SSEEventPrompt))
	if prompt.Kind != "credential" || prompt.PromptID == "" || prompt.FlightID == "" || prompt.CredentialRevision != runtimeRevision || !slices.Equal(prompt.RequestIDs, []string{"runtime-exec"}) || !slices.Equal(prompt.Need, []string{"password"}) {
		t.Fatalf("unexpected credential prompt: %+v", prompt)
	}
	runtimeJSON(t, client, http.MethodPost, "prompts/"+url.PathEscape(prompt.PromptID),
		conn.PromptRespondRequest{Result: sshcore.CredentialAvailable, Password: runtimeExecPassword}, http.StatusNoContent, nil)
	result := runtimeEvent[conn.AuthResult](t, events, string(conn.SSEEventAuthResult))
	if result.FlightID != prompt.FlightID || !slices.Equal(result.Endpoints, []conn.AuthResultEndpoint{{Index: 0, PromptID: prompt.PromptID, PasswordAccepted: true}}) {
		t.Fatalf("unexpected exec auth result: %+v", result)
	}
}

func runtimeJSON(t *testing.T, client *http.Client, method, path string, request any, status int, response any) {
	t.Helper()
	var body io.Reader
	if request != nil {
		data, err := json.Marshal(request)
		if err != nil {
			t.Fatal(err)
		}
		body = bytes.NewReader(data)
	}
	req, err := http.NewRequest(method, runtimeHTTPBase+path, body)
	if err != nil {
		t.Fatal(err)
	}
	if request != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp := runtimeRequest(t, client, req, status)
	defer resp.Body.Close()
	if response != nil {
		if err := json.NewDecoder(resp.Body).Decode(response); err != nil {
			t.Fatalf("decode %s: %v", path, err)
		}
	}
}

func runtimeRequest(t *testing.T, client *http.Client, req *http.Request, status int) *http.Response {
	t.Helper()
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	req.Header.Set("AirTTY-Instance", "mobile-runtime")
	req.Header.Set(proto.ControlClientHeader, "app")
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("%s %s: %v", req.Method, req.URL.Path, err)
	}
	if resp.Header.Get("AirTTY-Instance") == "" {
		t.Fatalf("%s omitted AirTTY-Instance", req.URL.Path)
	}
	if resp.StatusCode != status {
		body, _ := io.ReadAll(resp.Body)
		_ = resp.Body.Close()
		t.Fatalf("%s %s = %s %s, want status %d", req.Method, req.URL.Path, resp.Status, body, status)
	}
	return resp
}

func runtimeEvents(t *testing.T, client *http.Client) *bufio.Scanner {
	t.Helper()
	req, err := http.NewRequest(http.MethodGet, runtimeHTTPBase+"events?provider=1", nil)
	if err != nil {
		t.Fatal(err)
	}
	resp := runtimeRequest(t, client, req, http.StatusOK)
	t.Cleanup(func() { _ = resp.Body.Close() })
	if contentType := resp.Header.Get("Content-Type"); !strings.HasPrefix(contentType, "text/event-stream") {
		t.Fatalf("SSE content type = %q", contentType)
	}
	return bufio.NewScanner(resp.Body)
}

func runtimeEvent[T any](t *testing.T, lines *bufio.Scanner, want string) T {
	t.Helper()
	var kind, data string
	var hasID bool
	for lines.Scan() {
		line := lines.Text()
		switch {
		case strings.HasPrefix(line, "id: "):
			epoch, seq, ok := strings.Cut(strings.TrimPrefix(line, "id: "), ":")
			_, err := strconv.ParseUint(seq, 10, 64)
			if !ok || epoch == "" || err != nil {
				t.Fatalf("invalid SSE id line %q: %v", line, err)
			}
			hasID = true
		case strings.HasPrefix(line, "event: "):
			kind = strings.TrimPrefix(line, "event: ")
		case strings.HasPrefix(line, "data: "):
			data = strings.TrimPrefix(line, "data: ")
		case line == "":
			if kind == want {
				directed := kind == string(conn.SSEEventPrompt) || kind == string(conn.SSEEventPromptClosed) || kind == string(conn.SSEEventAuthResult)
				if directed == hasID {
					t.Fatalf("unexpected SSE id presence for %s", kind)
				}
				return decodeRuntimeFrame[T](t, []byte(data))
			}
			kind, data, hasID = "", "", false
		}
	}
	t.Fatalf("SSE stream ended while waiting for %q: %v", want, lines.Err())
	var zero T
	return zero
}

func openRuntimeStream(t *testing.T, client *http.Client, kind conn.StreamKind, ticket string) io.ReadWriteCloser {
	t.Helper()
	path := "stream/" + string(kind) + "?ticket=" + url.QueryEscape(ticket)
	req, err := http.NewRequest(http.MethodGet, runtimeHTTPBase+path, nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "sshmon-bridge")
	resp := runtimeRequest(t, client, req, http.StatusSwitchingProtocols)
	t.Cleanup(func() { _ = resp.Body.Close() })
	if upgrade := resp.Header.Get("Upgrade"); upgrade != "sshmon-bridge" {
		t.Fatalf("unexpected stream upgrade %q", upgrade)
	}
	stream, ok := resp.Body.(io.ReadWriteCloser)
	if !ok {
		t.Fatalf("upgraded body %T is not bidirectional", resp.Body)
	}
	return stream
}

func decodeRuntimeFrame[T any](t *testing.T, payload []byte) T {
	t.Helper()
	var result T
	if err := json.Unmarshal(payload, &result); err != nil {
		t.Fatalf("decode %T from %q: %v", result, payload, err)
	}
	return result
}

func assertRuntimeExecFrames(t *testing.T, stream io.Reader) {
	t.Helper()
	kind, payload, err := frame.Read(stream)
	if err != nil || kind != conn.ExecFrameRoute {
		t.Fatalf("exec first frame = %d %s %v", kind, payload, err)
	}
	route := decodeRuntimeFrame[conn.RouteInfo](t, payload)
	if route.Kind != proto.RouteLAN || route.Engine != proto.EngineSSHCore || route.RTTms < 0 {
		t.Fatalf("exec route = %+v", route)
	}
	var stdout, stderr strings.Builder
	for {
		kind, payload, err = frame.Read(stream)
		if err != nil {
			t.Fatalf("read SSH exec frame: %v", err)
		}
		switch kind {
		case conn.ExecFrameStdout:
			stdout.Write(payload)
		case conn.ExecFrameStderr:
			stderr.Write(payload)
		case conn.ExecFrameExit:
			exit := decodeRuntimeFrame[conn.ExecExitPayload](t, payload)
			if exit.ExitCode == nil || *exit.ExitCode != 7 || exit.Error != nil ||
				stdout.String() != runtimeExecScript+"\n" || stderr.String() != "fixture stderr\n" {
				t.Fatalf("exec exit = %+v, stdout = %q, stderr = %q", exit, stdout.String(), stderr.String())
			}
			return
		default:
			t.Fatalf("unexpected exec frame %d: %s", kind, payload)
		}
	}
}

func startRuntimeSSHFixture(t *testing.T) (conn.ConnectionTarget, string) {
	t.Helper()
	_, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(private)
	if err != nil {
		t.Fatal(err)
	}
	config := &ssh.ServerConfig{
		PasswordCallback: func(meta ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
			if meta.User() == runtimeExecUser && string(password) == runtimeExecPassword {
				return nil, nil
			}
			return nil, errors.New("invalid fixture credentials")
		},
	}
	config.AddHostKey(signer)
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		wire, acceptErr := listener.Accept()
		if acceptErr == nil {
			defer wire.Close()
			_ = wire.SetDeadline(time.Now().Add(runtimeTestTimeout))
			serveRuntimeSSHFixture(wire, config)
		}
	}()
	t.Cleanup(func() {
		_ = listener.Close()
		<-done
	})
	addr := listener.Addr().(*net.TCPAddr)
	return conn.ConnectionTarget{
		ServerID: "mobile-exec-fixture", Host: addr.IP.String(), Port: addr.Port,
		Username: runtimeExecUser, AuthMethod: "password",
	}, ssh.FingerprintSHA256(signer.PublicKey())
}

func serveRuntimeSSHFixture(wire net.Conn, config *ssh.ServerConfig) {
	server, channels, requests, err := ssh.NewServerConn(wire, config)
	if err != nil {
		return
	}
	defer server.Close()
	go ssh.DiscardRequests(requests)
	for channel := range channels {
		if channel.ChannelType() != "session" {
			_ = channel.Reject(ssh.UnknownChannelType, "expected session")
			continue
		}
		stream, requests, err := channel.Accept()
		if err == nil {
			serveRuntimeSSHExec(stream, requests)
		}
	}
}

func serveRuntimeSSHExec(stream ssh.Channel, requests <-chan *ssh.Request) {
	defer stream.Close()
	for request := range requests {
		if request.Type != "exec" {
			_ = request.Reply(false, nil)
			continue
		}
		_ = request.Reply(true, nil)
		_, _ = io.Copy(stream, stream)
		_, _ = io.WriteString(stream.Stderr(), "fixture stderr\n")
		_, _ = stream.SendRequest("exit-status", false, ssh.Marshal(struct{ Code uint32 }{7}))
		return
	}
}

func TestRuntimeControlProtocol(t *testing.T) {
	rt := newTestRuntime(t)
	client := runtimeHTTPClient(t, rt)
	resp, err := client.Get(runtimeHTTPBase + "hello")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var api conn.APIError
	if err := json.NewDecoder(resp.Body).Decode(&api); err != nil || resp.StatusCode != http.StatusPreconditionFailed || api.Code != conn.ErrCodeUpgradeRequired || api.Upgrade == nil || api.Upgrade.Target != "app" {
		t.Fatalf("runtime accepted versionless client: %s %+v %v", resp.Status, api, err)
	}
	var hello proto.ControlHello
	runtimeJSON(t, client, http.MethodGet, "hello", nil, http.StatusOK, &hello)
	if hello.InstanceID == "" || hello.InstanceID != resp.Header.Get("AirTTY-Instance") || hello.Protocol.ProtocolVersion != proto.ControlProtocolVersion {
		t.Fatalf("runtime hello: %+v", hello)
	}
	t.Logf("cbridge GET /v1/conn/hello AirTTY-Protocol=%s -> 200, unversioned -> 412", proto.ControlProtocolVersion)
}
