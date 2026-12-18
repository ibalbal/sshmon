//go:build darwin

package connsvc

import (
	"bufio"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestOpenSSHAuxiliaryStreams(t *testing.T) {
	addr, key, _ := startAuxiliarySSHServer(t)
	s, _ := newOpenSSHIntegration(t, addr, Hooks{})
	target := sshFixtureTarget(addr)
	seedSSHFixtureTrust(t, s, target, key)

	t.Run("exec", func(t *testing.T) { checkOpenSSHExec(t, s, target) })
	t.Run("sftp", func(t *testing.T) { checkOpenSSHSFTP(t, s, target) })
	t.Run("monitor", func(t *testing.T) { checkOpenSSHMonitor(t, s, target) })
}

func checkOpenSSHExec(t *testing.T, s *Service, target conn.ConnectionTarget) {
	t.Helper()
	w := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindExec, Target: target, Exec: &conn.ExecTicketOptions{Command: "test exec"},
	})
	wire := openTestStream(t, s, conn.StreamKindExec, w.Ticket)
	if err := wire.(*bufferedTestStream).Conn.(*net.TCPConn).CloseWrite(); err != nil {
		t.Fatal(err)
	}
	raw := readExecPreamble(t, wire)
	assertOpenSSHStreamRoute(t, decodeHTTPContract[conn.RouteInfo](t, raw))
	var stdout, stderr strings.Builder
	for {
		kind, raw, err := frame.Read(wire)
		if err != nil {
			t.Fatal(err)
		}
		switch kind {
		case conn.ExecFrameStdout:
			stdout.Write(raw)
		case conn.ExecFrameStderr:
			stderr.Write(raw)
		case conn.ExecFrameExit:
			exit := decodeHTTPContract[conn.ExecExitPayload](t, raw)
			if exit.ExitCode == nil || *exit.ExitCode != 0 || exit.Error != nil ||
				stdout.String() != "test exec\n" || !strings.Contains(stderr.String(), "test stderr\n") {
				t.Fatalf("exec exit = %+v, stdout = %q, stderr = %q", exit, stdout.String(), stderr.String())
			}
			assertHostedEOF(t, wire)
			return
		default:
			t.Fatalf("unexpected exec frame type %d", kind)
		}
	}
}

func checkOpenSSHSFTP(t *testing.T, s *Service, target conn.ConnectionTarget) {
	t.Helper()
	_, events := s.events.subscribe(eventCursor{})
	defer s.events.disconnect(events)
	w := requestAuxiliaryTicket(t, s, conn.TicketRequest{Kind: conn.StreamKindSFTP, Target: target})
	wire := openTestStream(t, s, conn.StreamKindSFTP, w.Ticket)
	client, err := sftp.NewClientPipe(wire, wire)
	if err != nil {
		logOpenSSHStates(t, events, w.SessionID)
		t.Fatal(err)
	}
	defer client.Close()

	const payload = "OpenSSH SFTP byte stream"
	file, err := client.Create("test.txt")
	if err != nil {
		t.Fatal(err)
	}
	_, writeErr := io.WriteString(file, payload)
	if err := errors.Join(writeErr, file.Close()); err != nil {
		t.Fatal(err)
	}
	file, err = client.Open("test.txt")
	if err != nil {
		t.Fatal(err)
	}
	got, readErr := io.ReadAll(file)
	if err := errors.Join(readErr, file.Close()); err != nil || string(got) != payload {
		t.Fatalf("SFTP read %q: %v", got, err)
	}
}

func logOpenSSHStates(t *testing.T, events *eventSubscriber, id string) {
	t.Helper()
	deadline := time.NewTimer(time.Second)
	defer deadline.Stop()
	for {
		select {
		case event := <-events.queue:
			if event.kind != conn.SSEEventState {
				continue
			}
			state := decodeHTTPContract[conn.StateEvent](t, event.data)
			if state.SessionID != id {
				continue
			}
			t.Logf("SFTP state: %s", event.data)
			if state.State == conn.SessionStateClosed {
				return
			}
		case <-events.done:
			return
		case <-deadline.C:
			t.Log("SFTP session did not publish a closed state")
			return
		}
	}
}

func checkOpenSSHMonitor(t *testing.T, s *Service, target conn.ConnectionTarget) {
	t.Helper()
	w := requestAuxiliaryTicket(t, s, conn.TicketRequest{
		Kind: conn.StreamKindMonitor, Target: target,
		Monitor: &conn.MonitorTicketOptions{BasicScript: "monitor basic", SlowScript: "monitor detail"},
	})
	wire := openTestStream(t, s, conn.StreamKindMonitor, w.Ticket)
	lines := bufio.NewReader(wire)
	raw := readMonitorPreamble(t, lines)
	route := decodeHTTPContract[conn.MonitorRouteMessage](t, raw)
	if route.Kind != conn.MonitorKindRoute {
		t.Fatalf("first monitor frame = %+v, want route", route)
	}
	assertOpenSSHStreamRoute(t, route.Route)
	if got := string(readMonitorTestLine(t, lines)); got != `{"kind":"basic"}` {
		t.Fatalf("monitor basic line = %s", got)
	}
	if _, err := io.WriteString(wire, "detail\n"); err != nil {
		t.Fatal(err)
	}
	if got := string(readMonitorTestLine(t, lines)); got != `{"kind":"detail"}` {
		t.Fatalf("monitor detail line = %s", got)
	}
	resp := requestHTTP(t, s, http.MethodPost, "sessions/"+w.SessionID+"/close", nil)
	if closed := assertHTTPGolden[conn.SessionCloseResponse](t, resp, http.StatusOK, "sessions.close"); !closed.Closed {
		t.Fatal("close did not stop the monitor")
	}
	assertHostedEOF(t, wire)
}

func assertOpenSSHStreamRoute(t *testing.T, route conn.RouteInfo) {
	t.Helper()
	if err := route.Validate(); err != nil || route.Engine != proto.EngineOpenSSH ||
		route.Kind != proto.RouteLAN || route.RTTms != -1 || route.ObservedAt.IsZero() {
		t.Fatalf("OpenSSH route %+v: %v", route, err)
	}
}

func TestOpenSSHMaintenance(t *testing.T) {
	remoteHome := t.TempDir()
	addr, key, _ := startAuxiliarySSHServerWithHandler(t, func(channel ssh.Channel, requests <-chan *ssh.Request) {
		serveOpenSSHFixtureMaintenance(remoteHome, channel, requests)
	})
	s, _ := newOpenSSHIntegration(t, addr, Hooks{})
	target := sshFixtureTarget(addr)
	seedSSHFixtureTrust(t, s, target, key)

	resp := requestHTTP(t, s, http.MethodPost, "test", marshalHTTPFixture(t, conn.TestRequest{Target: target}))
	reasons := []conn.EngineReason{conn.EngineReasonGSSAPI}
	report := assertHTTPGolden[conn.TestResponse](t, resp, http.StatusOK,"test.openssh")
	if !report.OK || !report.Authenticated || report.RemoteSystemSummary != "fixture-os 1.0 arm64" ||
		report.Engine != proto.EngineOpenSSH || !slices.Equal(report.EngineReasons, reasons) || report.Route == nil {
		t.Fatalf("test connection report = %+v", report)
	}
	assertOpenSSHStreamRoute(t, *report.Route)
	stages := []string{"route", "tcp", "handshake", "hostKey", "auth", "probe"}
	if len(report.Stages) != len(stages) {
		t.Fatalf("test connection stages = %+v", report.Stages)
	}
	for i, stage := range report.Stages {
		if stage.Name != stages[i] || stage.Status != "ok" {
			t.Fatalf("test connection stage %d = %+v", i, stage)
		}
	}
	pair, err := sshcore.GenerateEd25519KeyPair("OpenSSH fixture", "", false)
	if err != nil {
		t.Fatal(err)
	}
	req := conn.DeployKeyRequest{Target: target, PublicKey: pair.PublicKey}
	for _, already := range []bool{false, true} {
		resp := requestHTTP(t, s, http.MethodPost, "deploy-key", marshalHTTPFixture(t, req))
		result := assertHTTPGolden[conn.DeployKeyResponse](t, resp, http.StatusOK,"deploy-key")
		if !result.OK || result.AlreadyInstalled != already || result.Fingerprint != pair.Fingerprint {
			t.Fatalf("deploy-key result = %+v, want alreadyInstalled=%t", result, already)
		}
	}
	installed, err := os.ReadFile(filepath.Join(remoteHome, ".ssh", "authorized_keys"))
	if err != nil || string(installed) != pair.PublicKey+"\n" {
		t.Fatalf("authorized_keys = %q: %v", installed, err)
	}
}

func TestOpenSSHTrustResetOnlyEvictsCanonicalEndpoint(t *testing.T) {
	firstAddr, firstKey, _ := startAuxiliarySSHServer(t)
	otherAddr, otherKey, otherConnections := startAuxiliarySSHServer(t)
	s, _ := newOpenSSHIntegration(t, firstAddr, Hooks{})
	first, other := sshFixtureTarget(firstAddr), sshFixtureTarget(otherAddr)
	// Deliberately give both records the same ID. Reset uses the target
	// endpoint even when the caller does not pass an App server ID.
	seedSSHFixtureTrust(t, s, first, firstKey)
	seedSSHFixtureTrust(t, s, other, otherKey)
	interactive := false
	probe := func(target conn.ConnectionTarget) *httptest.ResponseRecorder {
		return requestHTTP(t, s, http.MethodPost, "test", marshalHTTPFixture(t, conn.TestRequest{
			Target: target, Interactive: &interactive,
		}))
	}
	for _, target := range []conn.ConnectionTarget{first, other} {
		if result := assertHTTPGolden[conn.TestResponse](t, probe(target), http.StatusOK,"test.openssh"); !result.OK {
			t.Fatalf("initial probe for %s:%d = %+v", target.Host, target.Port, result)
		}
	}
	select {
	case <-otherConnections:
	default:
		t.Fatal("did not record the unrelated endpoint's master")
	}
	first.ServerID = ""
	reset := requestHTTP(t, s, http.MethodDelete, "trust", marshalHTTPFixture(t, conn.TrustResetRequest{Target: first}))
	if reset.Code != http.StatusNoContent {
		t.Fatalf("reset result = %d %s", reset.Code, reset.Body)
	}
	assertHTTPAPIError(t, probe(first), http.StatusBadRequest, conn.ErrCodeHostKeyUnknown)
	if result := assertHTTPGolden[conn.TestResponse](t, probe(other), http.StatusOK,"test.openssh"); !result.OK {
		t.Fatalf("probe for the unrelated endpoint after reset = %+v", result)
	}
	select {
	case <-otherConnections:
		t.Fatal("reset discarded the unrelated endpoint's master")
	default:
	}
}

func serveOpenSSHFixtureMaintenance(home string, channel ssh.Channel, requests <-chan *ssh.Request) {
	defer channel.Close()
	for req := range requests {
		var payload struct{ Command string }
		if req.Type != "exec" || ssh.Unmarshal(req.Payload, &payload) != nil {
			_ = req.Reply(false, nil)
			continue
		}
		status := uint32(0)
		switch {
		case payload.Command == "uname -srm":
			_ = req.Reply(true, nil)
			_, _ = io.WriteString(channel, "fixture-os 1.0 arm64\n")
		case strings.HasPrefix(payload.Command, "LC_ALL=C sh -c 'umask 077\n"):
			_ = req.Reply(true, nil)
			cmd := exec.Command("/bin/sh", "-c", payload.Command)
			cmd.Env = append(os.Environ(), "HOME="+home)
			cmd.Stdin, cmd.Stdout, cmd.Stderr = channel, channel, channel.Stderr()
			if err := cmd.Run(); err != nil {
				status = 1
			}
		default:
			_ = req.Reply(false, nil)
			return
		}
		_, _ = channel.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{status}))
		return
	}
}
