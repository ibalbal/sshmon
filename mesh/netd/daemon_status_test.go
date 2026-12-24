package netd

import (
	"bufio"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"runtime"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func TestDaemonStatusEventsFollowBackgroundPeerChanges(t *testing.T) {
	ctx, d, server, events := daemonStatusTestServer(t)
	peer := proto.NodeInfo{ID: "q51-peer", Online: true}

	// This change comes directly from the directory owner, independent of any
	// request to the HTTP server.
	d.UpsertPeer(peer)
	expectDaemonStatusRevision(t, events, 1)
	status := daemonStatusForTest(t, ctx, server)
	if len(status.Peers) != 1 || status.Peers[0].Node.ID != peer.ID || !status.Peers[0].Node.Online {
		t.Fatalf("status after peer insertion = %+v", status.Peers)
	}

	// A repeat directory payload is a no-op. The next invalidation must
	// describe the link metadata update and precede the peer eviction.
	d.UpsertPeer(peer)
	d.updatePeerLinkMeta(peer.ID, linkDirect, "127.0.0.1:12345", 4, "")
	expectDaemonStatusRevision(t, events, 2)
	d.RemovePeerLocal(peer.ID)
	expectDaemonStatusRevision(t, events, 3)
	if got := daemonStatusForTest(t, ctx, server); len(got.Peers) != 0 {
		t.Fatalf("status after peer removal = %+v", got.Peers)
	}
}

func TestDaemonStatusEventsFollowDetachedPTYTermination(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("uses a POSIX shell in the direct-install daemon")
	}
	ctx, _, server, events := daemonStatusTestServer(t)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, server.URL+"/v1/agent/local-pty",
		strings.NewReader(`{"sessionId":"status-pty","command":"/bin/sh","args":["-c","exec cat"]}`))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	resp, err := server.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusCreated {
		var reply map[string]any
		if err := json.NewDecoder(resp.Body).Decode(&reply); err != nil {
			t.Fatal(err)
		}
		t.Fatalf("create PTY = %s (%v)", resp.Status, reply)
	}
	expectDaemonStatusRevision(t, events, 1)
	if got := daemonStatusForTest(t, ctx, server); got.ActivePTYCount != 1 {
		t.Fatalf("status after PTY insertion = %d active PTYs", got.ActivePTYCount)
	}
	// Detached sessions remain live until explicitly ended.
	connControlJSON(t, server.Config.Handler, http.MethodDelete, "pty-sessions/status-pty", nil, http.StatusNoContent, nil)
	expectDaemonStatusRevision(t, events, 2)
	if got := daemonStatusForTest(t, ctx, server); got.ActivePTYCount != 0 {
		t.Fatalf("status after PTY termination = %d active PTYs", got.ActivePTYCount)
	}
}

func daemonStatusTestServer(t *testing.T) (context.Context, *Daemon, *httptest.Server, *bufio.Scanner) {
	t.Helper()
	d, err := NewDaemon(t.Context(), Config{StateDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = d.Close() })
	server := httptest.NewServer(d.ControlHandler())
	t.Cleanup(server.Close)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	t.Cleanup(cancel)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, server.URL+"/v1/conn/events", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	resp, err := server.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = resp.Body.Close() })
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("event stream status = %s", resp.Status)
	}
	events := bufio.NewScanner(resp.Body)
	return ctx, d, server, events
}

func expectDaemonStatusRevision(t *testing.T, events *bufio.Scanner, want uint64) {
	t.Helper()
	for events.Scan() {
		if events.Text() != "event: daemonStatus" {
			continue
		}
		if !events.Scan() {
			break
		}
		payload, ok := strings.CutPrefix(events.Text(), "data: ")
		var revision conn.DaemonStatusEvent
		if !ok {
			t.Fatalf("missing daemonStatus data field: %q", events.Text())
		}
		if err := json.Unmarshal([]byte(payload), &revision); err != nil {
			t.Fatalf("decode daemonStatus: %v", err)
		}
		if revision.Revision != want {
			t.Fatalf("daemonStatus revision = %d, want %d", revision.Revision, want)
		}
		return
	}
	t.Fatalf("stream ended before daemonStatus %d: %v", want, events.Err())
}

func daemonStatusForTest(t *testing.T, ctx context.Context, server *httptest.Server) controlStatusResponse {
	t.Helper()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, server.URL+"/v1/status", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("AirTTY-Protocol", proto.ControlProtocolVersion)
	resp, err := server.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET status = %s", resp.Status)
	}
	var status controlStatusResponse
	if err := json.NewDecoder(resp.Body).Decode(&status); err != nil {
		t.Fatalf("decode status response: %v", err)
	}
	return status
}
