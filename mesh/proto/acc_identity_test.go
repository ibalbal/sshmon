package proto_test

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

const (
	testLocalHostID   = proto.LocalHostID("lh-550e8400-e29b-41d4-a716-446655440000")
	testServerFP      = proto.SHA256Fingerprint("sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
	testPubKeyFP      = proto.SHA256Fingerprint("sha256:fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210")
	testHostNodeID    = proto.NodeID("nd-8f91a2b3c4d5e6f708192a3b4c5d6e7f")
	testHostOnlineID  = proto.OnlineSessionID("os-3e8a00112233445566778899aabbccdd")
	testGuestOnlineID = proto.OnlineSessionID("os-9a2f00112233445566778899aabbccdd")
	testAccessID      = proto.AccessID("ax-3e8a00112233445566778899aabbccdd")
	testRequestID     = proto.RequestID("ar-550e8400-e29b-41d4-a716-446655440001")
	testBackendID     = proto.BackendID("bk-550e8400-e29b-41d4-a716-446655440002")
	testShareID       = proto.ShareID("sh-550e8400-e29b-41d4-a716-446655440077")
	testGrantID       = proto.GrantID("gr-550e8400-e29b-41d4-a716-446655440099")
	testOpID          = proto.OperationID("op-99999999-aaaa-4bbb-8ccc-dddddddddddd")
	testCredRef       = proto.CredRef("cred-a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d")
	testOldCredRef    = proto.CredRef("cred-00000000-1111-4222-8333-444444444444")
	testRefreshFamID  = proto.RefreshFamilyID("rf-11111111-2222-4333-8444-555555555555")
	testDeliveryID    = proto.DeliveryID("dlv-550e8400-e29b-41d4-a716-4466554400aa")
)

func TestACCStrongIdentityFormats(t *testing.T) {
	validJSON := func(raw string, dst any) {
		t.Helper()
		if err := json.Unmarshal([]byte(raw), dst); err != nil {
			t.Fatalf("expected valid %T for %s, got %v", dst, raw, err)
		}
	}
	invalidJSON := func(raw string, dst any) {
		t.Helper()
		if err := json.Unmarshal([]byte(raw), dst); err == nil {
			t.Fatalf("expected error decoding %s into %T", raw, dst)
		}
	}

	validJSON(`"lh-550e8400-e29b-41d4-a716-446655440000"`, new(proto.LocalHostID))
	for _, bad := range []string{
		`""`, `null`, `123`, `"lh-550e8400e29b41d4a716446655440000"`,
		`"LH-550e8400-e29b-41d4-a716-446655440000"`,
		`"lh-550E8400-e29b-41d4-a716-446655440000"`,
		`"lh-550e8400-e29b-11d4-a716-446655440000"`, // UUIDv1 not v4
		`"lh-550e8400-e29b-41d4-0716-446655440000"`, // invalid variant nibble
		`"nd-550e8400-e29b-41d4-a716-446655440000"`,
	} {
		invalidJSON(bad, new(proto.LocalHostID))
	}

	validJSON(`"`+string(testServerFP)+`"`, new(proto.SHA256Fingerprint))
	for _, bad := range []string{
		`""`, `null`, `"SHA256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"`,
		`"sha256:0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef"`,
		`"sha256:0123456789abcdef"`,
		`"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdez"`,
	} {
		invalidJSON(bad, new(proto.SHA256Fingerprint))
	}

	validJSON(`"`+string(testHostNodeID)+`"`, new(proto.NodeID))
	validJSON(`"`+string(testHostOnlineID)+`"`, new(proto.OnlineSessionID))
	validJSON(`"`+string(testAccessID)+`"`, new(proto.AccessID))
	for _, bad := range []string{
		`""`, `"nd-8f91a2b3-c4d5-46f7-8819-2a3b4c5d6e7f"`, `"nd-8F91a2b3c4d5e6f708192a3b4c5d6e7f"`,
		`"nd-8f91a2b3c4d5e6f7"`, `"os-8f91a2b3c4d5e6f708192a3b4c5d6e7f"`,
	} {
		invalidJSON(bad, new(proto.NodeID))
	}
	invalidJSON(`"nd-3e8a00112233445566778899aabbccdd"`, new(proto.OnlineSessionID))
	invalidJSON(`"os-3e8a00112233445566778899aabbccdd"`, new(proto.AccessID))

	// Business IDs accept both lowercase RFC 4122 UUIDv4 and 32-char lowercase hex.
	cases := []struct {
		prefix string
		make   func() any
	}{
		{"ar-", func() any { return new(proto.RequestID) }},
		{"bk-", func() any { return new(proto.BackendID) }},
		{"sh-", func() any { return new(proto.ShareID) }},
		{"gr-", func() any { return new(proto.GrantID) }},
		{"op-", func() any { return new(proto.OperationID) }},
		{"cred-", func() any { return new(proto.CredRef) }},
		{"rf-", func() any { return new(proto.RefreshFamilyID) }},
		{"dlv-", func() any { return new(proto.DeliveryID) }},
	}
	for _, tc := range cases {
		validJSON(`"`+tc.prefix+`550e8400-e29b-41d4-a716-446655440001"`, tc.make())
		validJSON(`"`+tc.prefix+`0123456789abcdef0123456789abcdef"`, tc.make())
		invalidJSON(`"`+tc.prefix+`550E8400-e29b-41d4-a716-446655440001"`, tc.make())
		invalidJSON(`"`+tc.prefix+`550e8400-e29b-11d4-a716-446655440001"`, tc.make())
		invalidJSON(`"`+tc.prefix+`short"`, tc.make())
		invalidJSON(`"wrong-550e8400-e29b-41d4-a716-446655440001"`, tc.make())
		invalidJSON(`null`, tc.make())
	}
}

func TestACCServerURLNormalizationAndTrustRoot(t *testing.T) {
	tests := []struct {
		in   string
		want string
	}{
		{"https://MESH.Example.COM:443/", "https://mesh.example.com"},
		{"http://Example.com:80", "http://example.com"},
		{"https://mesh.example.com:8443/coord/v1/", "https://mesh.example.com:8443/coord/v1"},
		{"https://[::1]:443/", "https://[::1]"},
		{"https://[::1]:8443/sub/", "https://[::1]:8443/sub"},
		{"https://mesh.example.com/a%3Fb/", "https://mesh.example.com/a%3Fb"},
		{"https://mesh.example.com/a%23b/", "https://mesh.example.com/a%23b"},
		{"https://mesh.example.com/a%20b/", "https://mesh.example.com/a%20b"},
		{"https://mesh.example.com/x/../a%3Fb/", "https://mesh.example.com/a%3Fb"},
		{"https://mesh.example.com/a%2Fb/中文/", "https://mesh.example.com/a%2Fb/%E4%B8%AD%E6%96%87"},
		{"https://mesh.example.com/x/../a%2fb/中文", "https://mesh.example.com/a%2Fb/%E4%B8%AD%E6%96%87"},
		{"https://mesh.example.com/a%252Fb/", "https://mesh.example.com/a%252Fb"},
		{"https://mesh.example.com/a%25b/", "https://mesh.example.com/a%25b"},
		{"https://mesh.example.com/a%252Fb/中文/", "https://mesh.example.com/a%252Fb/%E4%B8%AD%E6%96%87"},
	}
	for _, tc := range tests {
		got, err := proto.NormalizeServerURL(tc.in)
		if err != nil || got != tc.want {
			t.Fatalf("NormalizeServerURL(%q) = (%q, %v), want %q", tc.in, got, err, tc.want)
		}
		again, err := proto.NormalizeServerURL(got)
		if err != nil || again != got {
			t.Fatalf("NormalizeServerURL not idempotent on %q: (%q, %v)", got, again, err)
		}
	}
	for _, bad := range []string{
		"", "ftp://mesh.example.com", "https://user:pass@mesh.example.com",
		"https://mesh.example.com?a=1", "https://mesh.example.com#frag",
		"https://mesh.example.com:99999", "https://mesh.example.com/a b",
		"https://mesh.example.com:", "https://mesh.example.com/a%00b",
		"https://mesh.example.com/%2e%2e/secret",
	} {
		if _, err := proto.NormalizeServerURL(bad); err == nil {
			t.Errorf("expected NormalizeServerURL(%q) to fail", bad)
		}
	}

	s1 := proto.ServerIdentity{PinnedTrustRoot: testServerFP, ServerURL: "https://a.example.com"}
	s2 := proto.ServerIdentity{PinnedTrustRoot: testServerFP, ServerURL: "https://b.example.com"}
	s3 := proto.ServerIdentity{PinnedTrustRoot: testPubKeyFP, ServerURL: "https://a.example.com"}
	if !s1.SameTrustRoot(s2) {
		t.Fatal("domain change with same trust root must match")
	}
	if s1.SameTrustRoot(s3) {
		t.Fatal("same URL with different trust root must not match")
	}
}

func TestACCMembershipStoreSnapshotValidation(t *testing.T) {
	now := time.Date(2026, 12, 26, 10, 0, 0, 0, time.UTC)
	principal := proto.MeshPrincipal{ServerFingerprint: testServerFP, UserID: "usr-01j9k8m7n6p5q4r3s2t1v0w9x8"}
	snap := proto.MembershipStoreSnapshot{
		SchemaVersion: proto.MembershipStoreSchemaVersion,
		LocalHostID:   testLocalHostID,
		DesiredOnline: &proto.DesiredOnline{
			Principal: principal,
			ServerURL: "https://mesh.example.com",
			Revision:  7,
		},
		Identities: []proto.DeviceIdentityRecord{{
			Principal:            principal,
			ServerURL:            "https://mesh.example.com",
			NodeID:               testHostNodeID,
			KeyRef:               "key-nd-8f91a2b3c4d5e6f708192a3b4c5d6e7f",
			PublicKeyFingerprint: testPubKeyFP,
			DeviceName:           "MacBook Pro",
			DeviceGen:            1,
			State:                proto.DeviceIdentityRegistered,
			CredRef:              testCredRef,
			CredRevision:         4,
			RefreshFamilyID:      testRefreshFamID,
			CreatedAt:            now,
		}},
		PendingOps: []proto.MembershipPendingOp{{
			OperationID:     testOpID,
			Kind:            proto.PendingOpRevokeRefresh,
			Principal:       principal,
			NodeID:          testHostNodeID,
			RefreshFamilyID: proto.RefreshFamilyID("rf-00000000-1111-4222-8333-444444444444"),
			CredRef:         testOldCredRef,
			CreatedAt:       now.Add(-10 * time.Minute),
		}},
		ObsoleteCredRefs: []proto.CredRef{testOldCredRef},
	}
	if err := snap.Validate(); err != nil {
		t.Fatalf("valid snapshot failed: %v", err)
	}

	// Logged-out snapshot serializes desiredOnline as explicit JSON null.
	loggedOut := snap
	loggedOut.DesiredOnline = nil
	raw, err := json.Marshal(loggedOut)
	if err != nil || !strings.Contains(string(raw), `"desiredOnline":null`) {
		t.Fatalf("expected explicit desiredOnline:null, got %s (%v)", raw, err)
	}

	// Active credRef listed in obsoleteCredRefs must fail.
	badObsolete := snap
	badObsolete.ObsoleteCredRefs = []proto.CredRef{testCredRef}
	if err := badObsolete.Validate(); err == nil {
		t.Fatal("active credRef in obsoleteCredRefs must fail")
	}

	// Removed identity retaining credRef must fail.
	badRemoved := snap
	badRemoved.Identities = append([]proto.DeviceIdentityRecord(nil), snap.Identities...)
	badRemoved.Identities[0].State = proto.DeviceIdentityRemoved
	if err := badRemoved.Validate(); err == nil {
		t.Fatal("removed identity retaining credRef must fail")
	}

	// revokeRefresh pendingOp invariants (§1.2): requires both refreshFamilyId and credRef,
	// must be mutually exclusive with active identity credentials, and must link to obsoleteCredRefs.
	badOpNoRF := snap
	badOpNoRF.PendingOps = append([]proto.MembershipPendingOp(nil), snap.PendingOps...)
	badOpNoRF.PendingOps[0].RefreshFamilyID = ""
	if err := badOpNoRF.Validate(); err == nil {
		t.Fatal("revokeRefresh pendingOp without refreshFamilyId must fail")
	}
	badOpNoCred := snap
	badOpNoCred.PendingOps = append([]proto.MembershipPendingOp(nil), snap.PendingOps...)
	badOpNoCred.PendingOps[0].CredRef = ""
	if err := badOpNoCred.Validate(); err == nil {
		t.Fatal("revokeRefresh pendingOp without credRef must fail")
	}
	badOpActiveCred := snap
	badOpActiveCred.PendingOps = append([]proto.MembershipPendingOp(nil), snap.PendingOps...)
	badOpActiveCred.PendingOps[0].CredRef = testCredRef
	if err := badOpActiveCred.Validate(); err == nil {
		t.Fatal("revokeRefresh pendingOp referencing active credRef must fail")
	}
	badOpActiveRF := snap
	badOpActiveRF.PendingOps = append([]proto.MembershipPendingOp(nil), snap.PendingOps...)
	badOpActiveRF.PendingOps[0].RefreshFamilyID = testRefreshFamID
	if err := badOpActiveRF.Validate(); err == nil {
		t.Fatal("revokeRefresh pendingOp referencing active refreshFamilyId must fail")
	}
	badOpMissingObs := snap
	badOpMissingObs.ObsoleteCredRefs = []proto.CredRef{}
	if err := badOpMissingObs.Validate(); err == nil {
		t.Fatal("revokeRefresh pendingOp whose credRef is absent from obsoleteCredRefs must fail")
	}
	// Conflicting revokeRefresh ops reusing the same credRef or refreshFamilyId must fail.
	conflictRF := snap
	op2 := snap.PendingOps[0]
	op2.OperationID = proto.OperationID("op-88888888-aaaa-4bbb-8ccc-dddddddddddd")
	op2.RefreshFamilyID = proto.RefreshFamilyID("rf-22222222-1111-4222-8333-444444444444")
	conflictRF.PendingOps = []proto.MembershipPendingOp{snap.PendingOps[0], op2}
	if err := conflictRF.Validate(); err == nil {
		t.Fatal("conflicting revokeRefresh ops sharing credRef with different refreshFamilyId must fail")
	}
	conflictPrincipal := snap
	op3 := snap.PendingOps[0]
	op3.OperationID = proto.OperationID("op-77777777-aaaa-4bbb-8ccc-dddddddddddd")
	op3.Principal = proto.MeshPrincipal{ServerFingerprint: testServerFP, UserID: "usr-other"}
	conflictPrincipal.PendingOps = []proto.MembershipPendingOp{snap.PendingOps[0], op3}
	if err := conflictPrincipal.Validate(); err == nil {
		t.Fatal("conflicting revokeRefresh ops sharing credRef with different principal must fail")
	}

	// Duplicate active identity for the same MeshPrincipal must fail.
	dupPrincipal := snap
	secondActive := snap.Identities[0]
	secondActive.NodeID = proto.NodeID("nd-11223344556677889900aabbccddeeff")
	secondActive.CredRef = proto.CredRef("cred-b1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d")
	dupPrincipal.Identities = []proto.DeviceIdentityRecord{snap.Identities[0], secondActive}
	if err := dupPrincipal.Validate(); err == nil {
		t.Fatal("two active identities for same principal must fail")
	}

	// Wrong schema version must fail.
	badSchema := snap
	badSchema.SchemaVersion = 2
	if err := badSchema.Validate(); err == nil {
		t.Fatal("schemaVersion=2 must fail")
	}
}

func TestACCDeviceAndRecoveryProofs(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 12, 26, 10, 0, 0, 0, time.UTC)

	// DevicePossessionProof (±2 minute window).
	dp, err := proto.SignDevicePossessionProof(proto.DevicePossessionProof{
		ServerFingerprint:        testServerFP,
		UserID:                   "usr-01j9k8m7n6p5q4r3s2t1v0w9x8",
		NodeID:                   testHostNodeID,
		CandidateOnlineSessionID: testHostOnlineID,
		OperationID:              testOpID,
		SignedAtUnix:             now.Unix(),
	}, priv)
	if err != nil {
		t.Fatalf("sign device proof: %v", err)
	}
	if err := proto.VerifyDevicePossessionProof(dp, pub, testServerFP, "usr-01j9k8m7n6p5q4r3s2t1v0w9x8", now.Add(2*time.Minute)); err != nil {
		t.Fatalf("verify at +120s failed: %v", err)
	}
	if err := proto.VerifyDevicePossessionProof(dp, pub, testServerFP, "usr-01j9k8m7n6p5q4r3s2t1v0w9x8", now.Add(121*time.Second)); err == nil {
		t.Fatal("expected +121s proof to fail skew check")
	}
	if err := proto.VerifyDevicePossessionProof(dp, pub, testServerFP, "usr-other", now); err == nil {
		t.Fatal("expected wrong userId to fail")
	}

	// RecoveryDeviceProof signing normalizedLowercaseUsername.
	rp, err := proto.SignRecoveryDeviceProof(proto.RecoveryDeviceProof{
		ServerFingerprint:           testServerFP,
		NormalizedLowercaseUsername: "  Alice@Example.COM ",
		NodeID:                      testHostNodeID,
		CandidateOnlineSessionID:    testHostOnlineID,
		OperationID:                 testOpID,
		SignedAtUnix:                now.Unix(),
	}, priv)
	if err != nil {
		t.Fatalf("sign recovery proof: %v", err)
	}
	if rp.NormalizedLowercaseUsername != "alice@example.com" {
		t.Fatalf("username not normalized: %q", rp.NormalizedLowercaseUsername)
	}
	if err := proto.VerifyRecoveryDeviceProof(rp, pub, testServerFP, "ALICE@Example.com", now.Add(-2*time.Minute)); err != nil {
		t.Fatalf("verify recovery proof failed: %v", err)
	}
	if err := proto.VerifyRecoveryDeviceProof(rp, pub, testServerFP, "bob@example.com", now); err == nil {
		t.Fatal("wrong username must fail recovery proof")
	}
	if err := proto.VerifyRecoveryDeviceProof(rp, pub, testServerFP, "alice@example.com", now.Add(121*time.Second)); err == nil {
		t.Fatal("expired recovery proof must fail")
	}
	otherPub, _, _ := ed25519.GenerateKey(rand.Reader)
	if err := proto.VerifyRecoveryDeviceProof(rp, otherPub, testServerFP, "alice@example.com", now); err == nil {
		t.Fatal("wrong public key must fail recovery proof")
	}
}

func TestACCRemovalPlanVersionAndConfirm(t *testing.T) {
	baseIn := proto.RemovalPlanVersionInput{
		DeviceState:              proto.DeviceIdentityRegistered,
		InvalidatedShareIDs:      []proto.ShareID{testShareID},
		ActiveRecipientIDs:       []string{"usr-b", "usr-a"},
		KnownActiveAccessIDs:     []proto.AccessID{testAccessID},
		AffectedActiveSessionIDs: []string{"mpty-ep7-b", "mpty-ep7-a"},
		UnknownRealtimeFlag:      false,
	}
	v1, err := proto.ComputeRemovalPlanVersion(baseIn)
	if err != nil || !v1.Valid() {
		t.Fatalf("ComputeRemovalPlanVersion = (%q, %v)", v1, err)
	}

	// Reordered + duplicated inputs must produce identical deterministic planVersion.
	reordered := baseIn
	reordered.ActiveRecipientIDs = []string{"usr-a", "usr-b", "usr-a"}
	reordered.AffectedActiveSessionIDs = []string{"mpty-ep7-a", "mpty-ep7-b"}
	vSame, err := proto.ComputeRemovalPlanVersion(reordered)
	if err != nil || vSame != v1 {
		t.Fatalf("deterministic sort failed: %q vs %q (%v)", vSame, v1, err)
	}

	// Adding a session under the SAME AccessID MUST advance planVersion (§2.8 #5).
	addedSession := baseIn
	addedSession.AffectedActiveSessionIDs = []string{"mpty-ep7-a", "mpty-ep7-b", "mpty-ep7-c"}
	vAddedSession, err := proto.ComputeRemovalPlanVersion(addedSession)
	if err != nil || vAddedSession == v1 {
		t.Fatalf("adding session under same Access must change planVersion: %q", vAddedSession)
	}

	// Flipping unknownRealtimeFlag MUST advance planVersion.
	offline := baseIn
	offline.UnknownRealtimeFlag = true
	vOffline, err := proto.ComputeRemovalPlanVersion(offline)
	if err != nil || vOffline == v1 {
		t.Fatalf("unknownRealtimeFlag change must advance planVersion")
	}

	plan := proto.RemovalPlan{
		PlanVersion:            string(vOffline),
		NodeID:                 testHostNodeID,
		PublicKeyFingerprint:   testPubKeyFP,
		InvalidatedShares:      []proto.ShareID{testShareID},
		ActiveRecipientCount:   2,
		ActiveAccessCount:      1,
		AffectedActiveSessions: []string{"mpty-ep7-a", "mpty-ep7-b"},
		RetainedLocalWorkNote:  "本机终端与直连 SSH 将保留在 Mac 本机",
		UnknownRealtimeFlag:    true,
	}
	if err := proto.ValidateRemovalConfirm(proto.RemovalConfirmRequest{PlanVersion: string(v1), AcknowledgeUnknownRealtime: true}, plan); !errors.Is(err, proto.ErrRemovalImpactChanged) {
		t.Fatalf("stale planVersion err = %v, want ErrRemovalImpactChanged", err)
	}
	if err := proto.ValidateRemovalConfirm(proto.RemovalConfirmRequest{PlanVersion: string(vOffline), AcknowledgeUnknownRealtime: false}, plan); !errors.Is(err, proto.ErrUnknownRealtimeUnacknowledged) {
		t.Fatalf("unacknowledged unknownRealtime err = %v, want ErrUnknownRealtimeUnacknowledged", err)
	}
	if err := proto.ValidateRemovalConfirm(proto.RemovalConfirmRequest{PlanVersion: string(vOffline), AcknowledgeUnknownRealtime: true}, plan); err != nil {
		t.Fatalf("valid confirm failed: %v", err)
	}
}

func TestACCCoordinatorHelloAndUpgradeTargets(t *testing.T) {
	hello := proto.CoordinatorHello{
		CoordinatorProtocolVersion: "2.0",
		MinClientProtocolVersion:   "2.0",
		Capabilities:               []string{"acc.authSnapshot", "acc.recoveryProof"},
		ServerPublicKeyFingerprint: testServerFP,
	}
	if err := hello.Validate(); err != nil {
		t.Fatalf("valid CoordinatorHello failed: %v", err)
	}
	for _, target := range []proto.UpgradeTarget{
		proto.UpgradeTargetApp, proto.UpgradeTargetLocalNetd,
		proto.UpgradeTargetPeerNetd, proto.UpgradeTargetServer,
	} {
		var decoded proto.UpgradeTarget
		if err := json.Unmarshal([]byte(`"`+string(target)+`"`), &decoded); err != nil || decoded != target {
			t.Fatalf("UpgradeTarget %q decode failed: %v", target, err)
		}
	}
	var badTarget proto.UpgradeTarget
	if err := json.Unmarshal([]byte(`"relay"`), &badTarget); err == nil {
		t.Fatal("unknown UpgradeTarget must fail")
	}
	okErr := proto.CoordinatorErrorResponse{
		Code:    proto.CoordErrUpgradeRequired,
		Message: "please update client",
		Upgrade: &proto.Upgrade{Target: "app", RequiredVersion: "2.0"},
	}
	if err := okErr.Validate(); err != nil {
		t.Fatalf("valid CoordinatorErrorResponse failed: %v", err)
	}
	// Coordinator upgradeRequired only allows target="app" (§3.1); server/localNetd/peerNetd/unknown must fail.
	if err := (proto.CoordinatorErrorResponse{Code: proto.CoordErrUpgradeRequired, Message: "update"}).Validate(); err == nil {
		t.Fatal("upgradeRequired without upgrade payload must fail")
	}
	for _, wrongTarget := range []string{"server", "localNetd", "peerNetd", "relay"} {
		if err := (proto.CoordinatorErrorResponse{
			Code: proto.CoordErrUpgradeRequired, Message: "update",
			Upgrade: &proto.Upgrade{Target: wrongTarget, RequiredVersion: "2.0"},
		}).Validate(); err == nil {
			t.Errorf("CoordinatorErrorResponse upgradeRequired must reject target %q", wrongTarget)
		}
	}
	// Non-upgradeRequired carrying upgrade payload must fail.
	if err := (proto.CoordinatorErrorResponse{
		Code: proto.CoordErrTwoFactorRequired, Message: "2fa",
		Upgrade: &proto.Upgrade{Target: "app", RequiredVersion: "2.0"},
	}).Validate(); err == nil {
		t.Fatal("twoFactorRequired carrying upgrade payload must fail")
	}
	// Unknown, Peer-only, and wrong-direction upgradeTarget JSON must fail CoordinatorErrorResponse decode.
	for _, badRaw := range []string{
		`{"code":"accessLimitReached","message":"peer-only"}`,
		`{"code":"resumeUnavailable","message":"peer-only"}`,
		`{"code":"offline","message":"not-coord"}`,
		`{"code":"resourceScopeMismatch","message":"peer-only"}`,
		`{"code":"unknownCode","message":"bogus"}`,
		`{"code":"upgradeRequired","message":"missing upgrade"}`,
		`{"code":"upgradeRequired","message":"wrong target","upgrade":{"target":"server","requiredVersion":"2.0"}}`,
		`{"code":"upgradeRequired","message":"wrong target","upgrade":{"target":"peerNetd","requiredVersion":"2.0"}}`,
		`{"code":"upgradeRequired","message":"wrong target","upgrade":{"target":"localNetd","requiredVersion":"2.0"}}`,
	} {
		if err := json.Unmarshal([]byte(badRaw), new(proto.CoordinatorErrorResponse)); err == nil {
			t.Errorf("expected CoordinatorErrorResponse decode failure for %s", badRaw)
		}
	}
}
