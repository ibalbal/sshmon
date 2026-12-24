package netd

import (
	"bytes"
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/gorilla/websocket"

	"sshmon/mesh/proto"
)

type memPipeListener struct {
	conns  chan net.Conn
	closed chan struct{}
	once   sync.Once
}

func newMemPipeListener() *memPipeListener {
	return &memPipeListener{
		conns:  make(chan net.Conn, 64),
		closed: make(chan struct{}),
	}
}

func (l *memPipeListener) Accept() (net.Conn, error) {
	select {
	case c := <-l.conns:
		return c, nil
	case <-l.closed:
		return nil, net.ErrClosed
	}
}

func (l *memPipeListener) Close() error {
	l.once.Do(func() { close(l.closed) })
	return nil
}

type memPipeAddr string

func (a memPipeAddr) Network() string { return "pipe" }
func (a memPipeAddr) String() string  { return string(a) }

func (l *memPipeListener) Addr() net.Addr { return memPipeAddr("netd-test-pipe") }

func (l *memPipeListener) DialContext(ctx context.Context, _, _ string) (net.Conn, error) {
	c1, c2 := net.Pipe()
	select {
	case l.conns <- c2:
		return c1, nil
	case <-l.closed:
		_ = c1.Close()
		_ = c2.Close()
		return nil, net.ErrClosed
	case <-ctx.Done():
		_ = c1.Close()
		_ = c2.Close()
		return nil, ctx.Err()
	}
}

func TestScalarMetricsParsers(t *testing.T) {
	memPct, ok := parseMemoryUsedPercent([]string{
		"MemTotal:       16000000 kB",
		"MemFree:         2000000 kB",
		"MemAvailable:    6000000 kB",
		"Cached:          4000000 kB",
	})
	if !ok || memPct < 62.4 || memPct > 62.6 {
		t.Fatalf("expected ~62.5%% memory usage, got ok=%v pct=%v", ok, memPct)
	}

	rx, tx, hasNet := sumNonLoopbackNetworkBytes([]string{
		"lo0: 999999 100 0 0 0 0 0 0 888888 100 0 0 0 0 0 0",
		"utun4: 555555 50 0 0 0 0 0 0 444444 50 0 0 0 0 0 0",
		"en0: 1200000 1000 0 0 0 0 0 0 340000 500 0 0 0 0 0 0",
		"en1: 300000 200 0 0 0 0 0 0 60000 100 0 0 0 0 0 0",
	})
	if !hasNet || rx != 1500000 || tx != 400000 {
		t.Fatalf("expected non-loopback rx=1500000 tx=400000, got hasNet=%v rx=%d tx=%d", hasNet, rx, tx)
	}

	diskPct, ok := parseRootDiskUsedPercent([]string{
		"Filesystem 1024-blocks Used Available Capacity Mounted on",
		"/dev/disk3s1s1 480000000 15000000 300000000 5% /",
		"/dev/disk3s5 480000000 180000000 300000000 38% /System/Volumes/Data",
	})
	if !ok || diskPct < 37.4 || diskPct > 37.6 {
		t.Fatalf("expected /System/Volumes/Data ~37.5%% used, got ok=%v pct=%v", ok, diskPct)
	}
}

func TestControlSnapshotsReportWatchTokenAnd401AutoRefresh(t *testing.T) {
	stateDir := shortTempDir(t, "sm-netd-sync-")
	d, err := NewDaemon(t.Context(), Config{
		StateDir:              stateDir,
		ControlSocket:         "",
		UDPPort:               0,
		SignalMetricsInterval: 15 * time.Second,
	})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	defer d.Close()

	var currentValidToken atomic.Value
	currentValidToken.Store("tok-initial-1")
	var refreshCalls atomic.Int32
	var receivedReport proto.SnapshotReportRequest

	upgrader := websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }}
	srvMux := http.NewServeMux()

	checkBearer := func(r *http.Request) bool {
		want := "Bearer " + currentValidToken.Load().(string)
		return strings.TrimSpace(r.Header.Get("Authorization")) == want
	}

	srvMux.HandleFunc("/api/v1/auth/login", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(proto.AuthResponse{
			AccessToken:  "tok-initial-1",
			RefreshToken: "ref-secret-1",
			ExpiresAt:    time.Now().Add(2 * time.Hour).Unix(),
			User:         proto.UserInfo{ID: "u-1", Username: "alice", Role: "user"},
		})
	})
	srvMux.HandleFunc("/api/v1/auth/refresh", func(w http.ResponseWriter, r *http.Request) {
		refreshCalls.Add(1)
		currentValidToken.Store("tok-refreshed-2")
		_ = json.NewEncoder(w).Encode(proto.AuthResponse{
			AccessToken:  "tok-refreshed-2",
			RefreshToken: "ref-secret-2",
			ExpiresAt:    time.Now().Add(2 * time.Hour).Unix(),
			User:         proto.UserInfo{ID: "u-1", Username: "alice", Role: "user"},
		})
	})
	srvMux.HandleFunc("/api/v1/nodes/register", func(w http.ResponseWriter, r *http.Request) {
		var req proto.RegisterNodeRequest
		_ = json.NewDecoder(r.Body).Decode(&req)
		_ = json.NewEncoder(w).Encode(proto.NodeInfo{ID: req.NodeID, Name: req.Name, OwnerUserID: "u-1"})
	})
	srvMux.HandleFunc("/api/v1/nodes", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"nodes": []proto.NodeInfo{}})
	})
	srvMux.HandleFunc("/api/v1/shares", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"created": []any{}, "grantsGiven": []any{}, "grantsReceived": []any{}})
	})
	srvMux.HandleFunc("/api/v1/snapshots/report", func(w http.ResponseWriter, r *http.Request) {
		if !checkBearer(r) {
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte(`{"error":"token expired"}`))
			return
		}
		_ = json.NewDecoder(r.Body).Decode(&receivedReport)
		_ = json.NewEncoder(w).Encode(proto.SnapshotReportResponse{
			OK:                  true,
			NextIntervalSeconds: 3,
		})
	})
	srvMux.HandleFunc("/api/v1/watch/token", func(w http.ResponseWriter, r *http.Request) {
		if !checkBearer(r) {
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte(`{"error":"token expired"}`))
			return
		}
		_ = json.NewEncoder(w).Encode(proto.WatchTokenResponse{
			Token:     "smw_" + strings.Repeat("a1", 24),
			CreatedAt: time.Now().UTC(),
		})
	})
	srvMux.HandleFunc("/ws/signal", func(w http.ResponseWriter, r *http.Request) {
		ws, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer ws.Close()
		for {
			if _, _, err := ws.ReadMessage(); err != nil {
				return
			}
		}
	})

	pipeLn := newMemPipeListener()
	httpSrv := &http.Server{Handler: srvMux}
	go func() { _ = httpSrv.Serve(pipeLn) }()
	defer func() {
		_ = httpSrv.Close()
		_ = pipeLn.Close()
	}()

	d.SetHTTPClientForTest(&http.Client{
		Transport: &http.Transport{DialContext: pipeLn.DialContext},
		Timeout:   5 * time.Second,
	})
	d.SetWebSocketDialerForTest(&websocket.Dialer{
		NetDialContext:   pipeLn.DialContext,
		HandshakeTimeout: 5 * time.Second,
	})

	ctrl := d.ControlHandler()
	doCtrl := func(method, path string, body any, dst any) int {
		var rdr *bytes.Reader
		if body != nil {
			raw, _ := json.Marshal(body)
			rdr = bytes.NewReader(raw)
		} else {
			rdr = bytes.NewReader(nil)
		}
		req := controlTestRequest(method, "http://unix"+path, rdr)
		if body != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		rec := httptest.NewRecorder()
		ctrl.ServeHTTP(rec, req)
		if dst != nil && rec.Code == http.StatusOK {
			_ = json.Unmarshal(rec.Body.Bytes(), dst)
		}
		return rec.Code
	}

	// 1. Login via local control API
	var st proto.DaemonStatus
	if code := doCtrl(http.MethodPost, "/v1/auth/login", map[string]string{
		"serverUrl":  "http://mesh.local",
		"username":   "alice",
		"password":   "secret",
		"deviceName": "Alice MacBook",
	}, &st); code != http.StatusOK || !st.LoggedIn {
		t.Fatalf("control login failed: code=%d st=%+v", code, st)
	}

	// 2. Force server-side token invalidation -> verify POST /v1/snapshots/report auto-refreshes on 401!
	currentValidToken.Store("rotated-on-server-requires-refresh")

	hostUUID := uuid.NewString()
	cpu := 42.5
	ts := proto.EpochMillis(1731945598000)
	var reportResp proto.SnapshotReportResponse
	if code := doCtrl(http.MethodPost, "/v1/snapshots/report", proto.SnapshotReportRequest{
		Hosts: []proto.ScalarHostSnapshot{
			{
				HostID:     hostUUID,
				Name:       "Local SSH Box",
				Status:     proto.SnapshotStatusConnected,
				SampledAt:  &ts,
				CPUPercent: &cpu,
			},
		},
	}, &reportResp); code != http.StatusOK {
		t.Fatalf("expected /v1/snapshots/report to succeed after 401 auto-refresh, got HTTP %d", code)
	}
	if refreshCalls.Load() != 1 {
		t.Fatalf("expected exactly 1 auto-refresh call on 401, got %d", refreshCalls.Load())
	}
	if !reportResp.OK || reportResp.NextIntervalSeconds != 3 {
		t.Fatalf("unexpected reportResp: %+v", reportResp)
	}
	if receivedReport.SourceNodeID != d.SelfNodeID() || len(receivedReport.Hosts) != 1 || receivedReport.Hosts[0].HostID != hostUUID {
		t.Fatalf("unexpected forwarded report payload: %+v", receivedReport)
	}

	// 3. Proxy POST /v1/watch/token (with empty nil body)
	var wtResp proto.WatchTokenResponse
	if code := doCtrl(http.MethodPost, "/v1/watch/token", nil, &wtResp); code != http.StatusOK {
		t.Fatalf("POST /v1/watch/token failed: %d", code)
	}
	if !strings.HasPrefix(wtResp.Token, "smw_") || len(wtResp.Token) != 52 {
		t.Fatalf("unexpected watch token response: %+v", wtResp)
	}
}

func TestSignalMetricsPiggybackAndAdaptiveRateSwitch(t *testing.T) {
	stateDir := shortTempDir(t, "sm-netd-piggy-")
	d, err := NewDaemon(t.Context(), Config{
		StateDir:              stateDir,
		ControlSocket:         "",
		UDPPort:               0,
		SignalMetricsInterval: 15 * time.Second,
	})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	defer d.Close()

	metricsCh := make(chan []byte, 16)
	rateCmdCh := make(chan int, 4)

	upgrader := websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }}
	srvMux := http.NewServeMux()
	srvMux.HandleFunc("/api/v1/auth/login", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(proto.AuthResponse{
			AccessToken:  "tok-ws",
			RefreshToken: "ref-ws",
			ExpiresAt:    time.Now().Add(time.Hour).Unix(),
			User:         proto.UserInfo{ID: "u-1", Username: "alice", Role: "user"},
		})
	})
	srvMux.HandleFunc("/api/v1/nodes/register", func(w http.ResponseWriter, r *http.Request) {
		var req proto.RegisterNodeRequest
		_ = json.NewDecoder(r.Body).Decode(&req)
		_ = json.NewEncoder(w).Encode(proto.NodeInfo{ID: req.NodeID, Name: req.Name, OwnerUserID: "u-1"})
	})
	srvMux.HandleFunc("/api/v1/nodes", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"nodes": []proto.NodeInfo{}})
	})
	srvMux.HandleFunc("/api/v1/shares", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"created": []any{}, "grantsGiven": []any{}, "grantsReceived": []any{}})
	})
	srvMux.HandleFunc("/ws/signal", func(w http.ResponseWriter, r *http.Request) {
		ws, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer ws.Close()

		done := make(chan struct{})
		defer close(done)
		go func() {
			for {
				select {
				case <-done:
					return
				case sec := <-rateCmdCh:
					_ = ws.WriteJSON(proto.SignalEnvelope{
						Type:            "metrics_rate",
						IntervalSeconds: sec,
					})
				}
			}
		}()

		for {
			_, raw, err := ws.ReadMessage()
			if err != nil {
				return
			}
			var env proto.SignalEnvelope
			if json.Unmarshal(raw, &env) == nil && env.Type == "metrics" {
				metricsCh <- raw
			}
		}
	})

	pipeLn := newMemPipeListener()
	httpSrv := &http.Server{Handler: srvMux}
	go func() { _ = httpSrv.Serve(pipeLn) }()
	defer func() {
		_ = httpSrv.Close()
		_ = pipeLn.Close()
	}()

	d.SetHTTPClientForTest(&http.Client{
		Transport: &http.Transport{DialContext: pipeLn.DialContext},
		Timeout:   5 * time.Second,
	})
	d.SetWebSocketDialerForTest(&websocket.Dialer{
		NetDialContext:   pipeLn.DialContext,
		HandshakeTimeout: 5 * time.Second,
	})

	// Default SelfPolicy has AllowHostMetrics=true; login starts /ws/signal loop!
	ctrl := d.ControlHandler()
	loginBody, _ := json.Marshal(map[string]string{
		"serverUrl": "http://mesh.local",
		"username":  "alice",
		"password":  "secret",
	})
	rec := httptest.NewRecorder()
	ctrl.ServeHTTP(rec, controlTestRequest(http.MethodPost, "http://unix/v1/auth/login", bytes.NewReader(loginBody)))
	if rec.Code != http.StatusOK {
		t.Fatalf("login failed: %d", rec.Code)
	}

	// 1. Verify initial compact "metrics" frame arrives over /ws/signal (~100 bytes) at default 15s rate
	select {
	case raw := <-metricsCh:
		if len(raw) > 160 {
			t.Fatalf("expected compact ~100 byte metrics frame, got %d bytes: %s", len(raw), string(raw))
		}
		var env proto.SignalEnvelope
		if err := json.Unmarshal(raw, &env); err != nil || env.Metrics == nil || env.Metrics.CPUPercent == nil {
			t.Fatalf("unexpected metrics frame: %s", string(raw))
		}
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for initial /ws/signal metrics piggyback frame")
	}

	if got := d.CurrentSignalMetricsInterval(); got != 15*time.Second {
		t.Fatalf("expected default 15s interval, got %v", got)
	}

	// 2. Server pushes {"type": "metrics_rate", "intervalSeconds": 3} -> netd switches to 3s immediately!
	rateCmdCh <- 3
	select {
	case <-metricsCh:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for metrics frame triggered by metrics_rate=3")
	}
	if got := d.CurrentSignalMetricsInterval(); got != 3*time.Second {
		t.Fatalf("expected adaptive interval to switch to 3s, got %v", got)
	}
}
