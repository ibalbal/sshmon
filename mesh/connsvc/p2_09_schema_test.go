package connsvc

import (
	"bytes"
	"encoding/json"
	"fmt"
	"reflect"
	"strings"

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

var (
	p209PromptType = reflect.TypeOf(sshcore.PromptItem{})
	p209TimeType   = reflect.TypeOf(conn.RouteInfo{}).Field(0).Type // dummy init overridden below
)

func init() {
	if f, ok := reflect.TypeOf(conn.TicketResponse{}).FieldByName("ExpiresAt"); ok {
		p209TimeType = f.Type
	}
}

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
		for rt.Kind() == reflect.Pointer {
			rt = rt.Elem()
		}
		if rt == p209TimeType {
			if s, ok := val.(string); ok {
				hits = append(hits, scanP209StringWithBase64(surface, path, s, canaries)...)
			}
			return
		}
		switch node := val.(type) {
		case map[string]any:
			switch rt.Kind() {
			case reflect.Map:
				valType := rt.Elem()
				for k, v := range node {
					hits = append(hits, scanP209StringWithBase64(surface, path+".<key>", k, canaries)...)
					validateNode(v, valType, path+"."+k)
				}
			case reflect.Struct:
				fields := structJSONFields(rt)
				if rt == p209PromptType {
					kindStr, _ := node["kind"].(string)
					if kindStr == sshcore.PromptExternalSign {
						delete(fields, "promptText")
					} else {
						delete(fields, "signRequest")
					}
				}
				for k, v := range node {
					lower := strings.ToLower(k)
					if p209ForbiddenJSONKeys[lower] {
						hits = append(hits, fmt.Sprintf("%s:%s forbidden key %q", surface, path, k))
					}
					ft, allowed := fields[k]
					if !allowed {
						hits = append(hits, fmt.Sprintf("%s:%s unexpected key %q (not in %s)", surface, path, k, rt.Name()))
						continue
					}
					validateNode(v, ft, path+"."+k)
				}
			default:
				hits = append(hits, fmt.Sprintf("%s:%s unexpected JSON object for %s", surface, path, rt.String()))
			}
		case []any:
			if rt.Kind() != reflect.Slice && rt.Kind() != reflect.Array {
				hits = append(hits, fmt.Sprintf("%s:%s unexpected JSON array for %s", surface, path, rt.String()))
				return
			}
			elemType := rt.Elem()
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
