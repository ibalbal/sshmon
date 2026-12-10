package connsvc

import (
	"encoding/json"
	"reflect"
	"testing"
	"time"
)

type strictInner struct {
	Name string `json:"name"`
}

type strictOuter struct {
	strictInner
	At   time.Time    `json:"at"`
	Hops []strictHop  `json:"hops"`
	Opt  *strictInner `json:"opt,omitempty"`
}

type strictHop struct {
	Host string `json:"host"`
}

func TestExactJSONFieldsCaseEmbeddedAndUnmarshalers(t *testing.T) {
	typ := reflect.TypeFor[strictOuter]()
	cases := []struct {
		raw  string
		want bool
	}{
		{`{"name":"a","at":"2026-12-08T00:00:00Z","hops":[{"host":"h"}],"opt":{"name":"b"}}`, true},
		{`{"Name":"a"}`, false},                 // case variant of an embedded field
		{`{"hops":[{"Host":"h"}]}`, false},      // case variant nested in a slice
		{`{"opt":{"NAME":"b"}}`, false},         // case variant behind a pointer
		{`{"at":"2026-12-08T00:00:00Z"}`, true}, // time.Time validates itself
	}
	for _, tc := range cases {
		if got := exactJSONFields(json.RawMessage(tc.raw), typ); got != tc.want {
			t.Errorf("exactJSONFields(%s) = %v, want %v", tc.raw, got, tc.want)
		}
	}
}
