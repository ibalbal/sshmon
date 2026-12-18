//go:build darwin

package connsvc

import (
	"io"
	"net"
	"net/http/httptest"
	"testing"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/sshcore"
)

func TestForwardReplacementDrain(t *testing.T) {
	for _, engine := range []conn.EnginePreference{conn.EnginePreferSSHCore, conn.EnginePreferOpenSSH} {
		for _, next := range []conn.EnginePreference{"invalid", "local-plan-error", conn.EnginePreferOpenSSH, conn.EnginePreferSSHCore} {
			if engine == next && engine != conn.EnginePreferSSHCore {
				continue
			}
			t.Run(string(engine)+"_"+string(next), func(t *testing.T) {
				addr, key, _ := startAuxiliarySSHServerWithHandler(t, nil)
				s, _ := newOpenSSHIntegration(t, addr, Hooks{})
				target := sshFixtureTarget(addr)
				target.SSHConfigAlias = ""
				target.Engine = engine
				target.CredentialRevision = testTargetRevision
				seedSSHFixtureTrust(t, s, target, key)
				req := conn.ForwardsSyncRequest{ServerID: target.ServerID, Target: &target, Rules: []sshcore.PortForwardRule{{ID: "echo", Enabled: true, Kind: sshcore.ForwardKindLocal, TargetHost: "127.0.0.1", TargetPort: 1234}}}
				r := httptest.NewRequest("POST", "/", nil)
				resp, err := s.syncForwards(r, "", req, false)
				if err != nil || len(resp.Statuses) != 1 || resp.Statuses[0].State != sshcore.ForwardStateActive {
					t.Fatalf("setup: %v %+v", err, resp)
				}
				address := resp.Statuses[0].BoundAddress
				stream, err := net.DialTimeout("tcp", address, 2*time.Second)
				if err != nil {
					t.Fatal(err)
				}
				defer stream.Close()
				echo := func() {
					t.Helper()
					stream.SetDeadline(time.Now().Add(3 * time.Second))
					if _, err := io.WriteString(stream, "x"); err != nil {
						t.Fatal(err)
					}
					var b [1]byte
					if _, err := io.ReadFull(stream, b[:]); err != nil || b[0] != 'x' {
						t.Fatalf("established stream: %q %v", b, err)
					}
				}
				echo()
				// A published record change may already have retired this declaration.
				state, release, e := s.forwardRules.acquire(t.Context(), target.ServerID)
				if e != nil {
					t.Fatal(e)
				}
				old := state.business.owner
				release()
				s.pool.Retire(old.Key())
				target.Engine = next
				if next == engine {
					// The fixture only accepts "none", so the password factor fails.
					target.Username, target.AuthMethod = "replacement", "password"
				}
				if next == "local-plan-error" {
					req.Target = nil
				}
				resp, err = s.syncForwards(r, "", req, false)
				if next == "invalid" || next == engine || req.Target == nil {
					if err == nil {
						t.Fatalf("expected failed replacement, got %+v", resp)
					}
					if next == engine && conn.ToAPIError(err, "").Code != conn.ErrCodeAuthFailed {
						t.Fatalf("expected authentication failure, got %v", err)
					}
					states, e := s.serverForwardStatuses(t.Context(), target.ServerID)
					if e != nil || len(states) != 1 || states[0].State != sshcore.ForwardStateError || states[0].Error == "" {
						t.Errorf("status after failed plan: %+v %v", states, e)
					}
				} else if err != nil || len(resp.Statuses) != 1 || resp.Statuses[0].State != sshcore.ForwardStateActive {
					t.Fatalf("switch: %v %+v", err, resp)
				}
				if old.Context().Err() != nil {
					t.Error("retired business was closed before stream drain")
				}
				if c, e := net.DialTimeout("tcp", address, time.Second); e == nil {
					c.Close()
					t.Error("old listener accepted a new stream")
				}
				echo()
				if next == engine {
					// Explicit shutdown must still reach this detached route.
					if _, err := s.syncForwards(r, "", conn.ForwardsSyncRequest{ServerID: target.ServerID}, false); err != nil {
						t.Fatal(err)
					}
					select {
					case <-old.Context().Done():
					case <-time.After(3 * time.Second):
						t.Fatal("explicit shutdown did not release the draining route")
					}
				}
			})
		}
	}
}
