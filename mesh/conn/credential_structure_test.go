package conn_test

import (
	"context"
	"encoding/json"
	"errors"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func registerCredentialSplitGoldens(t *testing.T, types map[string]func() any) {
	t.Helper()
	const dir = "p2-09/"
	files, err := filepath.Glob("testdata/contract/" + dir + "*.json")
	if err != nil || len(files) != 25 {
		t.Fatalf("p2-09 goldens %v: %v", files, err)
	}
	types[dir+"error.authRequired.configChanged.json"] = airttyJSONType[conn.APIError]
	types[dir+"error.authRequired.credentialsRequired.json"] = airttyJSONType[conn.APIError]
	types[dir+"error.authRequired.transportUnavailable.json"] = airttyJSONType[conn.APIError]
	types[dir+"error.invalidRequest.credentialRevision.json"] = airttyJSONType[conn.APIError]
	types[dir+"error.invalidRequest.credentialsNotAllowed.json"] = airttyJSONType[conn.APIError]
	types[dir+"events.authResult.json"] = airttyJSONType[conn.AuthResult]
	types[dir+"events.prompt.credential.json"] = airttyJSONType[conn.CredentialPrompt]
	types[dir+"hello.response.providerMissing.json"] = airttyJSONType[proto.ControlHello]
	types[dir+"prompt.externalSign.cert.json"] = airttyJSONType[conn.PromptEvent]
	types[dir+"prompts.credential.available.request.json"] = airttyJSONType[conn.PromptRespondRequest]
	for _, need := range []sshcore.CredentialNeed{sshcore.NeedPrivateKey, sshcore.NeedPassphrase, sshcore.NeedCertificate, sshcore.NeedExternalCertificates} {
		types[dir+"prompts.credential.available."+string(need)+".request.json"] = airttyJSONType[conn.PromptRespondRequest]
	}
	types[dir+"prompts.credential.cancelled.request.json"] = airttyJSONType[conn.PromptRespondRequest]
	types[dir+"prompts.credential.missing.request.json"] = airttyJSONType[conn.PromptRespondRequest]
	types[dir+"prompts.credential.stale.request.json"] = airttyJSONType[conn.PromptRespondRequest]
	types[dir+"prompts.credential.unavailable.request.json"] = airttyJSONType[conn.PromptRespondRequest]
	types[dir+"target.certificateFingerprint.json"] = airttyJSONType[conn.ConnectionTarget]
	types[dir+"target.credentialRevision.json"] = airttyJSONType[conn.ConnectionTarget]
	types[dir+"target.inlineIdentity.json"] = airttyJSONType[conn.ConnectionTarget]
	types[dir+"ticket.credentialRevision.invalid.request.json"] = airttyJSONType[conn.TicketRequest]
	types[dir+"ticket.credentialRevision.missingHop.request.json"] = airttyJSONType[conn.TicketRequest]
	types[dir+"ticket.pty.request.json"] = airttyJSONType[conn.TicketRequest]
	types[dir+"ticket.sftp.request.json"] = airttyJSONType[conn.TicketRequest]
	for _, file := range files {
		if types[dir+filepath.Base(file)] == nil {
			t.Fatalf("unregistered p2-09 golden %s", file)
		}
	}
}

func TestP209CredentialSplitGoldensAndSemantics(t *testing.T) {
	notAllowed := airttyDecodeGolden[conn.APIError](t, "p2-09/error.invalidRequest.credentialsNotAllowed.json")
	if !reflect.DeepEqual(notAllowed, conn.CredentialsNotAllowedError()) {
		t.Fatalf("credentialsNotAllowed golden = %+v, want %+v", notAllowed, conn.CredentialsNotAllowedError())
	}

	inlineTarget := airttyDecodeGolden[conn.ConnectionTarget](t, "p2-09/target.inlineIdentity.json")
	if inlineTarget.InlineIdentity == nil || !inlineTarget.InlineIdentity.HasPrivateKey() || !inlineTarget.InlineIdentity.IsFIDO2() ||
		!inlineTarget.InlineIdentity.HasCertificate || inlineTarget.InlineIdentity.PublicKey == "" {
		t.Fatalf("target.inlineIdentity.json mismatch: %+v", inlineTarget.InlineIdentity)
	}
	if err := inlineTarget.InlineIdentity.Validate(); err != nil {
		t.Fatalf("target.inlineIdentity.json invalid: %v", err)
	}
	extCertPrompt := airttyDecodeGolden[conn.PromptEvent](t, "p2-09/prompt.externalSign.cert.json")
	if extCertPrompt.Kind != sshcore.PromptExternalSign || extCertPrompt.PromptText != "" ||
		extCertPrompt.SignRequest == nil || extCertPrompt.SignRequest.Validate() != nil ||
		!strings.Contains(extCertPrompt.SignRequest.Algorithm, "-cert-v01@openssh.com") {
		t.Fatalf("prompt.externalSign.cert.json mismatch: %+v", extCertPrompt)
	}
	planner := conn.NewPlanner(conn.PlannerConfig{Caps: conn.PlatformCaps{OpenSSH: true}})
	plan, err := planner.Plan(context.Background(), inlineTarget)
	if err != nil || len(plan.Candidates) == 0 || plan.Candidates[0].Engine != proto.EngineOpenSSH || !reflect.DeepEqual(plan.EngineReasons, []conn.EngineReason{conn.EngineReasonFIDO2}) {
		t.Fatalf("FIDO2 inlineIdentity plan = %+v err=%v", plan, err)
	}

}

func TestBuilderRetainsInlineRequirementsWithoutCredentials(t *testing.T) {
	inline := &conn.InlineIdentity{
		Kind: conn.InlineIdentityPrivateKey, PublicKey: "public-key", HasCertificate: true, CertificateFingerprint: "SHA256:example",
	}
	target := conn.ConnectionTarget{
		CredentialRevision: "target-revision", InlineIdentity: inline,
		JumpChain: []conn.ConnectionHop{{ID: "hop", CredentialRevision: "hop-revision", InlineIdentity: inline}},
	}
	req := conn.BuildConnectionRequest(conn.RoutePlan{Target: target}, conn.RouteStep{})
	if !req.RequireInlinePrivateKey || !req.RequireInlineCertificate || req.ExpectedPublicKey != inline.PublicKey || req.ExpectedCertificateFingerprint != inline.CertificateFingerprint || req.CredentialRevision != target.CredentialRevision || len(req.JumpChain) != 1 {
		t.Fatal("target lost credential requirements")
	}
	hop := req.JumpChain[0]
	if !hop.RequireInlinePrivateKey || !hop.RequireInlineCertificate || hop.ExpectedPublicKey != inline.PublicKey || hop.ExpectedCertificateFingerprint != inline.CertificateFingerprint || hop.CredentialRevision != target.JumpChain[0].CredentialRevision {
		t.Fatal("hop lost credential requirements")
	}
}

func TestWireTypesContainNoForbiddenCredentialFields(t *testing.T) {
	forbidden := map[string]struct{}{
		"password":                {},
		"privatekeypem":           {},
		"passphrase":              {},
		"certificatepem":          {},
		"certificate":             {},
		"externalkeycertificates": {},
		"credentials":             {},
		"secret":                  {},
	}

	// All wire types that can be returned, emitted as events, held in plans/status, or sent without credentials.
	returnableAndPlanTypes := []any{
		conn.ConnectionTarget{},
		conn.ConnectionHop{},
		conn.ExternalKey{},
		conn.InlineIdentity{},
		conn.RoutePlan{},
		conn.EngineOptionsRequest{},
		conn.EngineOptions{},
		conn.TicketResponse{},
		conn.TicketRequest{},
		conn.TestRequest{},
		conn.DeployKeyRequest{},
		conn.ForwardsSyncRequest{},
		conn.CredentialPrompt{},
		conn.AuthResult{},
		conn.StreamParameters{},
		conn.PromptEvent{},
		conn.PromptClosedEvent{},
		conn.RouteEvent{},
		conn.StateEvent{},
		conn.DaemonStatusEvent{},
		conn.SnapshotBoundary{},
		conn.TrustEntry{},
		conn.TrustAcceptRequest{},
		conn.TrustResetRequest{},
		conn.EnvironmentRequest{},
		conn.Preferences{},
		conn.ForwardsStatusQuery{},
		conn.ForwardsStatusResponse{},
		conn.ForwardsSyncResponse{},
		conn.SessionCloseResponse{},
		conn.EvictResponse{},
		conn.TestResponse{},
		conn.KeygenRequest{},
		conn.DeployKeyResponse{},
		conn.CWDRequest{},
		conn.CWDResponse{},
		conn.AgentsResponse{},
		conn.APIError{},
		conn.ReconnectPolicy{},
		conn.PTYSessionInfo{},
		conn.PTYSessionList{},
		conn.PTYSessionRename{},
		conn.PTYSessionRemoved{},
		conn.PTYSessionControlMessage{},
		conn.PTYRouteControlMessage{},
		conn.PTYErrorControlMessage{},
		conn.PTYReplayBoundaryControlMessage{},
		conn.PTYOutputGenerationControlMessage{},
		conn.PTYAckShellGenerationControlMessage{},
		conn.PTYCloseRequestPayload{},
		conn.PTYCloseDeniedControlMessage{},
		conn.MonitorRouteMessage{},
		conn.MonitorErrorMessage{},
		conn.ExecExitPayload{},
		proto.ControlHello{},
		proto.ProtocolHandshake{},
		proto.RouteInfo{},
		proto.RouteStep{},
		proto.PTYControlPayload{},
		proto.StreamOpenRequest{},
		proto.StreamOpenResponse{},
		sshcore.PortForwardStatus{},
	}

	for _, sample := range returnableAndPlanTypes {
		typ := reflect.TypeOf(sample)
		visited := make(map[reflect.Type]bool)
		var walk func(rt reflect.Type, path string)
		walk = func(rt reflect.Type, path string) {
			for rt.Kind() == reflect.Pointer || rt.Kind() == reflect.Slice || rt.Kind() == reflect.Array {
				rt = rt.Elem()
			}
			if rt.Kind() == reflect.Map {
				walk(rt.Key(), path+".<key>")
				walk(rt.Elem(), path+".<val>")
				return
			}
			if rt.Kind() != reflect.Struct {
				return
			}
			if visited[rt] {
				return
			}
			visited[rt] = true
			for i := 0; i < rt.NumField(); i++ {
				f := rt.Field(i)
				jsonName := strings.Split(f.Tag.Get("json"), ",")[0]
				goName := strings.ToLower(f.Name)
				if _, bad := forbidden[goName]; bad {
					t.Errorf("forbidden Go field name %s.%s (%s)", path, f.Name, rt.String())
				}
				if jsonName != "" && jsonName != "-" {
					if _, bad := forbidden[strings.ToLower(jsonName)]; bad {
						t.Errorf("forbidden JSON field name %s.%s (json:%q in %s)", path, f.Name, jsonName, rt.String())
					}
				}
				walk(f.Type, path+"."+f.Name)
			}
		}
		walk(typ, typ.String())
	}

	// Verify the only allowed exceptions in conn:
	// 1) EndpointCredentials must never be serialized.
	if _, err := json.Marshal(conn.EndpointCredentials{}); !errors.Is(err, conn.ErrCredentialsNotSerializable) {
		t.Fatalf("EndpointCredentials must not be marshaled: %v", err)
	}
}
