//go:build darwin

package connsvc

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"

	"golang.org/x/crypto/ssh"
	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/sshcore"
)

func TestOpenSSHPasswordMethodProof(t *testing.T) {
	for _, method := range []string{"none", "password"} {
		t.Run(method, func(t *testing.T) {
			var accepted atomic.Int32
			addr, key, _ := startAuxiliarySSHServerWithConfig(t, &ssh.ServerConfig{
				NoClientAuth: method == "none",
				PasswordCallback: func(_ ssh.ConnMetadata, p []byte) (*ssh.Permissions, error) {
					if string(p) != maintenanceFixturePassword {
						return nil, errors.New("bad password")
					}
					accepted.Add(1)
					return nil, nil
				},
			}, nil)
			s, _ := newOpenSSHIntegration(t, addr, Hooks{})
			target := sshFixtureTarget(addr)
			target.Engine = conn.EnginePreferOpenSSH
			target.AuthMethod = "password"
			seedSSHFixtureTrust(t, s, target, key)
			checkOpenSSHPasswordProof(t, s, target, method == "password")
			checkPasswordCount(t, &accepted, method)
		})
	}
}

func TestOpenSSHJumpPasswordMethodProof(t *testing.T) {
	_, pub, pem := generateP209Key(t, "target", "")
	path := filepath.Join(t.TempDir(), "target")
	if err := os.WriteFile(path, []byte(pem), 0600); err != nil {
		t.Fatal(err)
	}
	for _, methods := range [][]string{
		{"none"}, {"password"}, {"none", "password"}, {"password", "none"}, {"password", "password"},
	} {
		t.Run(strings.Join(methods, "-"), func(t *testing.T) {
			mem := newP209MemNet()
			dst := startP209SSHServer(t, p209SSHServerSpec{addr: "198.51.100.22:22", user: "fixture", allowedPubs: []ssh.PublicKey{pub}, mem: mem})
			s, _ := newOpenSSHIntegration(t, dst.addr, Hooks{
				DialTCP: func(ctx context.Context, _, addr string, _ bypass.DialOptions) (net.Conn, bypass.Bound, error) {
					c, err := mem.Dial(ctx, addr)
					return c, bypass.Bound{}, err
				},
			})
			target := sshFixtureTarget(dst.addr)
			target.Engine = conn.EnginePreferOpenSSH
			target.AuthMethod, target.PrivateKeyPath = "privateKey", path
			seedSSHFixtureTrust(t, s, target, dst.hostKey)
			var jumps []*p209SSHServer
			for i, method := range methods {
				id := fmt.Sprintf("jump-%d", i)
				spec := p209SSHServerSpec{addr: fmt.Sprintf("198.51.100.%d:22", 20+i), user: id, allowForward: true, mem: mem}
				// With no configured credentials the fixture enables NoClientAuth.
				if method == "password" {
					spec.password = maintenanceFixturePassword
				}
				jump := startP209SSHServer(t, spec)
				jumps = append(jumps, jump)
				hop := sshFixtureTarget(jump.addr)
				hop.ServerID, hop.Username, hop.SSHConfigAlias = id, id, ""
				seedSSHFixtureTrust(t, s, hop, jump.hostKey)
				target.JumpChain = append(target.JumpChain, conn.ConnectionHop{
					ID: id, Host: hop.Host, Port: hop.Port, Username: id, AuthMethod: "password",
				})
			}
			checkOpenSSHPasswordProof(t, s, target, !slices.Contains(methods, "none"))
			for i, jump := range jumps {
				checkPasswordCount(t, &jump.passwordAttempts, methods[i])
			}
		})
	}
}

func checkPasswordCount(t *testing.T, count *atomic.Int32, method string) {
	t.Helper()
	var want int32
	if method == "password" {
		want = 1
	}
	if got := count.Load(); got != want {
		t.Fatalf("%s: password count %d, want %d", method, got, want)
	}
}

func checkOpenSSHPasswordProof(t *testing.T, s *Service, target conn.ConnectionTarget, wantSuccess bool) {
	t.Helper()
	provider := testProviderKey(t, s)
	confirmations := make(chan conn.AuthResult, 2)
	promptIDs := make([]string, len(target.JumpChain)+1)
	var expected []conn.AuthResultEndpoint
	stop, err := s.prompts.RegisterProvider(provider, func(kind conn.SSEEventType, data []byte) bool {
		switch kind {
		case conn.SSEEventPrompt:
			var p conn.CredentialPrompt
			if json.Unmarshal(data, &p) != nil || len(p.Need) != 1 || p.Need[0] != "password" ||
				p.Endpoint.Index < 0 || p.Endpoint.Index >= len(promptIDs) || p.PromptID == "" {
				t.Error("unexpected prompt")
				return false
			}
			index := p.Endpoint.Index
			role, recordID, method := "target", target.ServerID, target.AuthMethod
			if index < len(target.JumpChain) {
				hop := target.JumpChain[index]
				role, recordID, method = "transit", hop.ID, hop.AuthMethod
			}
			if method != "password" || p.Endpoint.Role != role || p.Endpoint.RecordID != recordID || promptIDs[index] != "" || slices.Contains(promptIDs, p.PromptID) {
				t.Error("wrong or duplicate password prompt")
				return false
			}
			promptIDs[index] = p.PromptID
			expected = append(expected, conn.AuthResultEndpoint{Index: index, PasswordAccepted: true, PromptID: p.PromptID})
			go func() {
				if err := s.prompts.RespondFrom(provider, p.PromptID, conn.PromptRespondRequest{Result: sshcore.CredentialAvailable, Password: maintenanceFixturePassword}); err != nil {
					t.Error(err)
				}
			}()
		case conn.SSEEventAuthResult:
			var result conn.AuthResult
			if err := json.Unmarshal(data, &result); err != nil {
				t.Error(err)
			}
			confirmations <- result
		}
		return true
	})
	if err != nil {
		t.Fatal(err)
	}
	defer stop()
	rules := httpGolden[conn.ForwardsSyncRequest](t, "forwards.sync.request").Rules
	rules[0].BindPort = 0
	req := conn.ForwardsSyncRequest{ServerID: target.ServerID, Target: &target, Rules: rules, RequestID: maintenanceRequestID}
	resp := requestHTTP(t, s, http.MethodPost, "forwards/sync", marshalHTTPFixture(t, req))
	if !wantSuccess {
		if resp.Code == http.StatusOK {
			t.Fatal("committed an OpenSSH master without password authentication")
		}
		api := decodeHTTPContract[conn.APIError](t, resp.Body.Bytes())
		if api.Code != conn.ErrCodeAuthFailed || len(confirmations) != 0 {
			t.Fatalf("none: %d %s, confirmations %d", resp.Code, api.Code, len(confirmations))
		}
		return
	}
	if resp.Code != http.StatusOK {
		t.Fatalf("password: %d %s", resp.Code, resp.Body)
	}
	select {
	case result := <-confirmations:
		if len(confirmations) != 0 || len(expected) == 0 || !slices.Equal(result.Endpoints, expected) {
			t.Fatal("missing matching password confirmation")
		}
	default:
		t.Fatal("no password confirmation")
	}
	got := decodeHTTPContract[conn.ForwardsSyncResponse](t, resp.Body.Bytes())
	if !got.OK || len(got.Statuses) != 1 || got.Statuses[0].State != sshcore.ForwardStateActive {
		t.Fatalf("password forward: %+v", got)
	}
}
