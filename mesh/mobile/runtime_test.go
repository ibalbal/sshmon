//go:build unix

package mobile

import (
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"testing"

	"sshmon/mesh/conn"
)

func TestRuntimeSlotChangesStateDirectory(t *testing.T) {
	var slot runtimeSlot
	if fd, err := slot.Connect(); fd != -1 || err == nil {
		t.Fatalf("Connect before Init = %d, %v", fd, err)
	}
	dir := t.TempDir()
	if err := slot.Init(dir); err != nil {
		t.Fatal(err)
	}
	first, _ := slot.current()
	defer first.Close()
	if err := slot.Init(dir + "/."); err != nil {
		t.Fatal(err)
	}
	if same, _ := slot.current(); same != first {
		t.Fatal("same state directory replaced runtime")
	}
	client := runtimeHTTPClient(t, first)
	resp, err := client.Get(runtimeHTTPBase + "events")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()

	if err := slot.Init(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	second, _ := slot.current()
	defer second.Close()
	if second.service == first.service {
		t.Fatal("changed state directory reused Service")
	}
	if fd, err := first.Connect(); fd != -1 || !errors.Is(err, errRuntimeClosed) {
		t.Fatalf("old Runtime.Connect = %d, %v", fd, err)
	}
	if _, err := io.ReadAll(resp.Body); err != nil {
		var timeout net.Error
		if errors.As(err, &timeout) && timeout.Timeout() {
			t.Fatalf("old SSE connection remained open: %v", err)
		}
	}
}

func TestRuntimeMigratesLegacyTrustOnInit(t *testing.T) {
	target, fingerprint := startRuntimeSSHFixture(t)
	dir := t.TempDir()
	legacy := filepath.Join(dir, "known_hosts.json")
	address := net.JoinHostPort(target.Host, strconv.Itoa(target.Port))
	raw, err := json.Marshal([]map[string]string{{
		"scopeKey": "direct:" + address, "target": address,
		"keyType": "ssh-ed25519", "fingerprint": fingerprint,
	}})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(legacy, raw, 0o600); err != nil {
		t.Fatal(err)
	}
	rt, err := newRuntime(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer rt.Close()
	if _, err := os.Stat(legacy + ".migrated"); err != nil {
		t.Fatal(err)
	}
	client := runtimeHTTPClient(t, rt)
	interactive := false
	var ticket conn.TicketResponse
	runtimeJSON(t, client, http.MethodPost, "ticket", conn.TicketRequest{
		Kind: conn.StreamKindExec, Target: target, Interactive: &interactive,
		Exec: &conn.ExecTicketOptions{Command: runtimeExecScript},
	}, http.StatusOK, &ticket)
	assertRuntimeExecFrames(t, openRuntimeStream(t, client, conn.StreamKindExec, ticket.Ticket))

	var trust []conn.TrustEntry
	runtimeJSON(t, client, http.MethodGet, "trust", nil, http.StatusOK, &trust)
	for _, entry := range trust {
		if entry.Source == conn.TrustSourceApp && entry.Host == target.Host &&
			entry.Port == target.Port && entry.FingerprintSHA256 == fingerprint {
			return
		}
	}
	t.Fatal("legacy fingerprint was not promoted into the shared trust store")
}
