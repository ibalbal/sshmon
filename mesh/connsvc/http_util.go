package connsvc

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"reflect"
	"strings"

	"sshmon/mesh/conn"
)

const maxJSONBodyBytes = 8 << 20

func decodeJSON(w http.ResponseWriter, r *http.Request, dst any) bool {
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxJSONBodyBytes))
	defer clear(raw)
	if err != nil || !bytes.HasPrefix(bytes.TrimSpace(raw), []byte("{")) {
		writeError(w, invalidRequest("expected a JSON object"))
		return false
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil || dec.Decode(new(json.RawMessage)) != io.EOF {
		writeError(w, invalidRequest("invalid JSON request or unknown field"))
		return false
	}
	// encoding/json also matches fields case-insensitively. The wire format uses
	// exact spellings across request fields.
	if !exactJSONFields(raw, reflect.TypeOf(dst).Elem()) {
		writeError(w, invalidRequest("unknown JSON field"))
		return false
	}
	return true
}

func clearRawMessageMap(fields map[string]json.RawMessage) {
	for k, v := range fields {
		clear(v)
		delete(fields, k)
	}
}

func clearRawMessageSlice(values []json.RawMessage) {
	for i := range values {
		clear(values[i])
		values[i] = nil
	}
}

var jsonUnmarshalerType = reflect.TypeFor[json.Unmarshaler]()

func exactJSONFields(raw json.RawMessage, typ reflect.Type) bool {
	for typ.Kind() == reflect.Pointer {
		typ = typ.Elem()
	}
	if reflect.PointerTo(typ).Implements(jsonUnmarshalerType) {
		return true // The type validates its own encoding (enums, time.Time).
	}
	switch typ.Kind() {
	case reflect.Struct, reflect.Map:
		var fields map[string]json.RawMessage
		if json.Unmarshal(raw, &fields) != nil {
			return false
		}
		defer clearRawMessageMap(fields)
		for key, value := range fields {
			fieldType := jsonFieldType(typ, key)
			if fieldType == nil || !exactJSONFields(value, fieldType) {
				return false
			}
		}
	case reflect.Slice:
		if typ.Elem().Kind() == reflect.Uint8 {
			return true // encoding/json represents byte slices as base64 strings.
		}
		var values []json.RawMessage
		if json.Unmarshal(raw, &values) != nil {
			return false
		}
		defer clearRawMessageSlice(values)
		for _, value := range values {
			if !exactJSONFields(value, typ.Elem()) {
				return false
			}
		}
	}
	return true
}

func jsonFieldType(typ reflect.Type, key string) reflect.Type {
	if typ.Kind() == reflect.Map {
		return typ.Elem()
	}
	for i := range typ.NumField() {
		field := typ.Field(i)
		name, _, _ := strings.Cut(field.Tag.Get("json"), ",")
		if name == "" && field.Anonymous {
			embedded := field.Type
			for embedded.Kind() == reflect.Pointer {
				embedded = embedded.Elem()
			}
			if embedded.Kind() == reflect.Struct {
				if t := jsonFieldType(embedded, key); t != nil {
					return t
				}
				continue
			}
		}
		if field.IsExported() && (name == key || (name == "" && field.Name == key)) {
			return field.Type
		}
	}
	return nil
}

func requireNoBody(w http.ResponseWriter, r *http.Request) bool {
	if r.Body == nil {
		return true
	}
	if _, err := io.CopyN(io.Discard, r.Body, 1); err == io.EOF {
		return true
	}
	writeError(w, invalidRequest("request body is not accepted"))
	return false
}

func query(w http.ResponseWriter, r *http.Request, keys ...string) (url.Values, bool) {
	values, err := url.ParseQuery(r.URL.RawQuery)
	if err == nil {
		for key, vals := range values {
			allowed := false
			for _, want := range keys {
				allowed = allowed || key == want
			}
			if !allowed || len(vals) != 1 {
				writeError(w, invalidRequest("unknown or repeated query parameter"))
				return nil, false
			}
		}
		return values, true
	}
	writeError(w, invalidRequest("invalid query parameters"))
	return nil, false
}

func invalidRequest(message string) error {
	return conn.APIError{Code: conn.ErrCodeInvalidRequest, Message: message}
}

func sessionNotFound() error {
	return conn.APIError{Code: conn.ErrCodeSessionNotFound, Message: "session not found"}
}

func sessionTerminated() error {
	return conn.APIError{Code: conn.ErrCodeSessionTerminated, Message: "session terminated"}
}

func writeJSON(w http.ResponseWriter, status int, v any) error {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	return json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, err error, secrets ...string) {
	api := conn.ToAPIError(err, "", secrets...)
	switch {
	case errors.Is(err, conn.ErrPromptAlreadyAnswered):
		writeJSON(w, http.StatusConflict, conn.ToAPIError(invalidRequest("prompt already answered"), ""))
	case errors.Is(err, conn.ErrPromptNotFound):
		writeJSON(w, http.StatusNotFound, conn.ToAPIError(invalidRequest("prompt not found"), ""))
	case errors.Is(err, conn.ErrTrustHostChanged):
		writeJSON(w, http.StatusConflict, conn.APIError{
			Code: conn.ErrCodeHostKeyChanged, Message: "host key changed", Stage: conn.StageHostIdentity,
		})
	default:
		if api.Code == conn.ErrCodeInternal {
			api.Message = "internal connection service error"
		}
		writeJSON(w, errorStatus(api.Code), api)
	}
}

func errorStatus(code conn.ErrorCode) int {
	switch code {
	case conn.ErrCodeUpgradeRequired:
		return http.StatusPreconditionFailed
	case conn.ErrCodeHelloRequired:
		return http.StatusPreconditionRequired
	case conn.ErrCodeSessionNotFound:
		return http.StatusNotFound
	case conn.ErrCodeSessionTerminated:
		return http.StatusGone
	case conn.ErrCodeTrustReadOnly, conn.ErrCodeHostKeyChanged, conn.ErrCodeMaxSessions:
		return http.StatusConflict
	case conn.ErrCodePolicyDenied:
		return http.StatusForbidden
	case conn.ErrCodeRouteUnavailable, conn.ErrCodeUnreachable:
		return http.StatusBadGateway
	case conn.ErrCodeTimedOut:
		return http.StatusGatewayTimeout
	case conn.ErrCodeInternal:
		return http.StatusInternalServerError
	default:
		return http.StatusBadRequest
	}
}
