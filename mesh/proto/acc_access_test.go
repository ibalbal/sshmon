package proto_test

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func TestACCCapabilitiesAndExpansion(t *testing.T) {
	caps := proto.AllCapabilities()
	if len(caps) != 9 {
		t.Fatalf("expected 9 wire capabilities, got %d", len(caps))
	}
	for _, c := range caps {
		if !c.Valid() {
			t.Fatalf("capability %q should be valid", c)
		}
		var decoded proto.CapabilityID
		if err := json.Unmarshal([]byte(`"`+string(c)+`"`), &decoded); err != nil || decoded != c {
			t.Fatalf("decode capability %q failed: %v", c, err)
		}
		if c == proto.CapMetricsLive {
			if c.AllowsAsk() {
				t.Fatal("metrics.live must not allow ask")
			}
			if err := proto.PolicyAsk.ValidateForCapability(c); err == nil {
				t.Fatal("PolicyAsk must fail for metrics.live")
			}
		} else {
			if !c.AllowsAsk() {
				t.Fatalf("%q should allow ask", c)
			}
			if err := proto.PolicyAsk.ValidateForCapability(c); err != nil {
				t.Fatalf("PolicyAsk failed for %q: %v", c, err)
			}
		}
		wantSingle := c == proto.CapTerminalObserve || c == proto.CapTerminalOperate
		if c.AllowedInSingleSessionShare() != wantSingle {
			t.Fatalf("AllowedInSingleSessionShare(%q) = %v, want %v", c, c.AllowedInSingleSessionShare(), wantSingle)
		}
	}

	var badCap proto.CapabilityID
	if err := json.Unmarshal([]byte(`"terminal.admin"`), &badCap); err == nil {
		t.Fatal("unknown capability must fail")
	}

	// terminal.operate implies terminal.observe; terminal.manage does NOT imply terminal.operate.
	expOp, err := proto.ExpandCapabilities([]proto.CapabilityID{proto.CapTerminalOperate})
	if err != nil || !reflect.DeepEqual(expOp, []proto.CapabilityID{proto.CapTerminalObserve, proto.CapTerminalOperate}) {
		t.Fatalf("ExpandCapabilities(operate) = (%v, %v)", expOp, err)
	}
	expMgr, err := proto.ExpandCapabilities([]proto.CapabilityID{proto.CapTerminalManage})
	if err != nil || !reflect.DeepEqual(expMgr, []proto.CapabilityID{proto.CapTerminalManage}) {
		t.Fatalf("ExpandCapabilities(manage) = (%v, %v)", expMgr, err)
	}
}

func TestACCAccessRequestAndResponseValidation(t *testing.T) {
	req := proto.AccessRequest{
		Action:              proto.AccessActionRequest,
		RequestID:           testRequestID,
		PeerOnlineSessionID: testGuestOnlineID,
		Subject: &proto.AccessSubject{
			Kind:    proto.AccessSubjectShareGrant,
			GrantID: testGrantID,
		},
		Resource: &proto.AccessResource{
			Kind:                    proto.AccessResourceTerminalSession,
			SessionID:               "mpty-ep7-4b1c001122334455",
			ExpectedShellGeneration: 3,
		},
		Capabilities:          []proto.CapabilityID{proto.CapTerminalObserve},
		Targets:               &proto.AccessTargets{Ports: []uint16{}, CIDRs: []string{}},
		DisplayHintDeviceName: "iPhone 17 Pro",
	}
	if err := req.Validate(); err != nil {
		t.Fatalf("valid AccessRequest failed: %v", err)
	}

	// Valid wait & cancel actions carry no subject/resource/capabilities/targets.
	for _, act := range []proto.AccessRequestAction{proto.AccessActionWait, proto.AccessActionCancel} {
		w := proto.AccessRequest{Action: act, RequestID: testRequestID}
		if err := w.Validate(); err != nil {
			t.Fatalf("%s valid request failed: %v", act, err)
		}
		badW := w
		badW.Capabilities = []proto.CapabilityID{proto.CapMetricsLive}
		if err := badW.Validate(); err == nil {
			t.Fatalf("%s with capabilities must fail", act)
		}
	}

	// Single-session request forbids terminal.manage and files.sftp.
	badSingle := req
	badSingle.Capabilities = []proto.CapabilityID{proto.CapTerminalManage}
	if err := badSingle.Validate(); err == nil {
		t.Fatal("terminal.manage on terminalSession resource must fail")
	}

	// port.forward requires targets.ports; lan.access requires targets.ports + targets.cidrs.
	hostReq := proto.AccessRequest{
		Action:              proto.AccessActionRequest,
		RequestID:           testRequestID,
		PeerOnlineSessionID: testGuestOnlineID,
		Subject:             &proto.AccessSubject{Kind: proto.AccessSubjectOwnDevice},
		Resource:            &proto.AccessResource{Kind: proto.AccessResourceHost},
		Capabilities:        []proto.CapabilityID{proto.CapPortForward},
	}
	if err := hostReq.Validate(); err == nil {
		t.Fatal("port.forward without targets.ports must fail")
	}
	hostReq.Targets = &proto.AccessTargets{Ports: []uint16{8080}, CIDRs: []string{}}
	if err := hostReq.Validate(); err != nil {
		t.Fatalf("valid port.forward failed: %v", err)
	}
	hostReq.Capabilities = []proto.CapabilityID{proto.CapLANAccess}
	if err := hostReq.Validate(); err == nil {
		t.Fatal("lan.access without targets.cidrs must fail")
	}
	hostReq.Targets.CIDRs = []string{"192.168.1.0/24"}
	if err := hostReq.Validate(); err != nil {
		t.Fatalf("valid lan.access failed: %v", err)
	}

	// ownDevice with grantId must fail.
	badSubj := hostReq
	badSubj.Subject = &proto.AccessSubject{Kind: proto.AccessSubjectOwnDevice, GrantID: testGrantID}
	if err := badSubj.Validate(); err == nil {
		t.Fatal("ownDevice with grantId must fail")
	}

	// AccessResponse pending vs allowed vs denied invariants.
	deadline := time.Date(2026, 12, 26, 10, 1, 0, 0, time.UTC)
	leaseExp := time.Date(2026, 12, 26, 10, 2, 0, 0, time.UTC)
	zero := uint64(0)

	pending := proto.AccessResponse{Status: proto.AccessStatusPending, RequestID: testRequestID, Deadline: &deadline}
	if pending.Status.IsTerminal() || pending.Validate() != nil {
		t.Fatalf("valid pending response failed: %v", pending.Validate())
	}
	badPending := pending
	badPending.AccessID = testAccessID
	if badPending.Validate() == nil {
		t.Fatal("pending response carrying accessId must fail")
	}

	allowed := proto.AccessResponse{
		Status:              proto.AccessStatusAllowed,
		RequestID:           testRequestID,
		AccessID:            testAccessID,
		HostOnlineSessionID: testHostOnlineID,
		GrantedCapabilities: []proto.CapabilityID{proto.CapTerminalObserve},
		VisibleFromOffset:   &zero,
		LeaseExpiresAt:      &leaseExp,
	}
	if !allowed.Status.IsTerminal() || allowed.Validate() != nil {
		t.Fatalf("valid allowed response failed: %v", allowed.Validate())
	}
	rawAllowed, err := json.Marshal(allowed)
	if err != nil || !strings.Contains(string(rawAllowed), `"visibleFromOffset":0`) {
		t.Fatalf("explicit visibleFromOffset:0 must serialize: %s (%v)", rawAllowed, err)
	}
	badAllowed := allowed
	badAllowed.ErrorCode = proto.StreamOpenAccessDenied
	if badAllowed.Validate() == nil {
		t.Fatal("allowed response carrying errorCode must fail")
	}
	dupAllowed := allowed
	dupAllowed.GrantedCapabilities = []proto.CapabilityID{proto.CapTerminalObserve, proto.CapTerminalObserve}
	if dupAllowed.Validate() == nil {
		t.Fatal("allowed response with duplicate grantedCapabilities must fail")
	}

	denied := proto.AccessResponse{
		Status:    proto.AccessStatusDenied,
		RequestID: testRequestID,
		ErrorCode: proto.StreamOpenInteractionUnavailable,
		Error:     "host confirmation UI unavailable",
	}
	if !denied.Status.IsTerminal() || denied.Validate() != nil {
		t.Fatalf("valid denied response failed: %v", denied.Validate())
	}
	badDenied := denied
	badDenied.Upgrade = &proto.Upgrade{Target: "peerNetd", RequiredVersion: "2.0"}
	if badDenied.Validate() == nil {
		t.Fatal("denied response with upgrade payload on non-upgradeRequired code must fail")
	}
	missingUpgrade := proto.AccessResponse{
		Status:    proto.AccessStatusDenied,
		RequestID: testRequestID,
		ErrorCode: proto.StreamOpenUpgradeRequired,
		Error:     "upgrade required",
	}
	if missingUpgrade.Validate() == nil {
		t.Fatal("denied upgradeRequired response without upgrade payload must fail")
	}
	missingUpgrade.Upgrade = &proto.Upgrade{Target: "peerNetd", RequiredVersion: "2.0"}
	if err := missingUpgrade.Validate(); err != nil {
		t.Fatalf("valid denied upgradeRequired response failed: %v", err)
	}
	for _, wrongTarget := range []string{"app", "localNetd", "server", "relay"} {
		badDir := missingUpgrade
		badDir.Upgrade = &proto.Upgrade{Target: wrongTarget, RequiredVersion: "2.0"}
		if badDir.Validate() == nil {
			t.Errorf("Peer AccessResponse upgradeRequired must reject target %q", wrongTarget)
		}
	}
}

func TestACCAuthSnapshotInvariants(t *testing.T) {
	leaseExp := time.Date(2026, 12, 26, 10, 2, 0, 0, time.UTC)
	grantExp := time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC)
	guestPrincipal := proto.MeshPrincipal{ServerFingerprint: testServerFP, UserID: "usr-01j9guest00000000000000000000"}
	ownerPrincipal := proto.MeshPrincipal{ServerFingerprint: testServerFP, UserID: "usr-01j9k8m7n6p5q4r3s2t1v0w9x8"}

	snap := proto.AuthSnapshot{
		OnlineSessionID: testHostOnlineID,
		AuthRevision:    42,
		LeaseExpiresAt:  leaseExp,
		Peers: []proto.AuthSnapshotPeer{
			{
				Principal:            guestPrincipal,
				NodeID:               proto.NodeID("nd-11223344556677889900aabbccddeeff"),
				PublicKeyFingerprint: proto.SHA256Fingerprint("sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
				Approved:             true,
				Online:               true,
				OnlineSessionID:      testGuestOnlineID,
				PrivacyMode:          proto.PrivacyModeStandard,
				PrivacyRevision:      3,
				RouteEndpoints:       []string{},
			},
			{
				Principal:            ownerPrincipal,
				NodeID:               proto.NodeID("nd-22334455667788990011aabbccddeeff"),
				PublicKeyFingerprint: proto.SHA256Fingerprint("sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"),
				Approved:             true,
				Online:               true,
				OnlineSessionID:      proto.OnlineSessionID("os-7b4c00112233445566778899aabbccdd"),
				PrivacyMode:          proto.PrivacyModeStandard,
				PrivacyRevision:      2,
				RouteEndpoints:       []string{"192.168.1.24:41820"},
			},
		},
		Grants: []proto.AuthSnapshotGrant{{
			ShareID:          testShareID,
			GrantID:          testGrantID,
			GranteePrincipal: guestPrincipal,
			Resource: proto.GrantResource{
				Kind:            proto.AccessResourceTerminalSession,
				HostLocalHostID: testLocalHostID,
				HostNodeID:      testHostNodeID,
				HostSessionID:   "mpty-ep7-4b1c001122334455",
				ShellGeneration: 3,
			},
			Capabilities:           []proto.CapabilityID{proto.CapTerminalObserve},
			MaxConcurrentAccess:    1,
			RequireConfirmEachTime: false,
			CrossAccountRelayOnly:  true,
			GrantExpiresAt:         grantExp,
		}},
	}
	if err := snap.Validate(); err != nil {
		t.Fatalf("valid AuthSnapshot failed: %v", err)
	}
	stdViewer := proto.AuthSnapshotViewer{Principal: ownerPrincipal, PrivacyMode: proto.PrivacyModeStandard}
	if err := snap.ValidateForViewer(stdViewer); err != nil {
		t.Fatalf("valid AuthSnapshot ValidateForViewer failed: %v", err)
	}

	// Forging crossAccountRelayOnly=false on a cross-account grant MUST fail ValidateForViewer (even with or without leaked endpoints).
	forgedGrant := snap
	forgedGrant.Grants = append([]proto.AuthSnapshotGrant(nil), snap.Grants...)
	forgedGrant.Grants[0].CrossAccountRelayOnly = false
	if err := forgedGrant.ValidateForViewer(stdViewer); err == nil {
		t.Fatal("cross-account grant with crossAccountRelayOnly=false must fail ValidateForViewer")
	}
	forgedGrant.Peers = append([]proto.AuthSnapshotPeer(nil), snap.Peers...)
	forgedGrant.Peers[0].RouteEndpoints = []string{"198.51.100.10:41820"}
	if err := forgedGrant.ValidateForViewer(stdViewer); err == nil {
		t.Fatal("forged cross-account grant + leaked routeEndpoints must fail ValidateForViewer")
	}

	// Viewer in relayOnly mode forbids routeEndpoints even on own-account peers.
	relayViewer := proto.AuthSnapshotViewer{Principal: ownerPrincipal, PrivacyMode: proto.PrivacyModeRelayOnly}
	if err := snap.ValidateForViewer(relayViewer); err == nil {
		t.Fatal("relayOnly viewer with own-device routeEndpoints must fail ValidateForViewer")
	}

	// Multiple grants to same cross-account principal: valid when all set crossAccountRelayOnly=true & peer has no endpoints; invalid if one flips false.
	multiGrant := snap
	secondGrant := snap.Grants[0]
	secondGrant.GrantID = proto.GrantID("gr-550e8400-e29b-41d4-a716-446655440098")
	multiGrant.Grants = []proto.AuthSnapshotGrant{snap.Grants[0], secondGrant}
	if err := multiGrant.ValidateForViewer(stdViewer); err != nil {
		t.Fatalf("valid multi-grant same cross-account principal failed: %v", err)
	}
	multiGrant.Grants[1].CrossAccountRelayOnly = false
	if err := multiGrant.ValidateForViewer(stdViewer); err == nil {
		t.Fatal("multi-grant with one crossAccountRelayOnly=false must fail ValidateForViewer")
	}

	// Strict JSON decode rejects missing privacyRevision, privacyRevision=0, missing/null grantExpiresAt, missing crossAccountRelayOnly.
	rawSnap, err := json.Marshal(snap)
	if err != nil {
		t.Fatal(err)
	}
	for name, mut := range map[string]func(map[string]any){
		"missingPrivacyRevision": func(m map[string]any) { delete(m["peers"].([]any)[0].(map[string]any), "privacyRevision") },
		"zeroPrivacyRevision":    func(m map[string]any) { m["peers"].([]any)[0].(map[string]any)["privacyRevision"] = 0 },
		"nullRouteEndpoints":     func(m map[string]any) { m["peers"].([]any)[0].(map[string]any)["routeEndpoints"] = nil },
		"missingGrantExpiresAt":  func(m map[string]any) { delete(m["grants"].([]any)[0].(map[string]any), "grantExpiresAt") },
		"nullGrantExpiresAt":     func(m map[string]any) { m["grants"].([]any)[0].(map[string]any)["grantExpiresAt"] = nil },
		"missingRelayOnlyFlag":   func(m map[string]any) { delete(m["grants"].([]any)[0].(map[string]any), "crossAccountRelayOnly") },
	} {
		var obj map[string]any
		if err := json.Unmarshal(rawSnap, &obj); err != nil {
			t.Fatal(err)
		}
		mut(obj)
		badBytes, _ := json.Marshal(obj)
		if err := json.Unmarshal(badBytes, new(proto.AuthSnapshot)); err == nil {
			t.Errorf("AuthSnapshot JSON negative %s must fail", name)
		}
	}

	// D17 violation: cross-account relay-only grantee peer leaking routeEndpoints must fail.
	leakedGuest := snap
	leakedGuest.Peers = append([]proto.AuthSnapshotPeer(nil), snap.Peers...)
	leakedGuest.Peers[0].RouteEndpoints = []string{"198.51.100.10:41820"}
	if err := leakedGuest.Validate(); err == nil {
		t.Fatal("cross-account relay-only peer with routeEndpoints must fail")
	}

	// Relay-Only peer leaking routeEndpoints must fail.
	leakedRelayOnly := snap
	leakedRelayOnly.Peers = append([]proto.AuthSnapshotPeer(nil), snap.Peers...)
	leakedRelayOnly.Peers[1].PrivacyMode = proto.PrivacyModeRelayOnly
	if err := leakedRelayOnly.Validate(); err == nil {
		t.Fatal("relayOnly peer with routeEndpoints must fail")
	}

	// Offline peer carrying onlineSessionId or routeEndpoints must fail.
	badOffline := snap
	badOffline.Peers = append([]proto.AuthSnapshotPeer(nil), snap.Peers...)
	badOffline.Peers[1].Online = false
	if err := badOffline.Validate(); err == nil {
		t.Fatal("offline peer with onlineSessionId must fail")
	}

	// Single-session grant with shellGeneration=0 must fail.
	badGen := snap
	badGen.Grants = append([]proto.AuthSnapshotGrant(nil), snap.Grants...)
	badGen.Grants[0].Resource.ShellGeneration = 0
	if err := badGen.Validate(); err == nil {
		t.Fatal("single-session grant with shellGeneration=0 must fail")
	}

	// Route endpoint with port 0 must fail.
	badPort := snap
	badPort.Peers = append([]proto.AuthSnapshotPeer(nil), snap.Peers...)
	badPort.Peers[1].RouteEndpoints = []string{"192.168.1.24:0"}
	if err := badPort.Validate(); err == nil {
		t.Fatal("routeEndpoint with port 0 must fail")
	}
}

func TestACCApprovalDeliveryAndPrivacyWire(t *testing.T) {
	dlv := proto.ApprovalDelivery{
		DeliveryID:               testDeliveryID,
		BrokerHostID:             testLocalHostID,
		BrokerOnlineSessionID:    testHostOnlineID,
		ApprovalID:               "apr-1",
		AttemptID:                "att-1",
		ActionDigest:             testServerFP,
		RecipientDeviceID:        testHostNodeID,
		RecipientOnlineSessionID: testGuestOnlineID,
		AllowedDecisionScope:     proto.ApprovalScopeOnce,
		ExpiresAt:                time.Date(2026, 12, 26, 10, 5, 0, 0, time.UTC),
	}
	raw, err := json.Marshal(dlv)
	if err != nil {
		t.Fatal(err)
	}
	var decoded proto.ApprovalDelivery
	if err := json.Unmarshal(raw, &decoded); err != nil || decoded != dlv {
		t.Fatalf("ApprovalDelivery round-trip failed: %+v (%v)", decoded, err)
	}
	if !decoded.AllowsDecisionScope(proto.ApprovalScopeOnce) {
		t.Fatal("once delivery must allow once")
	}
	if decoded.AllowsDecisionScope(proto.ApprovalScopeWorkspace) {
		t.Fatal("once delivery must never escalate to workspace")
	}
	// Reject unknown JSON field and invalid decision scope.
	if err := json.Unmarshal([]byte(`{"deliveryId":"dlv-550e8400-e29b-41d4-a716-4466554400aa","extra":1}`), &decoded); err == nil {
		t.Fatal("unknown field on ApprovalDelivery must fail")
	}
	badScope := strings.Replace(string(raw), `"once"`, `"forever"`, 1)
	if err := json.Unmarshal([]byte(badScope), &decoded); err == nil {
		t.Fatal("invalid allowedDecisionScope must fail")
	}

	if err := (proto.PrivacyModeUpdateRequest{PrivacyMode: proto.PrivacyModeRelayOnly, PrivacyRevision: 1}).Validate(); err != nil {
		t.Fatalf("valid PrivacyModeUpdateRequest failed: %v", err)
	}
	if err := (proto.PrivacyModeUpdateRequest{PrivacyMode: proto.PrivacyModeRelayOnly, PrivacyRevision: 0}).Validate(); err == nil {
		t.Fatal("privacyRevision=0 must fail")
	}
	if err := (proto.RelayWakeSignal{TargetNodeID: testHostNodeID, OnlineSessionID: testHostOnlineID}).Validate(); err != nil {
		t.Fatalf("valid RelayWakeSignal failed: %v", err)
	}
}
