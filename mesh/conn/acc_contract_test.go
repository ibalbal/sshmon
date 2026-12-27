package conn_test

import (
	"crypto/ed25519"
	"encoding/json"
	"path/filepath"
	"reflect"
	"slices"
	"sort"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

type accErrorMatrixRow struct {
	Code       conn.ErrorCode `json:"code"`
	Retryable  bool           `json:"retryable"`
	HTTPStatus int            `json:"httpStatus"`
	Channels   []string       `json:"channels"`
}

func accGoldenTypes() map[string]func() any {
	return map[string]func() any{
		"membership-store-snapshot.json":                 airttyJSONType[proto.MembershipStoreSnapshot],
		"access-request.request.json":                    airttyJSONType[proto.AccessRequest],
		"access-request.wait.json":                       airttyJSONType[proto.AccessRequest],
		"access-request.cancel.json":                     airttyJSONType[proto.AccessRequest],
		"access-response.pending.json":                   airttyJSONType[proto.AccessResponse],
		"access-response.allowed.json":                   airttyJSONType[proto.AccessResponse],
		"access-response.denied.json":                    airttyJSONType[proto.AccessResponse],
		"stream-open.peer-pty.observe.request.json":      airttyJSONType[proto.StreamOpenRequest],
		"stream-open.peer-pty.create.request.json":       airttyJSONType[proto.StreamOpenRequest],
		"stream-open.peer-pty.observe.response.json":     airttyJSONType[proto.StreamOpenResponse],
		"stream-open.access-limit-reached.response.json": airttyJSONType[proto.StreamOpenResponse],
		"auth-snapshot.json":                             airttyJSONType[proto.AuthSnapshot],
		"removal-plan.json":                              airttyJSONType[proto.RemovalPlan],
		"removal-confirm.request.json":                   airttyJSONType[proto.RemovalConfirmRequest],
		"recovery-device-proof.json":                     airttyJSONType[proto.RecoveryDeviceProof],
		"remote-terminal-options.json":                   airttyJSONType[proto.RemoteTerminalOptions],
		"egress-decision.json":                           airttyJSONType[proto.DialEgressDecision],
		"conn-scope-key.local.json":                      airttyJSONType[proto.ConnScopeKey],
		"conn-scope-key.mesh.json":                       airttyJSONType[proto.ConnScopeKey],
		"approval-delivery.json":                         airttyJSONType[proto.ApprovalDelivery],
		"coordinator-hello.response.json":                airttyJSONType[proto.CoordinatorHello],
		"coordinator-error.upgrade-required.json":        airttyJSONType[proto.CoordinatorErrorResponse],
		"coordinator-error.two-factor-required.json":     airttyJSONType[proto.CoordinatorErrorResponse],
		"error-codes.matrix.json":                        airttyJSONType[[]accErrorMatrixRow],
		"error.authorizationUnavailable.json":            airttyJSONType[conn.APIError],
		"error.totpRequired.json":                        airttyJSONType[conn.APIError],
		"error.devicePendingApproval.json":               airttyJSONType[conn.APIError],
	}
}

func TestACCContractGoldens(t *testing.T) {
	types := accGoldenTypes()
	airttyMustf(t, len(types) == 27, "expected 27 ACC golden decoders, got %d", len(types))
	files, err := filepath.Glob("testdata/contract/acc/*.json")
	airttyMustf(t, err == nil, "glob acc goldens: %v", err)
	for _, path := range files {
		name := filepath.Base(path)
		airttyMustf(t, types[name] != nil, "ACC golden has no typed decoder: %s", name)
	}
	airttyMustf(t, len(files) == len(types), "ACC golden count mismatch: %d files vs %d decoders", len(files), len(types))

	names := make([]string, 0, len(types))
	for name := range types {
		names = append(names, name)
	}
	sort.Strings(names)

	for _, name := range names {
		makeType := types[name]
		t.Run(name, func(t *testing.T) {
			raw := airttyReadGolden(t, "acc/"+name)
			value := makeType()
			airttyMustf(t, airttyDecodeStrict(raw, value) == nil, "strict decode %s failed", name)
			original := airttySemanticJSON(t, raw)
			encoded, err := json.Marshal(value)
			airttyMustf(t, err == nil, "marshal %s failed: %v", name, err)
			airttyMustf(t, reflect.DeepEqual(original, airttySemanticJSON(t, encoded)),
				"round trip changed semantics:\noriginal: %s\nencoded: %s", raw, encoded)

			var mutated any = map[string]any{"airttyUnknownField": true}
			switch v := original.(type) {
			case map[string]any:
				v["airttyUnknownField"] = true
				mutated = v
			case []any:
				airttyMustf(t, len(v) > 0, "array fixture %s must not be empty", name)
				elem, ok := v[0].(map[string]any)
				airttyMustf(t, ok, "expected object array element in %s", name)
				elem["airttyUnknownField"] = true
				mutated = v
			}
			mutatedBytes, err := json.Marshal(mutated)
			airttyMustf(t, err == nil, "marshal mutated %s: %v", name, err)
			airttyExpectUnknownField(t, mutatedBytes, makeType())
		})
	}
}

func TestACCCrossAccountAuthorizationChainGolden(t *testing.T) {
	membership := airttyDecodeGolden[proto.MembershipStoreSnapshot](t, "acc/membership-store-snapshot.json")
	authSnap := airttyDecodeGolden[proto.AuthSnapshot](t, "acc/auth-snapshot.json")
	accessReq := airttyDecodeGolden[proto.AccessRequest](t, "acc/access-request.request.json")
	accessWait := airttyDecodeGolden[proto.AccessRequest](t, "acc/access-request.wait.json")
	accessCancel := airttyDecodeGolden[proto.AccessRequest](t, "acc/access-request.cancel.json")
	accessPending := airttyDecodeGolden[proto.AccessResponse](t, "acc/access-response.pending.json")
	accessAllowed := airttyDecodeGolden[proto.AccessResponse](t, "acc/access-response.allowed.json")
	accessDenied := airttyDecodeGolden[proto.AccessResponse](t, "acc/access-response.denied.json")
	openObserve, err := proto.DecodeACCStreamOpenRequest(airttyReadGolden(t, "acc/stream-open.peer-pty.observe.request.json"))
	airttyMustf(t, err == nil, "DecodeACCStreamOpenRequest(observe): %v", err)
	openCreate, err := proto.DecodeACCStreamOpenRequest(airttyReadGolden(t, "acc/stream-open.peer-pty.create.request.json"))
	airttyMustf(t, err == nil, "DecodeACCStreamOpenRequest(create): %v", err)
	openObserveResp := airttyDecodeGolden[proto.StreamOpenResponse](t, "acc/stream-open.peer-pty.observe.response.json")

	airttyMustf(t, membership.Validate() == nil, "membership-store-snapshot invalid: %v", membership.Validate())
	airttyMustf(t, accessReq.Validate() == nil, "access-request.request invalid: %v", accessReq.Validate())
	airttyMustf(t, accessWait.Validate() == nil && accessCancel.Validate() == nil, "wait/cancel invalid")
	airttyMustf(t, accessPending.Validate() == nil && !accessPending.Status.IsTerminal(), "pending invalid")
	airttyMustf(t, accessAllowed.Validate() == nil && accessAllowed.Status.IsTerminal(), "allowed invalid")
	airttyMustf(t, accessDenied.Validate() == nil && accessDenied.Status.IsTerminal(), "denied invalid")
	airttyMustf(t, openCreate.AttachMode == proto.PTYAttachCreate && openCreate.SessionID == "", "create golden invalid")

	// End-to-end self-consistency across the cross-account authorization chain (§3.4, §4.1, §6.2 #26).
	airttyMustf(t, len(membership.Identities) == 1 && len(authSnap.Peers) == 2 && len(authSnap.Grants) == 1, "unexpected chain lengths")
	hostID := membership.Identities[0]
	guestPeer := authSnap.Peers[0]
	ownPeer := authSnap.Peers[1]
	grant := authSnap.Grants[0]

	hostViewer := proto.AuthSnapshotViewer{Principal: hostID.Principal, PrivacyMode: proto.PrivacyModeStandard}
	airttyMustf(t, authSnap.ValidateForViewer(hostViewer) == nil, "auth-snapshot viewer check failed: %v", authSnap.ValidateForViewer(hostViewer))
	airttyMustf(t, guestPeer.Approved && guestPeer.Online && guestPeer.Principal != hostID.Principal,
		"guest peer must be approved, online, and cross-account")
	airttyMustf(t, ownPeer.Approved && ownPeer.Online && ownPeer.Principal == hostID.Principal && len(ownPeer.RouteEndpoints) == 1,
		"own-device control entry must be approved, online, same-account, and retain direct routeEndpoints")
	airttyMustf(t, guestPeer.Principal == grant.GranteePrincipal && len(guestPeer.RouteEndpoints) == 0 && grant.CrossAccountRelayOnly,
		"cross-account guest peer must obey D17 relay-only empty routeEndpoints")
	airttyMustf(t, grant.Resource.HostLocalHostID == membership.LocalHostID && grant.Resource.HostNodeID == hostID.NodeID,
		"grant host binding mismatch")

	wantCaps := []proto.CapabilityID{proto.CapTerminalObserve}
	airttyMustf(t, slices.Equal(grant.Capabilities, wantCaps) &&
		slices.Equal(accessReq.Capabilities, wantCaps) &&
		slices.Equal(accessAllowed.GrantedCapabilities, wantCaps),
		"capability alignment mismatch across grant/request/allowed")
	airttyMustf(t, accessReq.PeerOnlineSessionID == guestPeer.OnlineSessionID &&
		accessReq.Subject.Kind == proto.AccessSubjectShareGrant && accessReq.Subject.GrantID == grant.GrantID &&
		accessReq.Resource.Kind == proto.AccessResourceTerminalSession &&
		accessReq.Resource.SessionID == grant.Resource.HostSessionID &&
		accessReq.Resource.ExpectedShellGeneration == grant.Resource.ShellGeneration, "accessReq chain mismatch")
	airttyMustf(t, accessPending.RequestID == accessReq.RequestID && accessAllowed.RequestID == accessReq.RequestID &&
		accessWait.RequestID == accessReq.RequestID && accessCancel.RequestID == accessReq.RequestID, "requestId chain mismatch")
	airttyMustf(t, accessAllowed.HostOnlineSessionID == authSnap.OnlineSessionID &&
		accessAllowed.LeaseExpiresAt.Equal(authSnap.LeaseExpiresAt) &&
		accessAllowed.GrantExpiresAt != nil && accessAllowed.GrantExpiresAt.Equal(grant.GrantExpiresAt) &&
		accessAllowed.VisibleFromOffset != nil && *accessAllowed.VisibleFromOffset == 18432, "allowed chain mismatch")
	airttyMustf(t, openObserve.AttachMode == proto.PTYAttachObserve &&
		openObserve.AccessID == accessAllowed.AccessID &&
		openObserve.HostOnlineSessionID == accessAllowed.HostOnlineSessionID &&
		openObserve.SessionID == grant.Resource.HostSessionID &&
		openObserve.ExpectedShellGeneration == grant.Resource.ShellGeneration &&
		openObserve.ResumeOffset == *accessAllowed.VisibleFromOffset, "stream-open observe chain mismatch")
	airttyMustf(t, openObserveResp.OK && openObserveResp.Role == proto.PTYRoleObserver &&
		openObserveResp.HostOnlineSessionID == authSnap.OnlineSessionID &&
		openObserveResp.VisibleFromOffset != nil && *openObserveResp.VisibleFromOffset == *accessAllowed.VisibleFromOffset &&
		openObserveResp.ShellGeneration == grant.Resource.ShellGeneration &&
		openObserveResp.RouteKind == proto.RouteMeshRelay && openObserveResp.AccessScope == proto.PTYAccessScopeGuest,
		"stream-open observe response chain mismatch: %+v", openObserveResp)

	// Negative chain-break checks: forged crossAccountRelayOnly=false + leaked endpoint or viewer relayOnly must fail.
	broken := authSnap
	broken.Grants = append([]proto.AuthSnapshotGrant(nil), authSnap.Grants...)
	broken.Grants[0].CrossAccountRelayOnly = false
	broken.Peers = append([]proto.AuthSnapshotPeer(nil), authSnap.Peers...)
	broken.Peers[0].RouteEndpoints = []string{"198.51.100.10:41820"}
	airttyMustf(t, broken.ValidateForViewer(hostViewer) != nil, "forged crossAccountRelayOnly=false + leaked endpoint must fail")
	airttyMustf(t, authSnap.ValidateForViewer(proto.AuthSnapshotViewer{
		Principal: hostID.Principal, PrivacyMode: proto.PrivacyModeRelayOnly,
	}) != nil, "viewer relayOnly must reject non-empty own-device routeEndpoints")
}

func TestACCProofsRemovalAndDomainGoldens(t *testing.T) {
	var seed [32]byte
	for i := range seed {
		seed[i] = byte(i + 1)
	}
	pub := ed25519.NewKeyFromSeed(seed[:]).Public().(ed25519.PublicKey)
	proof := airttyDecodeGolden[proto.RecoveryDeviceProof](t, "acc/recovery-device-proof.json")
	signedAt := time.Unix(proof.SignedAtUnix, 0).UTC()
	airttyMustf(t, proto.VerifyRecoveryDeviceProof(proof, pub, proof.ServerFingerprint, "  ALICE@Example.COM ", signedAt) == nil,
		"golden RecoveryDeviceProof must verify")
	airttyMustf(t, proto.VerifyRecoveryDeviceProof(proof, pub, proof.ServerFingerprint, "other@example.com", signedAt) != nil,
		"wrong username must fail golden RecoveryDeviceProof")
	airttyMustf(t, proto.VerifyRecoveryDeviceProof(proof, pub, proof.ServerFingerprint, "alice@example.com", signedAt.Add(121*time.Second)) != nil,
		"expired timestamp must fail golden RecoveryDeviceProof")

	plan := airttyDecodeGolden[proto.RemovalPlan](t, "acc/removal-plan.json")
	confirm := airttyDecodeGolden[proto.RemovalConfirmRequest](t, "acc/removal-confirm.request.json")
	recomputed, err := proto.ComputeRemovalPlanVersion(proto.RemovalPlanVersionInput{
		DeviceState:              proto.DeviceIdentityRegistered,
		InvalidatedShareIDs:      plan.InvalidatedShares,
		ActiveRecipientIDs:       []string{"usr-01j9guest00000000000000000000"},
		KnownActiveAccessIDs:     []proto.AccessID{"ax-3e8a00112233445566778899aabbccdd"},
		AffectedActiveSessionIDs: plan.AffectedActiveSessions,
		UnknownRealtimeFlag:      plan.UnknownRealtimeFlag,
	})
	airttyMustf(t, err == nil && string(recomputed) == plan.PlanVersion,
		"removal-plan.json planVersion %q != recomputed %q (%v)", plan.PlanVersion, recomputed, err)
	airttyMustf(t, proto.ValidateRemovalConfirm(confirm, plan) == nil, "removal confirm golden failed")

	airttyMustf(t, airttyDecodeGolden[proto.RemoteTerminalOptions](t, "acc/remote-terminal-options.json").Validate() == nil, "remote-terminal-options invalid")
	egress := airttyDecodeGolden[proto.DialEgressDecision](t, "acc/egress-decision.json")
	airttyMustf(t, egress.ValidateForPurpose(proto.EgressDirectSSH) == nil && !egress.AllowPublicDNSFallback && !egress.AllowPublicSTUN && egress.AllowCoordinatorSTUN,
		"egress-decision invalid")
	localKey := airttyDecodeGolden[proto.ConnScopeKey](t, "acc/conn-scope-key.local.json")
	meshKey := airttyDecodeGolden[proto.ConnScopeKey](t, "acc/conn-scope-key.mesh.json")
	airttyMustf(t, localKey.Validate() == nil && meshKey.Validate() == nil && localKey != meshKey, "conn-scope-key goldens invalid")
	dlv := airttyDecodeGolden[proto.ApprovalDelivery](t, "acc/approval-delivery.json")
	airttyMustf(t, dlv.Validate() == nil && dlv.AllowsDecisionScope(proto.ApprovalScopeOnce) && !dlv.AllowsDecisionScope(proto.ApprovalScopeWorkspace), "approval-delivery invalid")
	airttyMustf(t, airttyDecodeGolden[proto.CoordinatorHello](t, "acc/coordinator-hello.response.json").Validate() == nil, "coordinator-hello invalid")
}

func TestACCErrorCodesExhaustiveAndRetryable(t *testing.T) {
	rows := airttyDecodeGolden[[]accErrorMatrixRow](t, "acc/error-codes.matrix.json")
	specs := proto.ACCErrorSpecs()
	airttyMustf(t, len(rows) == 19 && len(specs) == 19, "expected 19 ACC error codes, got rows=%d specs=%d", len(rows), len(specs))

	specByCode := make(map[string]proto.ACCErrorSpec, len(specs))
	for _, s := range specs {
		specByCode[s.Code] = s
	}
	seenACC := make(map[conn.ErrorCode]struct{}, len(rows))
	retryableACC := 0
	for _, row := range rows {
		spec, ok := specByCode[string(row.Code)]
		airttyMustf(t, ok, "matrix code %q missing from proto.ACCErrorSpecs", row.Code)
		airttyMustf(t, row.Code.Valid() && row.Code.Retryable() == spec.Retryable && row.Retryable == spec.Retryable,
			"code %q retryable mismatch", row.Code)
		airttyMustf(t, row.HTTPStatus == spec.HTTPStatus, "code %q httpStatus=%d want %d", row.Code, row.HTTPStatus, spec.HTTPStatus)
		airttyMustf(t, slices.Equal(row.Channels, formatErrorChannels(spec.Channels)),
			"code %q channels=%v want %v", row.Code, row.Channels, formatErrorChannels(spec.Channels))
		airttyMustf(t, proto.StreamOpenErrorCode(row.Code).Valid() == spec.Channels.Has(proto.ACCChannelPeer),
			"StreamOpenErrorCode(%q).Valid() must match Peer channel", row.Code)
		airttyMustf(t, proto.CoordinatorErrorCode(row.Code).Valid() == spec.Channels.Has(proto.ACCChannelCoord),
			"CoordinatorErrorCode(%q).Valid() must match Coord channel", row.Code)
		if row.Retryable {
			retryableACC++
			airttyMustf(t, row.Code == conn.ErrCodeAuthorizationUnavailable, "only authorizationUnavailable may be retryable")
		}
		_, dup := seenACC[row.Code]
		airttyMustf(t, !dup, "duplicate ACC code %q in matrix", row.Code)
		seenACC[row.Code] = struct{}{}
	}
	airttyMustf(t, retryableACC == 1, "expected exactly 1 retryable ACC error code, got %d", retryableACC)

	legacyRetryable := map[conn.ErrorCode]bool{
		conn.ErrCodeAuthRequired: false, conn.ErrCodeAuthFailed: false, conn.ErrCodeHostKeyUnknown: false,
		conn.ErrCodeHostKeyChanged: false, conn.ErrCodeHostKeyRevoked: false, conn.ErrCodeCancelled: false,
		conn.ErrCodeTimedOut: true, conn.ErrCodeUnreachable: true, conn.ErrCodeRouteUnavailable: true,
		conn.ErrCodeUpgradeRequired: false, conn.ErrCodePolicyDenied: false, conn.ErrCodeMaxSessions: true,
		conn.ErrCodeOpenSSHRequired: false, conn.ErrCodeOpenSSHUnsupported: false, conn.ErrCodeOutputLimitExceeded: false,
		conn.ErrCodeScriptTooLarge: false, conn.ErrCodeSessionNotFound: false, conn.ErrCodeSessionTerminated: false,
		conn.ErrCodeTrustReadOnly: false, conn.ErrCodeInvalidRequest: false, conn.ErrCodeHelloRequired: true,
		conn.ErrCodeInternal: true,
	}
	for code, wantRetry := range legacyRetryable {
		airttyMustf(t, code.Valid() && code.Retryable() == wantRetry, "legacy code %q drift", code)
	}
	for _, unknown := range []string{"", "pending", "unknownCode", "ACCESS_DENIED", "access_denied"} {
		c := conn.ErrorCode(unknown)
		airttyMustf(t, !c.Valid() && !c.Retryable(), "unknown code %q must be invalid and non-retryable", unknown)
		airttyExpectErr(t, `"`+unknown+`"`, new(conn.ErrorCode))
	}
	for _, nonStr := range []string{`null`, `123`, `true`, `{}`} {
		airttyExpectErr(t, nonStr, new(conn.ErrorCode))
	}

	// Channel-aligned error envelope goldens: Local APIError, Peer StreamOpenResponse, Coord CoordinatorErrorResponse.
	for _, name := range []string{
		"acc/error.authorizationUnavailable.json",
		"acc/error.totpRequired.json",
		"acc/error.devicePendingApproval.json",
	} {
		apiErr := airttyDecodeGolden[conn.APIError](t, name)
		spec := specByCode[string(apiErr.Code)]
		airttyMustf(t, spec.Channels.Has(proto.ACCChannelLocal) && apiErr.Retryable == apiErr.Code.Retryable(),
			"%s channel/retryable mismatch: %+v", name, apiErr)
	}
	peerLimit := airttyDecodeGolden[proto.StreamOpenResponse](t, "acc/stream-open.access-limit-reached.response.json")
	airttyMustf(t, !peerLimit.OK && peerLimit.ErrorCode == proto.StreamOpenAccessLimitReached, "peer limit golden invalid")
	coordUp := airttyDecodeGolden[proto.CoordinatorErrorResponse](t, "acc/coordinator-error.upgrade-required.json")
	airttyMustf(t, coordUp.Code == proto.CoordErrUpgradeRequired && coordUp.Upgrade != nil && coordUp.Upgrade.Target == string(proto.UpgradeTargetApp), "coord upgrade golden invalid")
	coord2FA := airttyDecodeGolden[proto.CoordinatorErrorResponse](t, "acc/coordinator-error.two-factor-required.json")
	airttyMustf(t, coord2FA.Code == proto.CoordErrTwoFactorRequired && coord2FA.Upgrade == nil, "coord 2fa golden invalid")
}

func formatErrorChannels(ch proto.ACCErrorChannel) []string {
	var out []string
	if ch.Has(proto.ACCChannelLocal) {
		out = append(out, "local")
	}
	if ch.Has(proto.ACCChannelPeer) {
		out = append(out, "peer")
	}
	if ch.Has(proto.ACCChannelCoord) {
		out = append(out, "coord")
	}
	return out
}

func TestACCWireTypesContainNoForbiddenSecretFields(t *testing.T) {
	forbidden := map[string]struct{}{
		"password": {}, "privatekeypem": {}, "passphrase": {}, "certificatepem": {},
		"secret": {}, "credentials": {}, "accesstoken": {}, "refreshtoken": {},
	}
	samples := []any{
		proto.MembershipStoreSnapshot{}, proto.AuthSnapshot{}, proto.AccessRequest{}, proto.AccessResponse{},
		proto.RemovalPlan{}, proto.RemovalConfirmRequest{}, proto.RecoveryDeviceProof{}, proto.DevicePossessionProof{},
		proto.RemoteTerminalOptions{}, proto.DialEgressDecision{}, proto.ConnScopeKey{}, proto.ApprovalDelivery{},
		proto.CoordinatorHello{}, proto.CoordinatorErrorResponse{}, proto.PrivacyModeUpdateRequest{}, proto.RelayWakeSignal{},
	}
	for _, sample := range samples {
		visited := make(map[reflect.Type]bool)
		var walk func(rt reflect.Type, path string)
		walk = func(rt reflect.Type, path string) {
			for rt.Kind() == reflect.Pointer || rt.Kind() == reflect.Slice || rt.Kind() == reflect.Array {
				rt = rt.Elem()
			}
			if rt.Kind() != reflect.Struct || visited[rt] {
				return
			}
			visited[rt] = true
			for i := 0; i < rt.NumField(); i++ {
				f := rt.Field(i)
				jsonName := strings.Split(f.Tag.Get("json"), ",")[0]
				if _, bad := forbidden[strings.ToLower(f.Name)]; bad {
					t.Errorf("forbidden secret field %s.%s", path, f.Name)
				}
				if jsonName != "" && jsonName != "-" {
					if _, bad := forbidden[strings.ToLower(jsonName)]; bad {
						t.Errorf("forbidden secret json tag %s.%s (%q)", path, f.Name, jsonName)
					}
				}
				walk(f.Type, path+"."+f.Name)
			}
		}
		rt := reflect.TypeOf(sample)
		walk(rt, rt.String())
	}
}
