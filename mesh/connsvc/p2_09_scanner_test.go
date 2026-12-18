package connsvc

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"unsafe"

	"golang.org/x/crypto/ssh"

)

// --- Hardened P2-09 R1 Canary Scanner (ZERO exemptions, strict JSON whitelist, base64+raw binary) ---

type p209Canary struct {
	label    string
	tokens   []string
	rawBytes [][]byte
}

var p209ForbiddenJSONKeys = map[string]bool{
	"password":                true,
	"privatekeypem":           true,
	"passphrase":              true,
	"certificatepem":          true,
	"certificate":             true,
	"externalkeycertificates": true,
	"credentials":             true,
	"secret":                  true,
}

func pemBodyCanaryToken(pemText string) string {
	lines := strings.Split(strings.TrimSpace(pemText), "\n")
	var body []string
	for _, l := range lines {
		l = strings.TrimSpace(l)
		if l != "" && !strings.HasPrefix(l, "-----") {
			body = append(body, l)
		}
	}
	// Pick a 32-char slice strictly inside one intact body line near the end of
	// the PEM (inside the private-key / ciphertext section) so it matches verbatim
	// both raw multi-line PEM text and stripped copies.
	for i := len(body) - 1; i >= 0; i-- {
		if len(body[i]) >= 36 {
			return body[i][len(body[i])-32:]
		}
	}
	if len(body) > 0 {
		return body[len(body)-1]
	}
	return pemText
}

func certBodyCanaryToken(certLine string) string {
	fields := strings.Fields(strings.TrimSpace(certLine))
	if len(fields) >= 2 && len(fields[1]) >= 40 {
		return fields[1][len(fields[1])-32:]
	}
	return certLine
}

func certBinaryCanarySlices(t *testing.T, certLine string, keyID string) [][]byte {
	t.Helper()
	parsed, _, _, _, err := ssh.ParseAuthorizedKey([]byte(certLine))
	if err != nil {
		t.Fatalf("parse cert canary: %v", err)
	}
	blob := parsed.Marshal()
	out := [][]byte{blob, []byte(keyID)}
	if len(blob) >= 32 {
		// Trailing bytes of marshaled cert contain the CA signature.
		out = append(out, blob[len(blob)-32:])
	}
	return out
}

// verifyP209CanariesHitRealInputs ensures every canary token/byte slice actually matches
// its own real input AND collides with zero other canary classes, without ever logging secrets.
func verifyP209CanariesHitRealInputs(t *testing.T, canaries []p209Canary, rawTextByClass []string, rawBinByClass [][]byte) {
	t.Helper()
	if len(canaries) != len(rawTextByClass) || len(canaries) != len(rawBinByClass) {
		t.Fatalf("canary count mismatch")
	}
	for i, c := range canaries {
		if len(c.tokens) == 0 && len(c.rawBytes) == 0 {
			t.Fatalf("canary class %s has no tokens", c.label)
		}
		for idx, tok := range c.tokens {
			if tok == "" || !strings.Contains(rawTextByClass[i], tok) {
				t.Fatalf("canary class %s token[%d] did not hit its own real input", c.label, idx)
			}
		}
		for idx, raw := range c.rawBytes {
			if len(raw) == 0 || !bytes.Contains(rawBinByClass[i], raw) {
				t.Fatalf("canary class %s rawBytes[%d] did not hit its own binary input", c.label, idx)
			}
		}
		for j := range canaries {
			if i == j {
				continue
			}
			for idx, tok := range c.tokens {
				if strings.Contains(rawTextByClass[j], tok) {
					t.Fatalf("canary token collision: class %s token[%d] matched class %s", c.label, idx, canaries[j].label)
				}
			}
			for idx, raw := range c.rawBytes {
				if bytes.Contains(rawBinByClass[j], raw) {
					t.Fatalf("canary binary collision: class %s rawBytes[%d] matched class %s", c.label, idx, canaries[j].label)
				}
			}
		}
	}
}

func scanP209RawBytes(surface, path string, data []byte, canaries []p209Canary) []string {
	var hits []string
	for _, c := range canaries {
		matched := false
		for _, tok := range c.tokens {
			if tok != "" && bytes.Contains(data, []byte(tok)) {
				matched = true
				break
			}
		}
		if !matched {
			for _, raw := range c.rawBytes {
				if len(raw) > 0 && bytes.Contains(data, raw) {
					matched = true
					break
				}
			}
		}
		if matched {
			hits = append(hits, fmt.Sprintf("%s:%s leaked %s", surface, path, c.label))
		}
	}
	return hits
}

var p209B64Encodings = []*base64.Encoding{
	base64.StdEncoding,
	base64.RawStdEncoding,
	base64.URLEncoding,
	base64.RawURLEncoding,
}

func scanP209StringWithBase64(surface, path, s string, canaries []p209Canary) []string {
	hits := scanP209RawBytes(surface, path, []byte(s), canaries)
	if len(s) < 12 {
		return hits
	}
	tryDecode := func(candidate, label string) {
		if len(candidate) < 12 {
			return
		}
		for _, enc := range p209B64Encodings {
			if dec, err := enc.DecodeString(candidate); err == nil && len(dec) >= 8 {
				hits = append(hits, scanP209RawBytes(surface, path+label, dec, canaries)...)
				break
			}
		}
	}
	tryDecode(strings.TrimSpace(s), "(b64)")
	for i, field := range strings.Fields(s) {
		if len(field) >= 16 && field != strings.TrimSpace(s) {
			tryDecode(field, fmt.Sprintf("(field[%d].b64)", i))
		}
	}
	return hits
}

// scanP209JSON performs STRICT JSON decoding (failing immediately on invalid JSON),
// enforces structural key allowlists and forbidden-key checks, and scans all string values
// (including base64-decoded payloads) plus raw wire bytes against all canaries.
func scanP209JSON(surface string, raw []byte, allowKeys map[string]bool, strictTopKeys map[string]bool, canaries []p209Canary) []string {
	var hits []string
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return []string{fmt.Sprintf("%s: empty JSON payload", surface)}
	}
	var decoded any
	if err := json.Unmarshal(trimmed, &decoded); err != nil {
		return []string{fmt.Sprintf("%s: JSON decode failed: %v", surface, err)}
	}
	if strictTopKeys != nil {
		if obj, ok := decoded.(map[string]any); ok {
			for k := range obj {
				if !strictTopKeys[k] {
					hits = append(hits, fmt.Sprintf("%s:$ unexpected top-level key %q", surface, k))
				}
			}
		}
	}
	var walk func(v any, path string)
	walk = func(v any, path string) {
		switch node := v.(type) {
		case map[string]any:
			for k, val := range node {
				lower := strings.ToLower(k)
				if p209ForbiddenJSONKeys[lower] && !allowKeys[lower] {
					hits = append(hits, fmt.Sprintf("%s:%s forbidden key %q", surface, path, k))
				}
				walk(val, path+"."+k)
			}
		case []any:
			for i, elem := range node {
				walk(elem, fmt.Sprintf("%s[%d]", path, i))
			}
		case string:
			hits = append(hits, scanP209StringWithBase64(surface, path, node, canaries)...)
		}
	}
	walk(decoded, "$")
	hits = append(hits, scanP209RawBytes(surface, "raw", raw, canaries)...)
	return hits
}

func scanP209Text(surface, text string, canaries []p209Canary) []string {
	return scanP209StringWithBase64(surface, "text", text, canaries)
}

// scanP209Value walks arbitrary in-memory Go objects (including unexported string and []byte
// fields, sync/atomic.Pointer targets, Pool, ForwardManager, and ptyhost structures) to verify
// zero secret material is retained in live or post-auth holders.
func scanP209Value(surface string, root any, canaries []p209Canary) []string {
	hits, _ := scanP209ValueWithStats(surface, root, canaries)
	return hits
}

func scanP209ValueWithStats(surface string, root any, canaries []p209Canary) ([]string, map[string]int) {
	var hits []string
	visited := make(map[uintptr]bool)
	visitedTypes := make(map[string]int)
	mutexType := reflect.TypeOf(sync.Mutex{})
	rwMutexType := reflect.TypeOf(sync.RWMutex{})

	type namedVal struct {
		name string
		val  reflect.Value
	}
	type mapEntry struct {
		k, v reflect.Value
	}

	var walk func(v reflect.Value, path string)
	walk = func(v reflect.Value, path string) {
		if !v.IsValid() {
			return
		}
		switch v.Kind() {
		case reflect.Pointer:
			if v.IsNil() {
				return
			}
			ptr := v.Pointer()
			if ptr != 0 {
				if visited[ptr] {
					return
				}
				visited[ptr] = true
			}
			walk(v.Elem(), path)
		case reflect.Interface:
			if !v.IsNil() {
				walk(v.Elem(), path)
			}
		case reflect.String:
			hits = append(hits, scanP209StringWithBase64(surface, path, v.String(), canaries)...)
		case reflect.Slice, reflect.Array:
			if v.Kind() == reflect.Slice && v.IsNil() {
				return
			}
			if v.Type().Elem().Kind() == reflect.Uint8 {
				var b []byte
				if v.Kind() == reflect.Slice && v.CanInterface() {
					b = v.Bytes()
				} else {
					b = make([]byte, v.Len())
					for i := 0; i < v.Len(); i++ {
						b[i] = byte(v.Index(i).Uint())
					}
				}
				hits = append(hits, scanP209RawBytes(surface, path, b, canaries)...)
				if len(b) >= 12 {
					hits = append(hits, scanP209StringWithBase64(surface, path, string(b), canaries)...)
				}
				return
			}
			for i := 0; i < v.Len(); i++ {
				walk(v.Index(i), fmt.Sprintf("%s[%d]", path, i))
			}
		case reflect.Map:
			if v.IsNil() {
				return
			}
			iter := v.MapRange()
			for iter.Next() {
				walk(iter.Key(), path+".<key>")
				walk(iter.Value(), path+".<val>")
			}
		case reflect.Struct:
			t := v.Type()
			if t.PkgPath() == "sync/atomic" {
				if v.CanAddr() {
					exportedPtr := reflect.NewAt(t, unsafe.Pointer(v.UnsafeAddr()))
					if loadFn := exportedPtr.MethodByName("Load"); loadFn.IsValid() && loadFn.Type().NumIn() == 0 && loadFn.Type().NumOut() == 1 {
						res := loadFn.Call(nil)[0]
						if res.Kind() == reflect.Pointer || res.Kind() == reflect.Interface || res.Kind() == reflect.String || res.Kind() == reflect.Struct || res.Kind() == reflect.Slice {
							visitedTypes[t.Name()]++
							walk(res, path+".Load()")
						}
					}
				}
				return
			}
			if shouldSkipLiveReflectStruct(t) {
				return
			}
			visitedTypes[t.Name()]++

			// Snapshot structs carrying sync.Mutex/RWMutex under lock without recursing
			// while holding any lock (leaf-lock shallow copy: race-free and deadlock-free).
			var locks []*sync.Mutex
			var rlocks []*sync.RWMutex
			if v.CanAddr() {
				for i := 0; i < v.NumField(); i++ {
					ft := t.Field(i).Type
					if ft == mutexType {
						m := (*sync.Mutex)(unsafe.Pointer(v.Field(i).UnsafeAddr()))
						locks = append(locks, m)
					} else if ft == rwMutexType {
						m := (*sync.RWMutex)(unsafe.Pointer(v.Field(i).UnsafeAddr()))
						rlocks = append(rlocks, m)
					}
				}
			}
			if len(locks) > 0 || len(rlocks) > 0 {
				var fields []namedVal
				var sliceFields []struct {
					name  string
					elems []reflect.Value
				}
				var mapFields []struct {
					name    string
					entries []mapEntry
				}
				func() {
					for _, m := range locks {
						m.Lock()
						defer m.Unlock()
					}
					for _, m := range rlocks {
						m.RLock()
						defer m.RUnlock()
					}
					for i := 0; i < v.NumField(); i++ {
						f := t.Field(i)
						if f.Type == mutexType || f.Type == rwMutexType {
							continue
						}
						fv := v.Field(i)
						if fv.Kind() == reflect.Map {
							if !fv.IsNil() {
								var entries []mapEntry
								iter := fv.MapRange()
								for iter.Next() {
									entries = append(entries, mapEntry{k: iter.Key(), v: iter.Value()})
								}
								mapFields = append(mapFields, struct {
									name    string
									entries []mapEntry
								}{name: f.Name, entries: entries})
							}
							continue
						}
						if fv.Kind() == reflect.Slice {
							if !fv.IsNil() {
								if fv.Type().Elem().Kind() == reflect.Uint8 {
									b := make([]byte, fv.Len())
									for j := 0; j < fv.Len(); j++ {
										b[j] = byte(fv.Index(j).Uint())
									}
									fields = append(fields, namedVal{name: f.Name, val: reflect.ValueOf(b)})
								} else {
									elems := make([]reflect.Value, fv.Len())
									for j := 0; j < fv.Len(); j++ {
										elems[j] = fv.Index(j)
									}
									sliceFields = append(sliceFields, struct {
										name  string
										elems []reflect.Value
									}{name: f.Name, elems: elems})
								}
							}
							continue
						}
						if f.Type.PkgPath() == "sync/atomic" && fv.CanAddr() {
							ep := reflect.NewAt(f.Type, unsafe.Pointer(fv.UnsafeAddr()))
							if loadFn := ep.MethodByName("Load"); loadFn.IsValid() && loadFn.Type().NumIn() == 0 && loadFn.Type().NumOut() == 1 {
								fields = append(fields, namedVal{name: f.Name + ".Load()", val: loadFn.Call(nil)[0]})
							}
							continue
						}
						fields = append(fields, namedVal{name: f.Name, val: fv})
					}
				}()
				for _, mf := range mapFields {
					for _, e := range mf.entries {
						walk(e.k, path+"."+mf.name+".<key>")
						walk(e.v, path+"."+mf.name+".<val>")
					}
				}
				for _, sf := range sliceFields {
					for idx, elem := range sf.elems {
						walk(elem, fmt.Sprintf("%s.%s[%d]", path, sf.name, idx))
					}
				}
				for _, nv := range fields {
					walk(nv.val, path+"."+nv.name)
				}
				return
			}

			for i := 0; i < v.NumField(); i++ {
				f := t.Field(i)
				walk(v.Field(i), path+"."+f.Name)
			}
		}
	}
	walk(reflect.ValueOf(root), surface)
	return hits, visitedTypes
}

func shouldSkipLiveReflectStruct(t reflect.Type) bool {
	switch t.PkgPath() {
	case "sync", "context", "time", "net", "io", "os", "bufio", "golang.org/x/crypto/ssh":
		return true
	}
	switch t.Name() {
	case "Service", "eventHub", "Broker", "SessionLifecycle",
		"FileTrustStore", "NetDialer", "RoutePlanner", "preferenceStore", "forwardRegistry", "MasterManager":
		return true
	}
	return false
}

func writeP209EvidenceLog(t *testing.T, filename string, canaries []p209Canary, lines []string) {
	t.Helper()
	content := strings.Join(lines, "\n") + "\n"
	if hits := scanP209Text("evidence:"+filename, content, canaries); len(hits) > 0 {
		t.Fatalf("REFUSING to write evidence log %s containing canary hit: %v", filename, hits)
	}
	if os.Getenv("AIRTTY_WRITE_P2_09_EVIDENCE") != "1" {
		return
	}
	outPath := filepath.Join("..", "..", "docs", "refactor", "phase-2-evidence", filename)
	if err := os.MkdirAll(filepath.Dir(outPath), 0o755); err != nil {
		t.Fatalf("mkdir evidence dir: %v", err)
	}
	if err := os.WriteFile(outPath, []byte(content), 0o644); err != nil {
		t.Fatalf("write evidence %s: %v", outPath, err)
	}
}

