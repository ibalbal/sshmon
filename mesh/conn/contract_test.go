package conn_test

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// airttyNoBody is used solely as *airttyNoBody for JSON null no-body fixtures.
type airttyNoBody struct{}

// Compile-time checks for P1-00 §7 interface signatures and capability types.
var (
	_ func(conn.TrustStore, string, int, ssh.PublicKey) (conn.TrustResult, error)                 = conn.TrustStore.Check
	_ func(conn.TrustStore, string, int, ssh.PublicKey, bool) error                               = conn.TrustStore.Accept
	_ func(conn.SSHConfigResolver, context.Context, string, string) (conn.SSHConfigResult, error) = conn.SSHConfigResolver.Resolve
	_                                                                                             = conn.PlatformCaps{OpenSSH: true}
)

func airttyJSONType[T any]() any { return new(T) }

func airttyRouteKinds() []proto.RouteKind {
	return []proto.RouteKind{
		proto.RouteLocal, proto.RouteDirect, proto.RouteLAN,
		proto.RouteMeshDirect, proto.RouteMeshRelay, proto.RouteJump,
	}
}

func airttyGoldenTypes() map[string]func() any {
	types := map[string]func() any{
		"plan.request.json":                    airttyJSONType[conn.ConnectionTarget],
		"plan.response.json":                   airttyJSONType[conn.RoutePlan],
		"ticket.pty.request.json":              airttyJSONType[conn.TicketRequest],
		"ticket.exec.request.json":             airttyJSONType[conn.TicketRequest],
		"ticket.monitor.request.json":          airttyJSONType[conn.TicketRequest],
		"ticket.sftp.request.json":             airttyJSONType[conn.TicketRequest],
		"ticket.response.json":                 airttyJSONType[conn.TicketResponse],
		"stream.request.json":                  airttyJSONType[conn.StreamParameters],
		"stream.exec.route.json":               airttyJSONType[conn.RouteInfo],
		"stream.pty.route.json":                airttyJSONType[conn.PTYRouteControlMessage],
		"stream.monitor.route.json":            airttyJSONType[conn.MonitorRouteMessage],
		"events.request.json":                  airttyJSONType[*airttyNoBody],
		"events.prompt.json":                   airttyJSONType[conn.PromptEvent],
		"events.route.json":                    airttyJSONType[conn.RouteEvent],
		"events.state.json":                    airttyJSONType[conn.StateEvent],
		"prompts.request.json":                 airttyJSONType[conn.PromptRespondRequest],
		"prompts.response.json":                airttyJSONType[*airttyNoBody],
		"trust.get.request.json":               airttyJSONType[*airttyNoBody],
		"trust.get.response.json":              airttyJSONType[[]conn.TrustEntry],
		"trust.post.request.json":              airttyJSONType[conn.TrustAcceptRequest],
		"trust.post.response.json":             airttyJSONType[*airttyNoBody],
		"trust.delete.request.json":            airttyJSONType[conn.TrustResetRequest],
		"trust.delete.response.json":           airttyJSONType[*airttyNoBody],
		"trust.remove.request.json":            airttyJSONType[*airttyNoBody],
		"trust.remove.response.json":           airttyJSONType[*airttyNoBody],
		"trust.remove.not-found.response.json": airttyJSONType[conn.APIError],
		"environment.request.json":             airttyJSONType[conn.EnvironmentRequest],
		"environment.response.json":            airttyJSONType[*airttyNoBody],
		"preferences.get.request.json":         airttyJSONType[*airttyNoBody],
		"preferences.get.response.json":        airttyJSONType[conn.Preferences],
		"preferences.put.request.json":         airttyJSONType[conn.Preferences],
		"preferences.put.response.json":        airttyJSONType[conn.Preferences],
		"forwards.status.request.json":         airttyJSONType[conn.ForwardsStatusQuery],
		"forwards.status.response.json":        airttyJSONType[conn.ForwardsStatusResponse],
		"forwards.sync.request.json":           airttyJSONType[conn.ForwardsSyncRequest],
		"forwards.sync.response.json":          airttyJSONType[conn.ForwardsSyncResponse],
		"forwards.sync.mesh.response.json":     airttyJSONType[conn.ForwardsSyncResponse],
		"forwards.sync.openssh.response.json":  airttyJSONType[conn.ForwardsSyncResponse],
		"sessions.close.request.json":          airttyJSONType[*airttyNoBody],
		"sessions.close.response.json":         airttyJSONType[conn.SessionCloseResponse],
		"test.request.json":                    airttyJSONType[conn.TestRequest],
		"test.response.json":                   airttyJSONType[conn.TestResponse],
		"test.mesh.response.json":              airttyJSONType[conn.TestResponse],
		"test.openssh.response.json":           airttyJSONType[conn.TestResponse],
		"keygen.request.json":                  airttyJSONType[conn.KeygenRequest],
		"keygen.response.json":                 airttyJSONType[conn.KeygenResponse],
		"deploy-key.request.json":              airttyJSONType[conn.DeployKeyRequest],
		"deploy-key.response.json":             airttyJSONType[conn.DeployKeyResponse],
		"deploy-key.mesh.response.json":        airttyJSONType[conn.APIError],
		"cwd.request.json":                     airttyJSONType[conn.CWDRequest],
		"cwd.response.json":                    airttyJSONType[conn.CWDResponse],
		"agents.request.json":                  airttyJSONType[*airttyNoBody],
		"agents.response.json":                 airttyJSONType[conn.AgentsResponse],
		"error.response.json":                  airttyJSONType[conn.APIError],
		"reconnect-policy.json":                airttyJSONType[conn.ReconnectPolicy],
		// P1-00 §8 additions.
		"plan.local.request.json":           airttyJSONType[conn.ConnectionTarget],
		"route-info.meshDirect.peer.json":   airttyJSONType[proto.RouteInfo],
		"events.prompt.hostKeyChanged.json": airttyJSONType[conn.PromptEvent],
		"events.prompt.challenge.json":      airttyJSONType[conn.PromptEvent],
		"events.promptClosed.json":          airttyJSONType[conn.PromptClosedEvent],
		"events.state.reconnecting.json":    airttyJSONType[conn.StateEvent],
		"events.state.closed.json":          airttyJSONType[conn.StateEvent],
		"prompts.challenge.request.json":    airttyJSONType[conn.PromptRespondRequest],
		"prompts.cancel.request.json":       airttyJSONType[conn.PromptRespondRequest],
		"preferences.get.ios.response.json": airttyJSONType[conn.Preferences],
		"sessions.reconnect.request.json":   airttyJSONType[*airttyNoBody],
		"sessions.reconnect.response.json":  airttyJSONType[*airttyNoBody],
		"servers.evict.request.json":        airttyJSONType[*airttyNoBody],
		"servers.evict.response.json":       airttyJSONType[conn.EvictResponse],
		"servers.retire.request.json":       airttyJSONType[conn.RetireRequest],
		"servers.retire.response.json":      airttyJSONType[*airttyNoBody],
		// P1-00 §9 additions.
		"pty-session-control.json": airttyJSONType[conn.PTYSessionControlMessage],
	}
	for _, kind := range airttyRouteKinds() {
		types["route-info."+string(kind)+".json"] = airttyJSONType[proto.RouteInfo]
	}
	return types
}

func airttyDecodeStrict(raw []byte, dst any) error {
	d := json.NewDecoder(bytes.NewReader(raw))
	d.DisallowUnknownFields()
	if err := d.Decode(dst); err != nil {
		return err
	}
	var trailing any
	if err := d.Decode(&trailing); err != io.EOF {
		return fmt.Errorf("expected EOF after one JSON value, got %v", err)
	}
	return nil
}

func airttyMustf(t *testing.T, ok bool, format string, args ...any) {
	t.Helper()
	if !ok {
		t.Fatalf(format, args...)
	}
}

func airttyReadGolden(t *testing.T, name string) []byte {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("testdata", "contract", name))
	airttyMustf(t, err == nil, "read %s: %v", name, err)
	return raw
}

func airttyDecodeGolden[T any](t *testing.T, name string) T {
	t.Helper()
	var v T
	err := airttyDecodeStrict(airttyReadGolden(t, name), &v)
	airttyMustf(t, err == nil, "decode %s: %v", name, err)
	return v
}

func airttySemanticJSON(t *testing.T, raw []byte) any {
	t.Helper()
	d := json.NewDecoder(bytes.NewReader(raw))
	d.UseNumber()
	var value any
	err := d.Decode(&value)
	airttyMustf(t, err == nil, "semantic json: %v", err)
	return value
}

func airttyExpectErr(t *testing.T, raw string, dst any) {
	t.Helper()
	airttyMustf(t, airttyDecodeStrict([]byte(raw), dst) != nil, "expected decode error for %s into %T", raw, dst)
}

func airttyExpectUnknownField(t *testing.T, raw []byte, dst any) {
	t.Helper()
	err := airttyDecodeStrict(raw, dst)
	airttyMustf(t, err != nil && strings.Contains(err.Error(), "unknown field"), "expected unknown-field error for %s, got %v", raw, err)
}

func airttyParseAuthorizedKey(t *testing.T, raw string) ssh.PublicKey {
	t.Helper()
	key, _, _, rest, err := ssh.ParseAuthorizedKey([]byte(raw))
	airttyMustf(t, err == nil && len(bytes.TrimSpace(rest)) == 0, "invalid public key (err=%v rest=%q)", err, rest)
	return key
}

func TestAirTTYContractGoldens(t *testing.T) {
	types := airttyGoldenTypes()
	airttyMustf(t, len(types) == 78, "expected 78 registered golden decoders, got %d", len(types))
	files, err := filepath.Glob("testdata/contract/*.json")
	airttyMustf(t, err == nil, "glob goldens: %v", err)
	for _, path := range files {
		name := filepath.Base(path)
		airttyMustf(t, types[name] != nil, "golden has no typed decoder: %s", name)
	}
	airttyMustf(t, len(files) == len(types), "golden count mismatch: %d files vs %d decoders", len(files), len(types))

	registerControlGoldens(t, types)
	registerCredentialSplitGoldens(t, types)
	names := make([]string, 0, len(types))
	for name := range types {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		makeType := types[name]
		t.Run(name, func(t *testing.T) {
			raw := airttyReadGolden(t, name)
			value := makeType()
			err := airttyDecodeStrict(raw, value)
			airttyMustf(t, err == nil, "strict decode failed: %v", err)
			original := airttySemanticJSON(t, raw)
			encoded, err := json.Marshal(value)
			airttyMustf(t, err == nil, "marshal failed: %v", err)
			airttyMustf(t, reflect.DeepEqual(original, airttySemanticJSON(t, encoded)), "round trip changed semantics:\noriginal: %s\nencoded: %s", raw, encoded)

			var mutated any = map[string]any{"airttyUnknownField": true}
			switch v := original.(type) {
			case map[string]any:
				v["airttyUnknownField"] = true
				mutated = v
			case []any:
				airttyMustf(t, len(v) > 0, "array fixture must contain an entry to test unknown fields")
				elem, ok := v[0].(map[string]any)
				airttyMustf(t, ok, "expected array element object, got %T", v[0])
				elem["airttyUnknownField"] = true
				mutated = v
			}
			mutatedBytes, err := json.Marshal(mutated)
			airttyMustf(t, err == nil, "marshal mutated: %v", err)
			airttyExpectUnknownField(t, mutatedBytes, makeType())
		})
	}
}

func TestAirTTYDaemonStatusContract(t *testing.T) {
	const fixture = "q51/daemon-status-event.json"
	golden := airttyDecodeGolden[conn.DaemonStatusEvent](t, fixture)
	wire, err := json.Marshal(golden)
	airttyMustf(t, err == nil, "marshal daemon status event: %v", err)
	airttyMustf(t, reflect.DeepEqual(airttySemanticJSON(t, wire), airttySemanticJSON(t, airttyReadGolden(t, fixture))), "daemon status fixture differs: %s", wire)
	airttyExpectUnknownField(t, []byte(`{"revision":42,"status":{}}`), new(conn.DaemonStatusEvent))
	var kind conn.SSEEventType
	err = json.Unmarshal([]byte(`"daemonStatus"`), &kind)
	airttyMustf(t, err == nil && kind == conn.SSEEventDaemonStatus, "decode daemon status event type: %s, %v", kind, err)
}

func TestAirTTYRejectsInvalidBypassOverride(t *testing.T) {
	for _, tok := range []string{`"always"`, `"true"`, `"auto"`, `"ON"`, `"invalid"`, `true`, `123`, `null`, `{}`} {
		airttyExpectErr(t, `{"bypassOverride":`+tok+`}`, new(conn.ConnectionTarget))
		airttyExpectErr(t, `{"perHost":{"srv":`+tok+`}}`, new(conn.Preferences))
	}
	var target conn.ConnectionTarget
	err := airttyDecodeStrict([]byte(`{"bypassOverride":""}`), &target)
	airttyMustf(t, err == nil && target.BypassOverride == proto.BypassInherit, "target empty bypassOverride: val=%q err=%v", target.BypassOverride, err)
	var prefs conn.Preferences
	err = airttyDecodeStrict([]byte(`{"perHost":{"srv":""}}`), &prefs)
	airttyMustf(t, err == nil && prefs.PerHost["srv"] == proto.BypassInherit, "perHost empty bypassOverride: val=%q err=%v", prefs.PerHost["srv"], err)
	airttyMustf(t, proto.BypassOverride("").Effective() == proto.BypassInherit, "Effective(\"\") != inherit")
}

func TestAirTTYRejectsLegacyFieldsAndHostSSHKind(t *testing.T) {
	for _, removed := range []string{
		"jump", "peerRoute", "bypassTUN", "poolLane", "meshControlSocket", "knownHostsPath",
		"password", "privateKeyPEM", "passphrase", "certificatePEM",
	} {
		airttyExpectUnknownField(t, []byte(fmt.Sprintf(`{%q:null}`, removed)), new(conn.ConnectionTarget))
	}
	for _, removed := range []string{"password", "privateKeyPEM", "passphrase", "certificatePEM"} {
		airttyExpectUnknownField(t, []byte(fmt.Sprintf(`{%q:null}`, removed)), new(conn.ConnectionHop))
	}
	airttyExpectUnknownField(t, []byte(`{"keyRef":"k","publicKey":"p","certificate":"c"}`), new(conn.ExternalKey))
	airttyMustf(t, !proto.RouteKind("hostSSH").Valid(), "RouteKind(\"hostSSH\") must be invalid")
	airttyExpectErr(t, `{"kind":"hostSSH"}`, new(proto.RouteInfo))
	airttyExpectErr(t, `{"kind":"hostSSH"}`, new(proto.RouteStep))
	airttyExpectErr(t, `{"candidates":[{"kind":"hostSSH"}]}`, new(conn.RoutePlan))
	airttyExpectErr(t, `{"kind":123}`, new(proto.RouteInfo))
	airttyExpectErr(t, `{"kind":null}`, new(proto.RouteStep))

	nonStrings := []string{`true`, `123`, `null`, `{}`}
	for _, tok := range append([]string{`"HOST_SSH"`, `"SUBNET_TCP"`, `"unknown"`}, nonStrings...) {
		airttyExpectErr(t, `{"peerService":`+tok+`}`, new(conn.ConnectionTarget))
		airttyExpectErr(t, `{"kind":"meshDirect","engine":"sshcore","peerService":`+tok+`}`, new(proto.RouteStep))
		airttyExpectErr(t, `{"kind":"meshDirect","engine":"sshcore","peerService":`+tok+`}`, new(proto.RouteInfo))
	}
	for _, tok := range append([]string{`"forward"`, `"unknown"`, `""`}, nonStrings...) {
		airttyExpectErr(t, `{"kind":`+tok+`}`, new(conn.TicketRequest))
		airttyExpectErr(t, `{"kind":`+tok+`,"ticket":"t"}`, new(conn.StreamParameters))
	}
	for _, ec := range []struct {
		bad []string
		dst func() any
	}{
		{[]string{`"idle"`, `"CONNECTED"`, `""`}, airttyJSONType[conn.SessionState]},
		{[]string{`"heartbeat"`, `"PROMPT"`, `""`}, airttyJSONType[conn.SSEEventType]},
		{[]string{`"resume"`, `"WAKE"`, `""`}, airttyJSONType[conn.EnvEvent]},
		{[]string{`"trusted"`, `"KNOWN"`, `""`}, airttyJSONType[conn.TrustResult]},
		{[]string{`"system"`, `"USER"`, `""`}, airttyJSONType[conn.TrustSource]},
		{[]string{`"libssh2"`, `"OPENSSH"`}, airttyJSONType[proto.Engine]},
	} {
		for _, tok := range append(ec.bad, nonStrings...) {
			airttyExpectErr(t, tok, ec.dst())
		}
	}
	airttyExpectUnknownField(t, []byte(`{"fingerprint":"SHA256:legacy"}`), new(conn.TrustEntry))
	airttyExpectUnknownField(t, []byte(`{"backoff":[1,2]}`), new(conn.ReconnectPolicy))
	airttyExpectUnknownField(t, []byte(`{"stableResetAfter":30}`), new(conn.ReconnectPolicy))
}

func TestAirTTYContractRejectsNestedUnknownFields(t *testing.T) {
	for _, tc := range []struct {
		raw string
		dst any
	}{
		{`{"target":{"peerRoute":"HOST_SSH"}}`, new(conn.RoutePlan)},
		{`{"candidates":[{"unexpected":true}]}`, new(conn.RoutePlan)},
		{`{"jumpChain":[{"unexpected":true}]}`, new(conn.ConnectionTarget)},
		{`{"externalKeys":[{"unexpected":true}]}`, new(conn.ConnectionTarget)},
		{`{"inlineIdentity":{"unexpected":true}}`, new(conn.ConnectionTarget)},
		{`{"credentials":{"unexpected":true}}`, new(conn.TicketRequest)},
		{`{"credentials":{"target":{"unexpected":true}}}`, new(conn.TicketRequest)},
		{`{"credentials":{"hops":{"hop-1":{"unexpected":true}}}}`, new(conn.TicketRequest)},
		{`{"target":{"poolLane":"bulk"}}`, new(conn.TicketRequest)},
		{`{"pty":{"unexpected":true}}`, new(conn.TicketRequest)},
		{`{"pty":{"resume":{"unexpected":true}}}`, new(conn.TicketRequest)},
		{`{"exec":{"unexpected":true}}`, new(conn.TicketRequest)},
		{`{"monitor":{"unexpected":true}}`, new(conn.TicketRequest)},
		{`{"plan":{"unexpected":true}}`, new(conn.TicketResponse)},
		{`{"route":{"unexpected":true}}`, new(conn.RouteEvent)},
		{`{"error":{"unexpected":true}}`, new(conn.StateEvent)},
		{`{"target":{"unexpected":true}}`, new(conn.ForwardsSyncRequest)},
		{`{"rules":[{"unexpected":true}]}`, new(conn.ForwardsSyncRequest)},
		{`{"target":{"unexpected":true}}`, new(conn.TestRequest)},
		{`{"target":{"unexpected":true}}`, new(conn.DeployKeyRequest)},
		{`{"route":{"unexpected":true}}`, new(conn.PTYRouteControlMessage)},
		{`{"route":{"unexpected":true}}`, new(conn.MonitorRouteMessage)},
	} {
		airttyExpectUnknownField(t, []byte(tc.raw), tc.dst)
	}
	airttyExpectErr(t, `{} {}`, new(conn.ConnectionTarget))
	airttyExpectErr(t, `null null`, new(*airttyNoBody))
}

func TestAirTTYRouteInfoKinds(t *testing.T) {
	_, statErr := os.Stat(filepath.Join("testdata", "contract", "route-info.hostSSH.json"))
	airttyMustf(t, os.IsNotExist(statErr), "legacy route-info.hostSSH.json must not exist: %v", statErr)
	for _, kind := range airttyRouteKinds() {
		info := airttyDecodeGolden[proto.RouteInfo](t, "route-info."+string(kind)+".json")
		err := info.Validate()
		airttyMustf(t, err == nil, "%s Validate failed: %v", kind, err)
		airttyMustf(t, info.Kind == kind && !info.ObservedAt.IsZero(), "invalid route header: %+v", info)
		if kind == proto.RouteLocal {
			airttyMustf(t, info.Engine == "" && info.RTTms == -1 && !info.BypassTUN && info.PeerService == "", "local route violates Ruling 6: %+v", info)
			continue
		}
		airttyMustf(t, info.Engine == proto.EngineSSHCore || info.Engine == proto.EngineOpenSSH, "%s unexpected engine %q", kind, info.Engine)
		airttyMustf(t, info.BypassTUN == (info.Interface != ""), "%s bypass/interface mismatch: %+v", kind, info)
		if kind == proto.RouteJump {
			airttyMustf(t, reflect.DeepEqual(info.Via, []string{"bastion-outer", "bastion-inner"}), "jump via order: %v", info.Via)
		}
		if kind == proto.RouteMeshDirect {
			airttyMustf(t, info.PeerService == proto.PeerServiceHostSSH, "meshDirect peerService=%q", info.PeerService)
		}
		if kind == proto.RouteMeshRelay {
			airttyMustf(t, info.PeerService == proto.PeerServiceSubnet, "meshRelay peerService=%q", info.PeerService)
		}
	}
	// Ruling 6 combination checks on RouteStep and RouteInfo.
	airttyMustf(t, (proto.RouteStep{Kind: proto.RouteLocal}).Validate() == nil, "local step with empty engine failed")
	airttyMustf(t, (proto.RouteInfo{Kind: proto.RouteLocal, RTTms: -1}).Validate() == nil, "local info with empty engine failed")
	for _, eng := range []proto.Engine{proto.EngineSSHCore, proto.EngineOpenSSH} {
		airttyMustf(t, (proto.RouteStep{Kind: proto.RouteLocal, Engine: eng}).Validate() != nil, "local step accepted %q", eng)
		airttyMustf(t, (proto.RouteInfo{Kind: proto.RouteLocal, Engine: eng, RTTms: -1}).Validate() != nil, "local info accepted %q", eng)
	}
	for _, kind := range []proto.RouteKind{proto.RouteDirect, proto.RouteLAN, proto.RouteMeshDirect, proto.RouteMeshRelay, proto.RouteJump} {
		airttyMustf(t, (proto.RouteStep{Kind: kind}).Validate() != nil, "%s step accepted empty engine", kind)
		airttyMustf(t, (proto.RouteInfo{Kind: kind}).Validate() != nil, "%s info accepted empty engine", kind)
		for _, eng := range []proto.Engine{proto.EngineSSHCore, proto.EngineOpenSSH} {
			airttyMustf(t, (proto.RouteStep{Kind: kind, Engine: eng}).Validate() == nil, "%s/%s step rejected", kind, eng)
			airttyMustf(t, (proto.RouteInfo{Kind: kind, Engine: eng}).Validate() == nil, "%s/%s info rejected", kind, eng)
		}
	}
	for _, svc := range []proto.PeerService{proto.PeerServiceHostSSH, proto.PeerServiceSubnet} {
		airttyMustf(t, (proto.RouteStep{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, PeerService: svc}).Validate() != nil, "direct step accepted %q", svc)
		airttyMustf(t, (proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, PeerService: svc}).Validate() != nil, "direct info accepted %q", svc)
	}
	airttyMustf(t, (proto.RouteStep{Kind: proto.RouteLocal, BypassTUN: true}).Validate() != nil, "local step accepted bypassTUN")
	airttyMustf(t, (proto.RouteStep{Kind: proto.RouteLocal, PeerService: proto.PeerServiceHostSSH}).Validate() != nil, "local step accepted peerService")
	airttyMustf(t, (proto.RouteStep{Kind: proto.RouteLocal, Via: []string{"b"}}).Validate() != nil, "local step accepted via")
	airttyMustf(t, (proto.RouteInfo{Kind: proto.RouteLocal, Interface: "en0", RTTms: -1}).Validate() != nil, "local info accepted interface")
	airttyMustf(t, (proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, RTTms: -2}).Validate() != nil, "RouteInfo accepted rttMs=-2")
	airttyMustf(t, (proto.RouteStep{Kind: "hostSSH", Engine: proto.EngineSSHCore}).Validate() != nil, "step accepted hostSSH")
	airttyMustf(t, (proto.RouteInfo{Kind: "hostSSH", Engine: proto.EngineSSHCore}).Validate() != nil, "info accepted hostSSH")
}

func TestAirTTYGoldenSemanticInvariants(t *testing.T) {
	ptyReq := airttyDecodeGolden[conn.TicketRequest](t, "ticket.pty.request.json")
	airttyMustf(t, ptyReq.Kind == conn.StreamKindPTY && ptyReq.PTY != nil && ptyReq.PTY.Resume != nil &&
		ptyReq.PTY.Resume.PTYSessionID != "" && ptyReq.PTY.Resume.ResumeOffset > 0, "invalid ticket.pty.request.json: %+v", ptyReq)
	execReq := airttyDecodeGolden[conn.TicketRequest](t, "ticket.exec.request.json")
	airttyMustf(t, execReq.Kind == conn.StreamKindExec && execReq.Target.Host == "" && execReq.Target.PeerNodeID != "" &&
		execReq.Target.PeerService == proto.PeerServiceHostSSH && execReq.Exec != nil, "invalid ticket.exec.request.json: %+v", execReq)
	monReq := airttyDecodeGolden[conn.TicketRequest](t, "ticket.monitor.request.json")
	airttyMustf(t, monReq.Kind == conn.StreamKindMonitor && monReq.Monitor != nil, "invalid ticket.monitor.request.json: %+v", monReq)
	sftpReq := airttyDecodeGolden[conn.TicketRequest](t, "ticket.sftp.request.json")
	airttyMustf(t, sftpReq.Kind == conn.StreamKindSFTP && sftpReq.Target.PeerService == proto.PeerServiceSubnet &&
		sftpReq.PTY == nil && sftpReq.Exec == nil && sftpReq.Monitor == nil, "invalid ticket.sftp.request.json: %+v", sftpReq)
	ticketResp := airttyDecodeGolden[conn.TicketResponse](t, "ticket.response.json")
	airttyMustf(t, ticketResp.SessionID != "" && ticketResp.Ticket != "" && !ticketResp.ExpiresAt.IsZero(), "invalid ticket.response.json: %+v", ticketResp)

	promptEv := airttyDecodeGolden[conn.PromptEvent](t, "events.prompt.json")
	airttyMustf(t, promptEv.SessionID != "" && promptEv.Kind == sshcore.PromptExternalSign && promptEv.PromptText == "" &&
		promptEv.SignRequest != nil && promptEv.SignRequest.Validate() == nil,
		"invalid events.prompt.json: %+v", promptEv)
	routeEv := airttyDecodeGolden[conn.RouteEvent](t, "events.route.json")
	airttyMustf(t, routeEv.SessionID != "" && routeEv.Route.Validate() == nil, "invalid events.route.json: %+v", routeEv)
	stateEv := airttyDecodeGolden[conn.StateEvent](t, "events.state.json")
	airttyMustf(t, stateEv.SessionID != "" && stateEv.State == conn.SessionStateFailed && stateEv.Error != nil &&
		stateEv.Error.Code != "" && stateEv.Error.Message != "" && !stateEv.Error.Retryable, "invalid events.state.json: %+v", stateEv)
	airttyMustf(t, airttyDecodeGolden[conn.RouteInfo](t, "stream.exec.route.json").Validate() == nil, "invalid stream.exec.route.json")
	ptyRoute := airttyDecodeGolden[conn.PTYRouteControlMessage](t, "stream.pty.route.json")
	airttyMustf(t, ptyRoute.Type == conn.PTYControlTypeRoute && ptyRoute.Route.Validate() == nil, "invalid stream.pty.route.json: %+v", ptyRoute)
	ptySession := airttyDecodeGolden[conn.PTYSessionControlMessage](t, "pty-session-control.json")
	airttyMustf(t, ptySession.Type == conn.PTYControlTypeSession && ptySession.PTYSessionID != "" && ptySession.Resumed, "invalid pty-session-control.json: %+v", ptySession)
	monRoute := airttyDecodeGolden[conn.MonitorRouteMessage](t, "stream.monitor.route.json")
	airttyMustf(t, monRoute.Kind == conn.MonitorKindRoute && monRoute.Route.Validate() == nil, "invalid stream.monitor.route.json: %+v", monRoute)

	entries := airttyDecodeGolden[[]conn.TrustEntry](t, "trust.get.response.json")
	var hasApp, hasUser bool
	trustAlgos := make(map[string]string, len(entries))
	for _, entry := range entries {
		key := airttyParseAuthorizedKey(t, entry.PublicKey)
		airttyMustf(t, !entry.AddedAt.IsZero() && key.Type() == entry.Algorithm && ssh.FingerprintSHA256(key) == entry.FingerprintSHA256,
			"invalid trust entry: %+v", entry)
		trustAlgos[entry.FingerprintSHA256] = entry.Algorithm
		hasApp = hasApp || entry.Source == conn.TrustSourceApp
		hasUser = hasUser || entry.Source == conn.TrustSourceUser
	}
	airttyMustf(t, hasApp && hasUser, "trust.get.response.json needs both app and user entries (app=%t user=%t)", hasApp, hasUser)
	airttyParseAuthorizedKey(t, airttyDecodeGolden[conn.TrustAcceptRequest](t, "trust.post.request.json").PublicKey)
	kgResp := airttyDecodeGolden[conn.KeygenResponse](t, "keygen.response.json")
	airttyMustf(t, ssh.FingerprintSHA256(airttyParseAuthorizedKey(t, kgResp.PublicKey)) == kgResp.Fingerprint, "keygen key/fingerprint mismatch")
	dkReq := airttyDecodeGolden[conn.DeployKeyRequest](t, "deploy-key.request.json")
	dkResp := airttyDecodeGolden[conn.DeployKeyResponse](t, "deploy-key.response.json")
	airttyMustf(t, ssh.FingerprintSHA256(airttyParseAuthorizedKey(t, dkReq.PublicKey)) == dkResp.Fingerprint, "deploy-key key/fingerprint mismatch")
	testResp := airttyDecodeGolden[conn.TestResponse](t, "test.response.json")
	fpRaw, fpErr := base64.RawStdEncoding.DecodeString(strings.TrimPrefix(testResp.HostKeyFingerprint, "SHA256:"))
	airttyMustf(t, testResp.HostKeyAlgorithm != "" && strings.HasPrefix(testResp.HostKeyFingerprint, "SHA256:") && fpErr == nil && len(fpRaw) == 32,
		"invalid test.response.json host key: algo=%q fp=%q", testResp.HostKeyAlgorithm, testResp.HostKeyFingerprint)
	if algo, ok := trustAlgos[testResp.HostKeyFingerprint]; ok {
		airttyMustf(t, algo == testResp.HostKeyAlgorithm, "test.response.json algorithm %q != trust %q", testResp.HostKeyAlgorithm, algo)
	}

	ans, err := (conn.PromptRespondRequest{Accepted: true, Secret: "sec", Remember: true}).ToPromptAnswer("p-1")
	airttyMustf(t, err == nil && ans.PromptID == "p-1" && ans.Accepted && ans.Secret == "sec" && ans.Remember, "omitted promptId: ans=%+v err=%v", ans, err)
	ans, err = (conn.PromptRespondRequest{PromptID: "p-1", Accepted: true}).ToPromptAnswer("p-1")
	airttyMustf(t, err == nil && ans.PromptID == "p-1", "matching promptId: ans=%+v err=%v", ans, err)
	_, err = (conn.PromptRespondRequest{PromptID: "p-2"}).ToPromptAnswer("p-1")
	airttyMustf(t, errors.Is(err, conn.ErrPromptIDMismatch), "mismatched promptId err=%v", err)
	_, err = (conn.PromptRespondRequest{Accepted: true}).ToPromptAnswer("")
	airttyMustf(t, errors.Is(err, conn.ErrPromptIDMismatch), "empty path id err=%v", err)
	_, err = (conn.PromptRespondRequest{Accepted: true}).ToPromptAnswer("  ")
	airttyMustf(t, errors.Is(err, conn.ErrPromptIDMismatch), "blank path id err=%v", err)
	chReq := airttyDecodeGolden[conn.PromptRespondRequest](t, "prompts.challenge.request.json")
	chAns, err := chReq.ToPromptAnswer(chReq.PromptID)
	airttyMustf(t, err == nil && reflect.DeepEqual(chAns.Answers, []string{"123456", "laptop"}), "challenge ToPromptAnswer: ans=%+v err=%v", chAns, err)
	cancelReq := airttyDecodeGolden[conn.PromptRespondRequest](t, "prompts.cancel.request.json")
	cancelAns, err := cancelReq.ToPromptAnswer(cancelReq.PromptID)
	airttyMustf(t, err == nil && !cancelAns.Accepted && cancelAns.Reason == "cancelled", "cancel ToPromptAnswer: ans=%+v err=%v", cancelAns, err)
	_, err = (conn.PromptRespondRequest{Accepted: false, Reason: "bogus"}).ToPromptAnswer("p-1")
	airttyMustf(t, errors.Is(err, conn.ErrInvalidPromptReason), "invalid reason err=%v", err)
	airttyExpectErr(t, `{"accepted":false,"reason":"bogus"}`, new(conn.PromptRespondRequest))
	airttyMustf(t, !conn.ErrCodeSessionNotFound.Retryable(), "sessionNotFound must not be retryable (P1-00 §9 Q22)")
	airttyMustf(t, sshcore.PromptChallenge == "challenge", "PromptChallenge constant mismatch")

	policy := airttyDecodeGolden[conn.ReconnectPolicy](t, "reconnect-policy.json")
	wantBackoff := []time.Duration{time.Second, 2 * time.Second, 4 * time.Second, 8 * time.Second, 16 * time.Second}
	airttyMustf(t, reflect.DeepEqual(policy, conn.DefaultReconnectPolicy()), "reconnect-policy.json = %+v", policy)
	airttyMustf(t, reflect.DeepEqual(policy.BackoffDurations(), wantBackoff) && policy.StableResetDuration() == 30*time.Second,
		"unexpected reconnect durations: %v / %v", policy.BackoffDurations(), policy.StableResetDuration())
	airttyMustf(t, conn.TrustRevoked == "revoked" && conn.ErrNotDialable != nil && conn.ErrOpenSSHUnsupported != nil,
		"sentinel constants drifted from P1-00 §7")
	caps := conn.PlatformCaps{OpenSSH: true, BypassTUN: true}
	airttyMustf(t, caps.OpenSSH && caps.BypassTUN, "PlatformCaps must preserve OpenSSH and BypassTUN")
}

func TestConnectionBuilderDoesNotAcceptCredentials(t *testing.T) {
	if got := reflect.TypeOf(conn.BuildConnectionRequest).NumIn(); got != 2 {
		t.Fatalf("builder accepts %d arguments, want only plan and step", got)
	}
}

func TestAirTTYBuildConnectionRequest(t *testing.T) {
	target := airttyDecodeGolden[conn.ConnectionTarget](t, "plan.request.json")
	airttyMustf(t, target.SSHConfigAlias != "", "plan.request.json must set sshConfigAlias")
	if target.PeerNodeID == "" {
		target.PeerNodeID = "peer-example"
	}
	target.InlineIdentity = nil
	for i := range target.ExternalKeys {
		target.ExternalKeys[i].CertificateFingerprint = "SHA256:G9JfxCPOV9zQC7tEptSlk8KtEMP1bSYGBOoYJ1ORKNo"
	}
	before, err := json.Marshal(target)
	airttyMustf(t, err == nil, "marshal target: %v", err)

	services := []proto.PeerService{"", proto.PeerServiceHostSSH, proto.PeerServiceSubnet}
	overrides := []proto.BypassOverride{proto.BypassInherit, proto.BypassOn, proto.BypassOff}
	for _, kind := range airttyRouteKinds() {
		eng := proto.EngineSSHCore
		if kind == proto.RouteLocal {
			eng = ""
		}
		for _, stepSvc := range services {
			for _, bypass := range []bool{false, true} {
				for _, targetSvc := range services {
					for _, override := range overrides {
						input := target
						input.PeerService, input.BypassOverride = targetSvc, override
						input.Engine = conn.EnginePreferSSHCore
						step := conn.RouteStep{Kind: kind, Engine: eng, BypassTUN: bypass, PeerService: stepSvc}
						r := conn.BuildConnectionRequest(conn.RoutePlan{Target: input}, step)
						airttyMustf(t, r.ServerID == input.ServerID && r.Host == input.Host && r.Port == input.Port &&
							r.Username == input.Username && r.SSHConfigAlias == input.SSHConfigAlias && r.AuthMethod == input.AuthMethod &&
							r.PrivateKeyPath == input.PrivateKeyPath && reflect.DeepEqual(r.IdentityFiles, input.IdentityFiles) &&
							r.CertificatePath == input.CertificatePath && r.IdentityAgent == input.IdentityAgent &&
							r.TimeoutSeconds == input.TimeoutSeconds && r.PeerNodeID == input.PeerNodeID &&
							r.PreferredLocale == input.PreferredLocale && r.PersistentSessionMode == input.PersistentSessionMode &&
							r.PersistentSessionName == input.PersistentSessionName && r.DialCommand == input.DialCommand,
							"non-secret field lost: %+v", r)
						airttyMustf(t, len(r.ExternalKeys) == 1 && r.ExternalKeys[0].CertificateFingerprint == input.ExternalKeys[0].CertificateFingerprint &&
							len(r.JumpChain) == 2 && r.JumpChain[0].ID == "bastion-outer", "lost endpoint declaration: %+v", r)
						reconn := conn.BuildReconnectRequest(conn.RoutePlan{Target: input}, step)
						airttyMustf(t, reflect.DeepEqual(reconn, r), "reconnect changed declaration")

						wantRoute := ""
						switch stepSvc {
						case proto.PeerServiceHostSSH:
							wantRoute = sshcore.PeerRouteHostSSH
						case proto.PeerServiceSubnet:
							wantRoute = sshcore.PeerRouteSubnetTCP
						default:
							if kind == proto.RouteMeshDirect || kind == proto.RouteMeshRelay {
								wantRoute = sshcore.PeerRouteSubnetTCP
								if targetSvc == proto.PeerServiceHostSSH {
									wantRoute = sshcore.PeerRouteHostSSH
								}
							}
						}
						airttyMustf(t, r.PeerRoute == wantRoute && r.BypassTUN == bypass && r.Jump == nil && reconn.PeerRoute == wantRoute && reconn.BypassTUN == bypass,
							"step(%s,%q,%t)/target=%q: route=%q want=%q bypass=%t jump=%v", kind, stepSvc, bypass, targetSvc, r.PeerRoute, wantRoute, r.BypassTUN, r.Jump)
						airttyMustf(t, r.KnownHostsPath == "", "host-owned trust path must remain empty")
					}
				}
			}
		}
	}
	after, err := json.Marshal(target)
	airttyMustf(t, err == nil && bytes.Equal(before, after), "adapter mutated input target")
}
