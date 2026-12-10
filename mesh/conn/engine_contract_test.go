package conn_test

import (
	"encoding/json"
	"reflect"
	"testing"

	"sshmon/mesh/conn"
)

func TestEngineContractGoldens(t *testing.T) {
	fixtures := map[string]any{
		"engine-options.request.json":    &conn.EngineOptionsRequest{},
		"engine-options.response.json":   &conn.EngineOptions{},
		"error.openssh-required.json":    &conn.APIError{},
		"error.openssh-unsupported.json": &conn.APIError{},
		"error.mesh-peer.json":           &conn.APIError{},
	}
	for name, target := range fixtures {
		t.Run(name, func(t *testing.T) {
			input := airttyReadGolden(t, "q48/"+name)
			if err := airttyDecodeStrict(input, target); err != nil {
				t.Fatal(err)
			}
			roundTrip, err := json.Marshal(target)
			if err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(airttySemanticJSON(t, input), airttySemanticJSON(t, roundTrip)) {
				t.Fatalf("round trip changed %s to %s", input, roundTrip)
			}
		})
	}
}

func TestEngineProtocolRejectsUnknownValues(t *testing.T) {
	for _, value := range []string{`"unknown"`, `""`, `null`, `1`} {
		airttyExpectErr(t, value, new(conn.EngineReason))
	}
	for _, value := range []string{`"netd"`, `"inherit"`, `null`, `1`} {
		airttyExpectErr(t, value, new(conn.EnginePreference))
	}
	airttyExpectErr(t, `{"detail":["unknown"]}`, new(conn.APIError))
	airttyExpectErr(t, `{"detail":[null]}`, new(conn.APIError))
	airttyExpectErr(t, `{"engineReasons":["unknown"]}`, new(conn.TestResponse))
	airttyExpectErr(t, `{"auto":{"engine":"openssh","reasons":["unknown"]}}`, new(conn.EngineOptions))
}
