package netd

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

const hostSSHRevision = "2b9f3c1e-6d4a-4e8b-9a7c-5f1e0d2c3b4a"

func hostSSHHeaders() http.Header {
	h := make(http.Header)
	h.Set("AirTTY-Instance", "host-ssh-test")
	return h
}

func declareHostSSHClient(t *testing.T, handler http.Handler) {
	t.Helper()
	headers := hostSSHHeaders()
	headers.Set("AirTTY-Client", "app")
	connControlJSONWithHeader(t, handler, http.MethodGet, "hello", nil, headers, http.StatusOK, nil)
}

// connControlJSONWithHeader is connControlJSON with explicit request headers.
func connControlJSONWithHeader(t *testing.T, handler http.Handler, method, path string, body any, header http.Header, status int, out any) {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		data, err := json.Marshal(body)
		if err != nil {
			t.Fatal(err)
		}
		buf.Write(data)
	}
	req := controlTestRequest(method, "/v1/conn/"+path, &buf)
	for k, v := range header {
		req.Header[k] = append([]string(nil), v...)
	}
	res := httptest.NewRecorder()
	handler.ServeHTTP(res, req)
	if res.Code != status {
		t.Fatalf("%s %s = %d, want %d (%s)", method, path, res.Code, status, res.Body)
	}
	if out != nil {
		if err := json.Unmarshal(res.Body.Bytes(), out); err != nil {
			t.Fatalf("decode %s: %v", path, err)
		}
	}
}
