package conn_test

import (
	"reflect"
	"slices"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func TestP209ProviderOnlyWire(t *testing.T) {
	for _, v := range []any{conn.TicketRequest{}, conn.TestRequest{}, conn.DeployKeyRequest{}, conn.ForwardsSyncRequest{}} {
		typ := reflect.TypeOf(v)
		for _, field := range []string{"Credentials", "ConfigVersion"} {
			if _, found := typ.FieldByName(field); found {
				t.Errorf("%s carries %s", typ, field)
			}
		}
		if _, found := typ.FieldByName("RequestID"); !found {
			t.Errorf("%s missing RequestID", typ)
		}
	}
	if !slices.Contains(proto.ControlCapabilities(), "conn.credentialProvider") {
		t.Error("provider capability missing")
	}
	local := proto.ControlProtocolHandshake("app", "test", proto.ControlCapabilities()...)
	old := local
	old.ProtocolVersion, old.MinProtocolVersion = "1.0", "1.0"
	if proto.EvaluateHandshake(local, old) != proto.UpgradeRequired {
		t.Error("obsolete control protocol accepted")
	}
}

func TestP209ProviderCapabilityGate(t *testing.T) {
	local := proto.ControlProtocolHandshake("app", "test", proto.ControlCapabilities()...)
	hello := airttyDecodeGolden[proto.ControlHello](t, "p2-09/hello.response.providerMissing.json")
	upgrade, err := proto.ValidateControlHello(local, hello, hello.InstanceID)
	if err != nil || upgrade == nil || !slices.Equal(upgrade.MissingCapabilities, []string{proto.CapabilityCredentialProvider}) {
		t.Fatalf("missing provider capability: %v %v", upgrade, err)
	}
	if proto.PeerControlProtocolVersion != "1.0" || slices.Contains(proto.PeerControlCapabilities(), proto.CapabilityCredentialProvider) {
		t.Fatal("provider required of peer")
	}
}

func TestP209ProviderReasons(t *testing.T) {
	for err, reason := range map[error]proto.DenyReason{
		sshcore.ErrCredentialsRequired: conn.AuthRequiredCredentialsRequired,
		sshcore.ErrConfigChanged:       conn.AuthRequiredConfigChanged,
		sshcore.ErrTransportGone:       conn.AuthRequiredTransportUnavailable,
	} {
		want := airttyDecodeGolden[conn.APIError](t, "p2-09/error.authRequired."+string(reason)+".json")
		got := conn.ToAPIError(err, "")
		if got.Code != want.Code || got.Reason != want.Reason || !reflect.DeepEqual(conn.AuthRequiredReasonError(reason), want) {
			t.Errorf("got %#v, want %#v", got, want)
		}
	}
	if got := conn.ToAPIError(sshcore.ErrScopeInvalidated, ""); got.Code != conn.ErrCodePolicyDenied {
		t.Fatalf("invalidated scope: %v", got)
	}
}
