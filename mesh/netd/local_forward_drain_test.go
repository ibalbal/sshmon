package netd

import (
	"bufio"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"sshmon/mesh/connsvc"
	"sshmon/mesh/proto"
)

func TestMeshLocalForwardDrain(t *testing.T) {
	a, b, _, _ := newTestPeerPair(t, 0)
	connectSameAccountPair(t, a, b)
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, r.URL.Path)
	}))
	defer backend.Close()
	remote := backend.Listener.Addr().(*net.TCPAddr).Port
	if err := b.SetSelfPolicyLocal(proto.NodeSelfPolicy{AllowLocalForwards: true, LocalForwardPorts: []int{remote}}); err != nil {
		t.Fatal(err)
	}
	hooks := ConnServiceHooks(func() (*Daemon, error) { return a, nil }, connsvc.Hooks{})
	old, err := hooks.StartLocalForward(t.Context(), b.SelfNodeID(), remote, 0)
	if err != nil {
		t.Fatal(err)
	}
	m := a.forwardManager
	m.mu.Lock()
	f := m.forwards[old.ID]
	m.mu.Unlock()
	wire, err := net.DialTimeout("tcp", old.BindAddr, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer wire.Close()
	if err := wire.SetDeadline(time.Now().Add(10 * time.Second)); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(wire)
	roundtrip := func(path string) {
		t.Helper()
		if _, err := fmt.Fprintf(wire, "GET %s HTTP/1.1\r\nHost: fixture\r\n\r\n", path); err != nil {
			t.Fatal(err)
		}
		res, err := http.ReadResponse(reader, nil)
		if err != nil {
			t.Fatalf("%s: %v", path, err)
		}
		defer res.Body.Close()
		data, err := io.ReadAll(res.Body)
		if err != nil || string(data) != path {
			t.Fatalf("%s: %s, %v", path, data, err)
		}
	}
	roundtrip("/before")
	if err := hooks.DrainLocalForward(old.ID); err != nil {
		t.Fatal(err)
	}
	if got := hooks.ListLocalForwards(b.SelfNodeID()); len(got) != 0 {
		t.Fatalf("draining listener still listed: %+v", got)
	}
	if c, err := net.DialTimeout("tcp", old.BindAddr, time.Second); err == nil {
		c.Close()
		t.Fatal("draining listener accepted a connection")
	}
	replacement, err := hooks.StartLocalForward(t.Context(), b.SelfNodeID(), remote, old.LocalPort)
	if err != nil {
		t.Fatal(err)
	}
	defer hooks.StopLocalForward(replacement.ID, 0)
	roundtrip("/after")
	wire.Close()
	select {
	case <-f.ctx.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("last stream did not release retired forward")
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.forwards[old.ID] != nil || m.forwards[replacement.ID] == nil {
		t.Fatal("drain did not release exactly the old forward")
	}
}
