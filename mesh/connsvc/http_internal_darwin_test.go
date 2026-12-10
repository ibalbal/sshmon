package connsvc

import (
	"context"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/proto"
)

type nativeProxyFixture struct {
	command string
}

func (f nativeProxyFixture) Resolve(context.Context, string, string) (conn.SSHConfigResult, error) {
	return conn.SSHConfigResult{ProxyCommand: f.command, GSSAPIAuthentication: true}, nil
}

func TestOpenSSHInternalDialNativeProxy(t *testing.T) {
	const addr = "192.0.2.10:2222"
	// The proxy waits for EOF before replying, so the session-token bridge
	// has to half-close the proxy's stdin while keeping its stdout readable.
	resolver := nativeProxyFixture{
		command: `/bin/sh -c 'payload=$(/bin/cat); printf "after half-close through %%s:%%s: %%s" "$1" "$2" "$payload"' sh %h %p`,
	}
	s, _ := newOpenSSHIntegration(t, addr, Hooks{SSHConfig: resolver})
	ticket := issueStreamTicket(t, s, conn.TicketRequest{
		Target: sshFixtureTarget(addr), Kind: conn.StreamKindExec, Exec: &conn.ExecTicketOptions{Command: "unused"},
	})
	active, err := s.consume(ticket.Ticket, conn.StreamKindExec)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	inv, grant, err := s.prepareOpenSSH(ctx, active.session, openssh.Script, "")
	if err != nil {
		t.Fatal(err)
	}
	defer inv.Cleanup()
	token := inv.Env["AIRTTY_HELPER_TOKEN"]
	cmd := exec.CommandContext(ctx, s.hooks.Executable, "direct-dial", "ignored", "22")
	cmd.Env = append(os.Environ(), "AIRTTY_HELPER_TOKEN="+token, "AIRTTY_CONTROL_SOCKET="+s.hooks.ControlSocket,
		"AIRTTY_CONTROL_PID="+strconv.Itoa(os.Getpid()))
	cmd.Stdin = strings.NewReader("payload")
	stdout, err := cmd.Output()
	if err != nil || string(stdout) != "after half-close through "+addr+": payload" {
		t.Fatalf("helper response = %q, error = %v", stdout, err)
	}
	doneProcess := make(chan struct{})
	close(doneProcess)
	route, _, err := grant.master.Route(ctx, doneProcess)
	if err != nil {
		t.Fatal(err)
	}
	if route.Kind != proto.RouteDirect || route.Engine != proto.EngineOpenSSH || route.BypassTUN || route.Interface != "" || len(route.Via) != 0 || route.RTTms != -1 {
		t.Fatalf("native proxy route: %+v", route)
	}
	inv.Cleanup()
	assertHelperHTTPRejected(t, s, token)
	s.closeSession(ticket.SessionID)
	assertHelperHTTPRejected(t, s, token)
}
