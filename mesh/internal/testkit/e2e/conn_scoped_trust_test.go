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
	"net/url"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/google/uuid"
	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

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
	target := conn.ConnectionTarget{
		ServerID: "private-subnet-maintenance", CredentialRevision: uuid.NewString(), Host: privateHost, Port: 22, Username: "fixture",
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
	readPTYSession(t, first)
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
		Target conn.ConnectionTarget `json:"target"`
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
	reconnected, _ := maintenancePTY(t, client, target)
	wantFingerprint := ssh.FingerprintSHA256(signer.PublicKey())
	prompt, err := maintenanceReadPrompt(bufio.NewScanner(events.Body))
	if err != nil || prompt.Kind != sshcore.PromptHostKeyUnknown || prompt.Fingerprint != wantFingerprint {
		t.Fatalf("subnet host key prompt: %+v, %v", prompt, err)
	}
	answer := conn.PromptRespondRequest{Accepted: true}
	if err := sharedTransportPost(t.Context(), client, "/prompts/"+url.PathEscape(prompt.PromptID), answer, nil); err != nil {
		t.Fatal(err)
	}
	readPTYSession(t, reconnected)
	maintenanceReadPTY(t, reconnected)
	if dials.Load() != 2 {
		t.Fatalf("expected one trusted dial and one verification dial, got %d", dials.Load())
	}
	t.Log("private subnet fixture: real netd reset by target without a server ID removed only the scoped trust record; the next SSH connection requested the same host fingerprint again")
}

type maintenancePrompt struct {
	conn.CredentialPrompt
	Fingerprint string `json:"fingerprint"`
}

func maintenanceReadPrompt(scanner *bufio.Scanner) (maintenancePrompt, error) {
	inPrompt := false
	for scanner.Scan() {
		line := scanner.Text()
		if name, ok := strings.CutPrefix(line, "event: "); ok {
			inPrompt = name == string(conn.SSEEventPrompt)
		}
		if data, ok := strings.CutPrefix(line, "data: "); inPrompt && ok {
			var prompt maintenancePrompt
			if err := json.Unmarshal([]byte(data), &prompt); err != nil {
				return maintenancePrompt{}, err
			}
			if len(prompt.RequestIDs) > 0 {
				return prompt, nil
			}
		}
	}
	return maintenancePrompt{}, errors.Join(scanner.Err(), io.ErrUnexpectedEOF)
}
