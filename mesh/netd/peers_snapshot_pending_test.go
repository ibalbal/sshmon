package netd

import (
	"testing"

	"sshmon/mesh/proto"
)

// The server omits this account's quarantined (PendingApproval) nodes from signaling
// peers_snapshot envelopes, while GET /api/v1/nodes lists them. A snapshot arriving after an
// HTTP directory refresh must not prune the pending node, but must still prune approved nodes
// that disappeared from the snapshot.
func TestPeersSnapshotKeepsPendingApprovalPeers(t *testing.T) {
	d, err := NewDaemon(t.Context(), Config{StateDir: t.TempDir(), UDPPort: 0})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	defer d.Close()

	d.SyncPeersFromList([]proto.NodeInfo{
		{ID: "peer-pending", Name: "Pending Mac", PendingApproval: true},
		{ID: "peer-approved-gone", Name: "Removed Mac"},
		{ID: "peer-approved-kept", Name: "Kept Mac"},
	})

	d.processSignalEnvelope(proto.SignalEnvelope{
		Type:  "peers_snapshot",
		Peers: []proto.NodeInfo{{ID: "peer-approved-kept", Name: "Kept Mac"}},
	})

	got := map[string]bool{}
	for _, p := range d.BuildStatus().Peers {
		got[p.Node.ID] = p.Node.PendingApproval
	}
	if pending, ok := got["peer-pending"]; !ok || !pending {
		t.Fatalf("peers_snapshot pruned pending-approval peer; peers=%v", got)
	}
	if _, ok := got["peer-approved-kept"]; !ok {
		t.Fatalf("approved peer present in snapshot was dropped; peers=%v", got)
	}
	if _, ok := got["peer-approved-gone"]; ok {
		t.Fatalf("approved peer absent from snapshot was not pruned; peers=%v", got)
	}
}
