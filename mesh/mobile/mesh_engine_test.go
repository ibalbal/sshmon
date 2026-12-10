package mobile

import (
	"encoding/json"
	"testing"

	"sshmon/mesh/proto"
)

func TestMobileHibernateWakeNetworkChangedAndLazyRelayDial(t *testing.T) {
	runtime, err := newRuntime(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer runtime.Close()

	d, err := runtime.engine.EnsureDaemon()
	if err != nil {
		t.Fatalf("EnsureDaemon: %v", err)
	}
	if d.IsWSSRelayConnected() {
		t.Fatal("lazy relay dial must keep WSS /relay disconnected while idle")
	}

	// 1. Hibernate via MeshCall.
	hibRaw := runtime.MeshCall(`{"action":"hibernate"}`)
	var hibEnv struct {
		OK         bool               `json:"ok"`
		Hibernated bool               `json:"hibernated"`
		Status     proto.DaemonStatus `json:"status"`
	}
	if err := json.Unmarshal([]byte(hibRaw), &hibEnv); err != nil || !hibEnv.OK || !hibEnv.Hibernated || !hibEnv.Status.Hibernated {
		t.Fatalf("hibernate failed: err=%v resp=%s", err, hibRaw)
	}

	// 2. status & networkChanged MUST NOT wake a hibernated mobile engine.
	stRaw := runtime.MeshCall(`{"action":"status"}`)
	var stEnv struct {
		OK     bool               `json:"ok"`
		Status proto.DaemonStatus `json:"status"`
	}
	if err := json.Unmarshal([]byte(stRaw), &stEnv); err != nil || !stEnv.OK || !stEnv.Status.Hibernated {
		t.Fatalf("status unexpectedly woke hibernated engine: err=%v resp=%s", err, stRaw)
	}
	ncRaw := runtime.MeshCall(`{"action":"networkChanged"}`)
	var ncEnv struct {
		OK         bool `json:"ok"`
		Hibernated bool `json:"hibernated"`
	}
	if err := json.Unmarshal([]byte(ncRaw), &ncEnv); err != nil || !ncEnv.OK || !ncEnv.Hibernated {
		t.Fatalf("networkChanged unexpectedly woke hibernated engine: err=%v resp=%s", err, ncRaw)
	}

	// 3. Wake via MeshCall({"action":"wakeOnDemand"}).
	wakeRaw := runtime.MeshCall(`{"action":"wakeOnDemand"}`)
	var wakeEnv struct {
		OK         bool               `json:"ok"`
		Hibernated bool               `json:"hibernated"`
		Status     proto.DaemonStatus `json:"status"`
	}
	if err := json.Unmarshal([]byte(wakeRaw), &wakeEnv); err != nil || !wakeEnv.OK || wakeEnv.Hibernated || wakeEnv.Status.Hibernated {
		t.Fatalf("wakeOnDemand failed: err=%v resp=%s", err, wakeRaw)
	}

	// 4. listMeshForwards returns empty list cleanly when no forwards are active.
	listRaw := runtime.MeshCall(`{"action":"listMeshForwards"}`)
	var listEnv struct {
		OK       bool                       `json:"ok"`
		Forwards []proto.LocalForwardStatus `json:"forwards"`
	}
	if err := json.Unmarshal([]byte(listRaw), &listEnv); err != nil || !listEnv.OK || len(listEnv.Forwards) != 0 {
		t.Fatalf("listMeshForwards failed: err=%v resp=%s", err, listRaw)
	}
}
