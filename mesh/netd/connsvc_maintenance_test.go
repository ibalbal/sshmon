package netd

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestConnMaintenanceNativeMesh(t *testing.T) {
	peerA, peerB, socket, _ := newTestPeerPair(t, 0)
	connectSameAccountPair(t, peerA, peerB)

	const payload = "AirTTY connsvc Mesh native forward"
	destination := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprint(w, payload)
	}))
	t.Cleanup(destination.Close)
	remotePort := destination.Listener.Addr().(*net.TCPAddr).Port
	if err := peerB.SetSelfPolicyLocal(proto.NodeSelfPolicy{
		AllowLocalForwards: true,
		LocalForwardPorts:  []int{remotePort},
	}); err != nil {
		t.Fatal(err)
	}

	client := unixHTTPClient(socket)
	t.Cleanup(client.CloseIdleConnections)
	target := conn.ConnectionTarget{ServerID: "mesh-native", PeerNodeID: peerB.SelfNodeID(), PeerService: proto.PeerServicePeer}
	var report conn.TestResponse
	connMaintenanceJSON(t, client, http.MethodPost, "/test", conn.TestRequest{Target: target}, http.StatusOK, &report)
	if !report.OK || report.Engine != proto.EngineNetd || len(report.EngineReasons) != 1 || report.EngineReasons[0] != conn.EngineReasonMeshPeer {
		t.Fatalf("native Mesh probe: %+v", report)
	}
	route := report.Route
	if route == nil || route.Kind != proto.RouteLAN {
		t.Fatalf("probe did not establish LAN reachability: %+v", route)
	}
	if err := route.Validate(); err != nil {
		t.Fatal(err)
	}
	var failure conn.APIError
	connMaintenanceJSON(t, client, http.MethodPost, "/deploy-key", conn.DeployKeyRequest{Target: target}, http.StatusBadRequest, &failure)
	reasons := failure.EngineReasons()
	if failure.Code != conn.ErrCodeInvalidRequest || len(reasons) != 1 || reasons[0] != conn.EngineReasonMeshPeer {
		t.Fatalf("native Mesh deploy-key: %+v", failure)
	}

	// An independent Mesh API forward for the same destination owns its listener.
	standalone, err := peerA.StartLocalForward(target.PeerNodeID, remotePort, 0)
	if err != nil {
		t.Fatal(err)
	}
	rules := []sshcore.PortForwardRule{
		{ID: "first", Enabled: true, Kind: "local", BindHost: "127.0.0.1", TargetHost: "127.0.0.1", TargetPort: remotePort},
		{ID: "second", Enabled: true, Kind: "local", BindHost: "127.0.0.1", TargetHost: "localhost", TargetPort: remotePort},
	}
	syncReq := conn.ForwardsSyncRequest{ServerID: target.ServerID, Target: &target, Rules: rules}
	synced := syncNativeForwards(t, client, syncReq)
	active := map[string]string{}
	for _, status := range synced {
		if status.State != "active" || status.BoundAddress == standalone.BindAddr {
			t.Fatalf("unexpected forward status: %+v", status)
		}
		active[status.RuleID] = status.BoundAddress
	}
	if len(active) != 2 || active["first"] == active["second"] {
		t.Fatalf("distinct listeners were not created: %+v", active)
	}
	for _, addr := range active {
		resp, err := http.Get("http://" + addr + "/native-mesh-fixture")
		if err != nil {
			t.Fatal(err)
		}
		data, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil || resp.StatusCode != http.StatusOK || string(data) != payload {
			t.Fatalf("forward %s returned %s, %q, %v", addr, resp.Status, data, err)
		}
	}

	syncReq.Rules = rules[:1]
	retained := syncNativeForwards(t, client, syncReq)
	if len(retained) != 1 || retained[0].BoundAddress != active["first"] {
		t.Fatalf("full sync did not preserve the retained listener: %+v", retained)
	}
	var statuses conn.ForwardsStatusResponse
	query := url.Values{"serverId": {target.ServerID}}
	connMaintenanceJSON(t, client, http.MethodGet, "/forwards/status?"+query.Encode(), nil, http.StatusOK, &statuses)
	if !statuses.OK || len(statuses.Statuses) != 1 || statuses.Statuses[0].BoundAddress != active["first"] {
		t.Fatalf("native Mesh forward status: %+v", statuses)
	}
	// Leave a client connected to the first listener while clearing its rule.
	var dialer net.Dialer
	wire, err := dialer.DialContext(t.Context(), "tcp", active["first"])
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = wire.Close() })
	if _, err := fmt.Fprint(wire, "GET /active HTTP/1.1\r\nHost: fixture\r\n\r\n"); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(wire)
	live, err := http.ReadResponse(reader, nil)
	if err != nil {
		t.Fatal(err)
	}
	data, err := io.ReadAll(live.Body)
	live.Body.Close()
	if err != nil || string(data) != payload {
		t.Fatalf("establish active TCP client before clear: %q, %v", data, err)
	}

	syncReq.Target, syncReq.Rules = nil, []sshcore.PortForwardRule{}
	if cleared := syncNativeForwards(t, client, syncReq); len(cleared) != 0 {
		t.Fatalf("empty sync left connsvc rules: %+v", cleared)
	}
	if _, err := reader.ReadByte(); err == nil {
		t.Fatal("clearing rules left the active TCP client connected")
	}
	left := peerA.ListLocalForwards(target.PeerNodeID)
	if len(left) != 1 || left[0].ID != standalone.ID {
		t.Fatalf("empty sync affected netd's independent forward: %+v", left)
	}
	for _, addr := range active {
		if c, err := dialer.DialContext(t.Context(), "tcp", addr); err == nil {
			c.Close()
			t.Fatalf("forward listener %s remained bound", addr)
		}
	}
	t.Logf("real netd peers over %s, %d ms RTT: probe, two live TCP forwards transferred data, then rule removal and empty synchronization closed both; independent Mesh listener still present", route.Kind, route.RTTms)
}

func syncNativeForwards(t *testing.T, client *http.Client, req conn.ForwardsSyncRequest) []sshcore.PortForwardStatus {
	t.Helper()
	var reply conn.ForwardsSyncResponse
	connMaintenanceJSON(t, client, http.MethodPost, "/forwards/sync", req, http.StatusOK, &reply)
	if !reply.OK {
		t.Fatalf("sync native Mesh forwards: %+v", reply)
	}
	return reply.Statuses
}

func connMaintenanceJSON(t *testing.T, client *http.Client, method, path string, payload any, status int, out any) {
	t.Helper()
	var body io.Reader
	if payload != nil {
		data, err := json.Marshal(payload)
		if err != nil {
			t.Fatal(err)
		}
		body = bytes.NewReader(data)
	}
	req, err := http.NewRequestWithContext(t.Context(), method, "http://localhost/v1/conn"+path, body)
	if err != nil {
		t.Fatal(err)
	}
	if payload != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != status {
		data, err := io.ReadAll(resp.Body)
		t.Fatalf("%s %s: want %d, got %s %s (%v)", method, path, status, resp.Status, data, err)
	}
	if out != nil {
		if err := json.NewDecoder(resp.Body).Decode(out); err != nil {
			t.Fatal(err)
		}
	}
}
