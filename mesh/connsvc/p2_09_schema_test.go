package connsvc

import (
	"bytes"
	"encoding/json"
	"fmt"
	"reflect"
	"strings"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

// p209SSESchemaType returns the exact frozen Go contract type for each SSE event type.
// Unknown SSE event types return nil, causing scanP209SSE to fail closed.
func p209SSESchemaType(kind conn.SSEEventType) reflect.Type {
	switch kind {
	case conn.SSEEventSnapshot, conn.SSEEventSnapshotEnd:
		return reflect.TypeOf(conn.SnapshotBoundary{})
	case conn.SSEEventDaemonStatus:
		return reflect.TypeOf(conn.DaemonStatusEvent{})
	case conn.SSEEventState:
		return reflect.TypeOf(conn.StateEvent{})
	case conn.SSEEventRoute:
		return reflect.TypeOf(conn.RouteEvent{})
	case conn.SSEEventPrompt:
		return reflect.TypeOf(conn.Prompt{})
	case conn.SSEEventPromptClosed:
		return reflect.TypeOf(conn.PromptClosedEvent{})
	case conn.SSEEventPTYSession:
		return reflect.TypeOf(conn.PTYSessionInfo{})
	case conn.SSEEventPTYSessionRemoved:
		return reflect.TypeOf(conn.PTYSessionRemoved{})
	default:
		return nil
	}
}

var p209PromptType = reflect.TypeOf(sshcore.PromptItem{})

// scanP209SSE validates an SSE event payload against the strict recursive structural
// JSON whitelist for kind (rejecting ANY unknown nested key) and scans all values + raw bytes
// against all canaries with zero exemptions.
func scanP209SSE(surface string, kind conn.SSEEventType, raw []byte, canaries []p209Canary) []string {
	schemaType := p209SSESchemaType(kind)
	if schemaType == nil {
		return []string{fmt.Sprintf("%s: unknown SSE event kind %q", surface, kind)}
	}
	return scanP209JSONSchema(surface, raw, schemaType, canaries)
}

// scanP209JSONSchema performs strict JSON decoding, recursive structural key whitelist
// validation derived from schemaType (including inside custom-marshaled types like PromptItem),
// forbidden-key checks, and full canary + base64 + raw-byte scanning.
func scanP209JSONSchema(surface string, raw []byte, schemaType reflect.Type, canaries []p209Canary) []string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return []string{fmt.Sprintf("%s: empty JSON payload", surface)}
	}
	if schemaType == nil {
		return []string{fmt.Sprintf("%s: missing structural JSON schema type", surface)}
	}
	var decoded any
	if err := json.Unmarshal(trimmed, &decoded); err != nil {
		return []string{fmt.Sprintf("%s: JSON decode failed: %v", surface, err)}
	}
	var hits []string
	var validateNode func(val any, rt reflect.Type, path string)
	validateNode = func(val any, rt reflect.Type, path string) {
		if val == nil {
			return
		}
		// A schema mismatch must not hide material further down the wire tree.
		// Keep walking with a nil type after reporting the first mismatch.
		for rt != nil && rt.Kind() == reflect.Pointer {
			rt = rt.Elem()
		}
		if rt == reflect.TypeFor[time.Time]() {
			if _, ok := val.(string); !ok {
				hits = append(hits, fmt.Sprintf("%s:%s expected timestamp string", surface, path))
				rt = nil
			}
		}
		switch node := val.(type) {
		case map[string]any:
			var fields map[string]reflect.Type
			var mapValue reflect.Type
			switch {
			case rt == nil:
			case rt.Kind() == reflect.Map:
				mapValue = rt.Elem()
			case rt.Kind() == reflect.Struct:
				fields = structJSONFields(rt)
				if rt == p209PromptType {
					kindStr, _ := node["kind"].(string)
					if kindStr == sshcore.PromptExternalSign {
						delete(fields, "promptText")
					} else {
						delete(fields, "signRequest")
					}
				}
			default:
				hits = append(hits, fmt.Sprintf("%s:%s unexpected JSON object for %s", surface, path, rt.String()))
			}
			for k, v := range node {
				hits = append(hits, scanP209StringWithBase64(surface, path+".<key>", k, canaries)...)
				if p209ForbiddenJSONKeys[strings.ToLower(k)] {
					hits = append(hits, fmt.Sprintf("%s:%s forbidden key %q", surface, path, k))
				}
				ft := mapValue
				if fields != nil {
					ft = fields[k]
					if ft == nil {
						hits = append(hits, fmt.Sprintf("%s:%s unexpected key %q (not in %s)", surface, path, k, rt.Name()))
					}
				}
				validateNode(v, ft, path+"."+k)
			}
		case []any:
			var elemType reflect.Type
			if rt != nil && (rt.Kind() == reflect.Slice || rt.Kind() == reflect.Array) {
				elemType = rt.Elem()
			} else if rt != nil {
				hits = append(hits, fmt.Sprintf("%s:%s unexpected JSON array for %s", surface, path, rt.String()))
			}
			for i, elem := range node {
				validateNode(elem, elemType, fmt.Sprintf("%s[%d]", path, i))
			}
		case string:
			hits = append(hits, scanP209StringWithBase64(surface, path, node, canaries)...)
		}
	}
	validateNode(decoded, schemaType, "$")
	hits = append(hits, scanP209RawBytes(surface, "raw", raw, canaries)...)
	return hits
}

func structJSONFields(rt reflect.Type) map[string]reflect.Type {
	out := make(map[string]reflect.Type)
	var collect func(t reflect.Type)
	collect = func(t reflect.Type) {
		for i := 0; i < t.NumField(); i++ {
			f := t.Field(i)
			if !f.IsExported() {
				continue
			}
			tag := f.Tag.Get("json")
			if tag == "-" {
				continue
			}
			name, _, _ := strings.Cut(tag, ",")
			if f.Anonymous && name == "" {
				ft := f.Type
				for ft.Kind() == reflect.Pointer {
					ft = ft.Elem()
				}
				if ft.Kind() == reflect.Struct {
					collect(ft)
					continue
				}
			}
			if name == "" {
				name = f.Name
			}
			out[name] = f.Type
		}
	}
	collect(rt)
	return out
}

type p209CustomPayload struct{ material []byte }

func (p p209CustomPayload) MarshalJSON() ([]byte, error) {
	return json.Marshal(map[string][][]byte{"extra": {p.material}})
}

func TestP209SchemaNestedCanary(t *testing.T) {
	const token = "nested-wire-canary"
	canaries := []p209Canary{{label: "probe", tokens: []string{token}}}
	type envelope struct {
		At     time.Time
		Rows   []map[string][]byte
		Custom *p209CustomPayload `json:",omitempty"`
	}
	schema := reflect.TypeFor[envelope]()
	marshal := func(v any) []byte {
		t.Helper()
		data, err := json.Marshal(v)
		if err != nil {
			t.Fatal(err)
		}
		return data
	}
	if hits := scanP209JSONSchema("clean", marshal(envelope{}), schema, canaries); len(hits) != 0 {
		t.Fatal(hits)
	}
	for _, tc := range []struct {
		name string
		wire any
		path string
	}{
		{"nested", envelope{Rows: []map[string][]byte{{"data": []byte(token)}}}, "$.Rows[0].data"},
		{"timestamp", map[string]any{"At": []map[string][]byte{{"secret": []byte(token)}}}, "$.At[0].secret"},
		{"custom", envelope{Custom: &p209CustomPayload{[]byte(token)}}, "$.Custom.extra[0]"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			raw := marshal(tc.wire)
			if bytes.Contains(raw, []byte(token)) {
				t.Fatal("fixture must require decoding")
			}
			hits := scanP209JSONSchema(tc.name, raw, schema, canaries)
			if !strings.Contains(strings.Join(hits, "\n"), tc.path+"(b64) leaked probe") {
				t.Fatalf("missing nested canary at %s, findings %v", tc.path, hits)
			}
		})
	}
}
