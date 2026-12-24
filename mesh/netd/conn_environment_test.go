package netd

import (
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"slices"
	"strings"
	"testing"

	"sshmon/mesh/proto"
)

func TestConnEnvironmentWakeRefreshesMeshOnce(t *testing.T) {
	mapped := netip.MustParseAddrPort("198.51.100.42:54321")
	stun := startMockSTUNServer(t, func(*net.UDPAddr) netip.AddrPort { return mapped })
	stateDir := t.TempDir()
	if err := saveNetPreferences(stateDir, proto.NetPreferences{}); err != nil {
		t.Fatal(err)
	}
	d, err := NewDaemon(t.Context(), Config{StateDir: stateDir, STUNAddr1: stun})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = d.Close() })

	mux := http.NewServeMux()
	d.registerControlRoutes(mux)
	w := httptest.NewRecorder()
	mux.ServeHTTP(w, controlTestRequest(http.MethodPost, "/v1/conn/environment", strings.NewReader(`{"event":"wake"}`)))
	if w.Code != http.StatusNoContent {
		t.Fatalf("wake: HTTP %d %s", w.Code, w.Body)
	}

	// This daemon has no startup workers. The handler has registered all work
	// for the event by the time it sends its response.
	d.wg.Wait()
	if refreshes := d.networkChangeGen.Load(); refreshes != 1 {
		t.Fatalf("wake triggered %d Mesh refreshes, want 1", refreshes)
	}
	if !slices.ContainsFunc(d.selfEndpoints, func(ep proto.CandidateEndpoint) bool {
		return ep.Kind == "stun4" && ep.Addr == mapped.String()
	}) {
		t.Fatalf("wake did not discover STUN endpoint %s: %+v", mapped, d.selfEndpoints)
	}
}
