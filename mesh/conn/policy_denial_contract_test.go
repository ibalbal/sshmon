package conn_test

import (
	"encoding/json"
	"reflect"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func TestQ36PolicyDenialGoldens(t *testing.T) {
	var httpError conn.APIError
	var failed conn.StateEvent
	for _, fixture := range []struct {
		name  string
		value any
	}{
		{"q36/error.response.json", &httpError},
		{"q36/events.state.failed.json", &failed},
	} {
		raw := airttyReadGolden(t, fixture.name)
		if err := airttyDecodeStrict(raw, fixture.value); err != nil {
			t.Fatalf("decode %s: %v", fixture.name, err)
		}
		roundTrip, err := json.Marshal(fixture.value)
		if err != nil || !reflect.DeepEqual(airttySemanticJSON(t, raw), airttySemanticJSON(t, roundTrip)) {
			t.Fatalf("round trip %s: %s (%v)", fixture.name, roundTrip, err)
		}
	}
	if httpError.Code != conn.ErrCodePolicyDenied || httpError.Retryable ||
		httpError.Reason != proto.DenyExpired || httpError.Detail == nil || httpError.Detail.ExpiresAt == nil {
		t.Fatalf("unexpected HTTP denial: %+v", httpError)
	}
	if failed.State != conn.SessionStateFailed || failed.Error == nil || failed.Error.Code != conn.ErrCodePolicyDenied ||
		failed.Error.Retryable || failed.Error.Reason != proto.DenyRevoked ||
		failed.Error.Detail == nil || failed.Error.Detail.RevokedAt == nil {
		t.Fatalf("unexpected SSE denial: %+v", failed)
	}
}
