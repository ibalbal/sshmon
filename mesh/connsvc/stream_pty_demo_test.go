//go:build darwin || linux

package connsvc_test

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"syscall"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
)

type demoTransport struct{ *http.Transport }

func (tr demoTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	req := r.Clone(r.Context())
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	return tr.Transport.RoundTrip(req)
}

type demoClient struct {
	HTTP   *http.Client
	Target conn.ConnectionTarget
}

func newDemoClient(t *testing.T, socket, addr string) demoClient {
	t.Helper()
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		t.Fatal(err)
	}
	n, err := strconv.Atoi(port)
	if err != nil {
		t.Fatal(err)
	}
	transport := &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		var dialer net.Dialer
		c, err := dialer.DialContext(ctx, "unix", socket)
		if err != nil {
			return nil, err
		}
		if err := c.SetDeadline(time.Now().Add(15 * time.Second)); err != nil {
			c.Close()
			return nil, err
		}
		return c, nil
	}}
	t.Cleanup(transport.CloseIdleConnections)
	return demoClient{&http.Client{Transport: demoTransport{transport}}, conn.ConnectionTarget{
		Host: host, Port: n, Username: "fixture", IdentityAgent: "none", Engine: conn.EnginePreferSSHCore,
	}}
}

const demoAPI = "http://unix/v1/conn/"

func demoJSON(t *testing.T, resp *http.Response, out any) {
	t.Helper()
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		data, err := io.ReadAll(resp.Body)
		t.Fatalf("%s: %s (%v)", resp.Status, data, err)
	}
	if err := json.NewDecoder(resp.Body).Decode(out); err != nil {
		t.Fatal(err)
	}
}

func (c demoClient) open(t *testing.T, resume *conn.PTYResumeOptions) (io.ReadWriteCloser, conn.PTYSessionControlMessage) {
	t.Helper()
	request := conn.TicketRequest{
		Target: c.Target, Kind: conn.StreamKindPTY,
		PTY: &conn.PTYTicketOptions{Cols: 100, Rows: 32, Name: "demo", Resume: resume},
	}
	if resume == nil {
		request.RequestID = demoRequestID(t)
		request.QuickConnectActionID = demoRequestID(t)
		request.Target.CredentialRevision = "2b9f3c1e-6d4a-4e8b-9a7c-5f1e0d2c3b4a" // the QuickConnect action's revision (B.21 K1-1)
	}
	body, err := json.Marshal(request)
	if err != nil {
		t.Fatal(err)
	}
	post, err := http.NewRequestWithContext(t.Context(), http.MethodPost, demoAPI+"ticket", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	post.Header.Set("Content-Type", "application/json")
	resp, err := c.HTTP.Do(post)
	if err != nil {
		t.Fatal(err)
	}
	var ticket conn.TicketResponse
	demoJSON(t, resp, &ticket)
	req, err := http.NewRequestWithContext(t.Context(), http.MethodGet, demoAPI+"stream/pty?ticket="+url.QueryEscape(ticket.Ticket), nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "sshmon-bridge")
	resp, err = c.HTTP.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { resp.Body.Close() })
	wire, ok := resp.Body.(io.ReadWriteCloser)
	if resp.StatusCode != http.StatusSwitchingProtocols || !ok {
		t.Fatalf("stream upgrade: %s", resp.Status)
	}
	var session conn.PTYSessionControlMessage
	demoControl(t, wire, &session)
	if session.Type != conn.PTYControlTypeSession || session.PTYSessionID == "" || session.Resumed != (resume != nil) {
		t.Fatalf("unexpected session: %+v", session)
	}
	var route conn.PTYRouteControlMessage
	demoControl(t, wire, &route)
	if route.Type != conn.PTYControlTypeRoute || route.Route.Engine != proto.EngineSSHCore {
		t.Fatalf("unexpected route: %+v", route)
	}
	return wire, session
}

func demoControlType(payload []byte) string {
	var header struct {
		Type string `json:"type"`
	}
	if json.Unmarshal(payload, &header) != nil {
		return ""
	}
	return header.Type
}

func demoControl(t *testing.T, wire io.Reader, out any) {
	t.Helper()
	for {
		kind, data, err := frame.Read(wire)
		if err != nil || kind != proto.PTYFrameControl {
			t.Fatalf("control frame: %d %q %v", kind, data, err)
		}
		if demoControlType(data) == proto.PTYControlOutputSize {
			continue
		}
		if json.Unmarshal(data, out) != nil {
			t.Fatalf("control frame: %d %q %v", kind, data, err)
		}
		return
	}
}

func demoOutput(t *testing.T, wire io.Reader, want string) string {
	t.Helper()
	var out bytes.Buffer
	for out.Len() < len(want) {
		kind, data, err := frame.Read(wire)
		if err != nil {
			t.Fatalf("output frame: %d %q %v", kind, data, err)
		}
		if kind == proto.PTYFrameControl {
			switch demoControlType(data) {
			case proto.PTYControlOutputSize, proto.PTYControlOutputGeneration:
				continue
			}
		}
		if kind != proto.PTYFrameData || len(data) == 0 {
			t.Fatalf("output frame: %d %q %v", kind, data, err)
		}
		out.Write(data)
	}
	if out.String() != want {
		t.Fatalf("got %q, want %q", out.String(), want)
	}
	return out.String()
}

type demoCheckpoint struct {
	ID           string
	Output       string
	ControlLease string
}

// A separate OS process holds the first client. Its only surviving state is
// the session ID and the exact bytes already delivered to the terminal.
func demoDetachClient(t *testing.T, socket string) {
	c := newDemoClient(t, socket, os.Getenv("AIRTTY_DEMO_SSHD"))
	wire, start := c.open(t, nil)
	if start.ReplayFrom != 0 {
		t.Fatalf("unexpected initial offset %d", start.ReplayFrom)
	}
	first := demoOutput(t, wire, os.Getenv("AIRTTY_DEMO_GREETING"))
	if err := frame.NewWriter(wire).WriteDetach(); err != nil {
		t.Fatal(err)
	}
	var end conn.PTYErrorControlMessage
	demoControl(t, wire, &end)
	if end.Type != conn.PTYControlTypeError || end.Error.Code != conn.ErrCodeCancelled {
		t.Fatalf("detach result %+v", end)
	}
	if err := json.NewEncoder(os.Stdout).Encode(demoCheckpoint{start.PTYSessionID, first, start.Control.ControlLease}); err != nil {
		t.Fatal(err)
	}
	// Keep the child alive until the parent kills it.
	if _, err := io.Copy(io.Discard, os.Stdin); err != nil {
		t.Fatal(err)
	}
}

func TestSSHCorePTYClientProcessRecovery(t *testing.T) {
	if socket := os.Getenv("AIRTTY_DEMO_SOCKET"); socket != "" {
		demoDetachClient(t, socket)
		return
	}
	addr, key, shells, greeting := connsvc.StartPTYTestSSHD(t)
	root, err := os.MkdirTemp(testkit.ShortTestBaseDir(), "airtty-pty-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(root) })
	socket := filepath.Join(root, "netd.sock")
	client := newDemoClient(t, socket, addr)
	trust, err := conn.NewFileTrustStore(filepath.Join(root, "known_hosts"), conn.WithUserKnownHostsPath(""))
	if err != nil {
		t.Fatal(err)
	}
	if err := trust.Accept(client.Target.Host, client.Target.Port, key, false); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "net_prefs.json"), []byte(`{"enablePortMap":false,"enablePublicStun":false}`), 0600); err != nil {
		t.Fatal(err)
	}
	d, err := netd.NewDaemon(t.Context(), netd.Config{StateDir: root, ControlSocket: socket, LANMulticastPort: -1, DisableHardwareMachineID: true})
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	if err := d.Start(); err != nil {
		t.Fatal(err)
	}
	t.Logf("netd pid=%d socket=%s test sshd=%s", os.Getpid(), socket, addr)
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestSSHCorePTYClientProcessRecovery$")
	cmd.Env = append(os.Environ(), "AIRTTY_DEMO_SOCKET="+socket, "AIRTTY_DEMO_SSHD="+addr, "AIRTTY_DEMO_GREETING="+greeting)
	cmd.Stderr = os.Stderr
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	defer stdin.Close()
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		if cmd.ProcessState == nil {
			cancel()
			cmd.Wait()
		}
	}()
	var saved demoCheckpoint
	if err := json.NewDecoder(stdout).Decode(&saved); err != nil || saved.ID == "" || saved.Output != greeting {
		t.Fatalf("child checkpoint %+v: %v", saved, err)
	}
	offset := uint64(len(saved.Output))
	t.Logf("SSHCore client pid=%d session=%s output=%q detach offset=%d", cmd.Process.Pid, saved.ID, saved.Output, offset)
	if err := cmd.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	var exit *exec.ExitError
	if err := cmd.Wait(); !errors.As(err, &exit) || exit.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
		t.Fatalf("expected SIGKILL, got %v", err)
	}
	t.Logf("client pid=%d terminated by SIGKILL", cmd.Process.Pid)

	const missed, live = "02 detached 输出\n", "03 live\n"
	var shell ssh.Channel
	select {
	case shell = <-shells:
		if _, err := io.WriteString(shell, missed); err != nil {
			t.Fatal(err)
		}
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	t.Logf("test sshd wrote %q while detached", missed)
	resp, err := client.HTTP.Get(demoAPI + "pty-sessions")
	if err != nil {
		t.Fatal(err)
	}
	var list conn.PTYSessionList
	demoJSON(t, resp, &list)
	if len(list.Sessions) != 1 {
		t.Fatalf("expected one managed PTY, got %d", len(list.Sessions))
	}
	row := list.Sessions[0]
	if row.PTYSessionID != saved.ID || row.Route.Engine != proto.EngineSSHCore || row.Exited || row.DetachedAt == nil ||
		len(row.Attachments) != 0 || row.BaseOffset != 0 || row.CurrentOffset < offset {
		t.Fatalf("unexpected detached PTY: %+v", row)
	}
	t.Logf("GET pty-sessions id=%s engine=%s attachments=%d exited=%t offsets=[%d,%d)", row.PTYSessionID, row.Route.Engine, len(row.Attachments), row.Exited, row.BaseOffset, row.CurrentOffset)
	wire, session := client.open(t, &conn.PTYResumeOptions{
		PTYSessionID: saved.ID, ResumeOffset: offset,
		AttachIntent: conn.PTYAttachIntentAuto, ControlLease: saved.ControlLease,
	})
	if session.PTYSessionID != saved.ID || session.ReplayFrom != offset {
		t.Fatalf("unexpected resume: %+v", session)
	}
	replay := demoOutput(t, wire, missed)
	t.Logf("resumed=%t replayFrom=%d replay=%q", session.Resumed, session.ReplayFrom, replay)
	writer := frame.NewWriter(wire)
	// Publish exit-status without closing the channel. The following echo
	// proves the status reached the client before the close request.
	if _, err := shell.SendRequest("exit-status", false, ssh.Marshal(struct{ Code uint32 }{23})); err != nil {
		t.Fatal(err)
	}
	if err := writer.WriteData([]byte(live)); err != nil {
		t.Fatal(err)
	}
	all := saved.Output + replay + demoOutput(t, wire, live)
	if err := writer.WriteCloseRequest("req-demo-close"); err != nil {
		t.Fatal(err)
	}
	ft, payload, err := frame.Read(wire)
	var status frame.ExitPayload
	if err != nil || ft != proto.PTYFrameExit || json.Unmarshal(payload, &status) != nil || status.ExitCode != 23 || len(shells) != 0 {
		t.Fatalf("unexpected close ft=%d err=%v or shell replacement", ft, err)
	}
	t.Logf("one shell, contiguous bytes [0,%d) = %q", len(all), all)
}

func demoRequestID(t *testing.T) string {
	t.Helper()
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		t.Fatal(err)
	}
	return base64.RawURLEncoding.EncodeToString(raw[:])
}
