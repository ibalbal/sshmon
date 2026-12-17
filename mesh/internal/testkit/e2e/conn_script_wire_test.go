//go:build darwin || linux

package e2e

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

// Exercise the script's reader with the real frame encoder and shared JSON
// goldens. Deliberately invalid sequences cannot be produced by a healthy netd.
func testScriptWire(t *testing.T) {
	golden := func(name string) []byte {
		data, err := os.ReadFile(filepath.Join("../../../conn/testdata/contract", name+".json"))
		if err != nil {
			t.Fatal(err)
		}
		return data
	}
	missing := golden("p2-09/hello.response.providerMissing")
	hello := golden("p2-11/hello.response")
	for _, tc := range []struct {
		name    string
		frames  []byte
		failure string
	}{
		{"upgradeRequired", nil, "upgradeRequired"},
		{"accepted", []byte{4}, ""},
		{"retired-frame-first", []byte{5, 4}, "expected initial exec RouteInfo"},
		{"retired-frame-after-route", []byte{4, 5}, "unexpected exec frame"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			const jumpPassword = "fixture-jump-secret"
			chain := `[{"id":"bastion-outer","host":"192.0.2.20","port":22,"username":"jump","authMethod":"password","password":"` + jumpPassword + `"}]`
			if tc.frames == nil {
				// A parse attempt before the capability gate would fail here.
				chain = "invalid JSON"
			}
			var tickets atomic.Int32
			prompts := make(chan conn.CredentialPrompt, 1)
			answers := make(chan struct{}, 1)
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set(proto.ControlInstanceHeader, "epoch-1")
				switch r.URL.Path {
				case proto.ControlHelloPath:
					if r.Header.Get(proto.ControlClientHeader) != "cli/e2e" || r.Header.Get(proto.ControlInstanceHeader) == "" {
						t.Error("script hello must declare a CLI instance")
					}
					if tc.frames == nil {
						w.Write(missing)
					} else {
						w.Write(hello)
					}
				case "/v1/conn/plan":
					var target conn.ConnectionTarget
					d := json.NewDecoder(r.Body)
					d.DisallowUnknownFields()
					if tc.frames == nil || d.Decode(&target) != nil || len(target.JumpChain) != 1 || conn.ValidateCredentialRevisions(target) != nil {
						t.Error("plan received invalid target or was called before upgrade")
					}
					fmt.Fprint(w, `{"candidates":[{"engine":"sshcore"}]}`)
				case "/v1/conn/events":
					if r.URL.Query().Get("provider") != "1" || r.Header.Get(proto.ControlInstanceHeader) == "" {
						t.Error("invalid provider")
					}
					w.Header().Set("Content-Type", "text/event-stream")
					w.Header().Set("AirTTY-Event-Epoch", "epoch-1")
					w.(http.Flusher).Flush()
					select {
					case prompt := <-prompts:
						data, err := json.Marshal(prompt)
						if err != nil {
							t.Error(err)
							return
						}
						fmt.Fprintf(w, "event: prompt\ndata: %s\n\n", data)
						w.(http.Flusher).Flush()
						<-r.Context().Done()
					case <-r.Context().Done():
					}
				case "/v1/conn/prompts/jump":
					var answer conn.PromptRespondRequest
					if json.NewDecoder(r.Body).Decode(&answer) != nil || answer.Result != "available" || answer.Password != jumpPassword || r.Header.Get(proto.ControlInstanceHeader) == "" {
						t.Error("invalid transit credential response")
					}
					w.WriteHeader(http.StatusNoContent)
					answers <- struct{}{}
				case "/v1/conn/ticket":
					tickets.Add(1)
					var req conn.TicketRequest
					d := json.NewDecoder(r.Body)
					d.DisallowUnknownFields()
					if d.Decode(&req) != nil || conn.ValidateCredentialRevisions(req.Target) != nil || req.Exec == nil || len(req.Target.JumpChain) != 1 || req.RequestID == "" {
						t.Error("invalid ticket declaration")
						w.WriteHeader(http.StatusBadRequest)
						return
					}
					if tc.failure == "" {
						hop := req.Target.JumpChain[0]
						prompts <- conn.CredentialPrompt{Kind: "credential", PromptID: "jump", ServerID: req.Target.ServerID, RequestIDs: []string{req.RequestID}, Endpoint: conn.ProviderEndpoint{Role: "transit", RecordID: hop.ID}, CredentialRevision: hop.CredentialRevision, Need: []string{"password"}}
						select {
						case <-answers:
						case <-r.Context().Done():
							t.Error("no transit credential response")
							return
						}
					}
					marker := strings.TrimPrefix(req.Exec.Command, "echo ")
					fmt.Fprintf(w, `{"sessionId":"fixture","ticket":%q}`, marker)
				case "/v1/conn/stream/exec":
					wire, rw, err := w.(http.Hijacker).Hijack()
					if err != nil {
						t.Error(err)
						return
					}
					defer wire.Close()
					fmt.Fprint(rw, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: sshmon-bridge\r\nAirTTY-Instance: epoch-1\r\n\r\n")
					frames := frame.NewWriter(rw)
					for _, kind := range tc.frames {
						if kind == 5 {
							frames.WriteFrame(kind, []byte("{}"))
						} else {
							frames.WriteFrame(kind, []byte(`{"kind":"jump","engine":"sshcore","via":["192.0.2.20:22"]}`))
						}
					}
					frames.WriteData([]byte(r.URL.Query().Get("ticket") + "\n"))
					frames.WriteExit(0)
					if err := rw.Flush(); err != nil {
						t.Error(err)
					}
				case "/v1/conn/sessions/fixture/close":
					fmt.Fprint(w, `{"closed":true}`)
				default:
					t.Errorf("unexpected path %s", r.URL.Path)
				}
			}))
			defer server.Close()
			ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
			defer cancel()
			cmd := exec.CommandContext(ctx, filepath.Join(os.Getenv("AIRTTY_E2E_SELFTEST_SCRIPTS"), "conn-jump.sh"))
			cmd.Env = slices.DeleteFunc(os.Environ(), func(entry string) bool { return strings.HasPrefix(entry, "AIRTTY_E2E_") })
			cmd.Env = append(cmd.Env, "AIRTTY_E2E_CONTROL_SOCKET="+server.Listener.Addr().String(), "AIRTTY_E2E_CONTROL_TOKEN=fixture-token",
				"AIRTTY_E2E_HOST="+fixtureHost, "AIRTTY_E2E_USER=fixture", "AIRTTY_E2E_JUMP_CHAIN="+chain, "AIRTTY_E2E_PASSWORD="+fixturePassword)
			output, err := cmd.CombinedOutput()
			if bytes.Contains(output, []byte(fixturePassword)) || bytes.Contains(output, []byte(jumpPassword)) {
				t.Fatal("script leaked credentials")
			}
			if tc.failure == "" {
				if err != nil || !bytes.HasSuffix(output, []byte("PASS\n")) {
					t.Fatalf("jump script: %v, %s", err, output)
				}
			} else if err == nil || !bytes.Contains(output, []byte(tc.failure)) {
				t.Fatalf("expected %q, got %v, %s", tc.failure, err, output)
			}
			want := int32(1)
			if tc.frames == nil {
				want = 0
			}
			if tickets.Load() != want {
				t.Fatalf("tickets=%d want %d", tickets.Load(), want)
			}
		})
	}
}
