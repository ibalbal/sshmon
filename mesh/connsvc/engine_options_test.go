package connsvc

import (
	"context"
	"errors"
	"net"
	"net/http"
	"reflect"
	"slices"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
)

type engineOptionsTestConfig func(context.Context, string, string) (conn.SSHConfigResult, error)

func (f engineOptionsTestConfig) Resolve(ctx context.Context, host, username string) (conn.SSHConfigResult, error) {
	return f(ctx, host, username)
}

func TestHTTPEngineOptionsGoldenWithoutDialOrDNS(t *testing.T) {
	const golden = "q48/engine-options"
	req := httpGolden[conn.EngineOptionsRequest](t, golden+".request")
	caps := conn.PlatformCaps{OpenSSH: true}
	lookups, dnsCalls, dialCalls := 0, 0, 0
	config := engineOptionsTestConfig(func(_ context.Context, host, username string) (conn.SSHConfigResult, error) {
		lookups++
		if host != req.Target.SSHConfigAlias || username != req.Target.Username {
			t.Fatalf("config lookup = (%q, %q), want alias and username from golden", host, username)
		}
		return conn.SSHConfigResult{GSSAPIAuthentication: true}, nil
	})
	s := newHTTPContractService(t, Hooks{
		Caps: caps, SSHConfig: config,
		DialTCP: func(context.Context, string, string, bypass.DialOptions) (net.Conn, bypass.Bound, error) {
			dialCalls++
			return nil, bypass.Bound{}, errors.New("engine options must not dial")
		},
	})
	s.planner = conn.NewPlanner(conn.PlannerConfig{
		Caps: caps, SSHConfig: config,
		ResolveIP: func(context.Context, string) ([]net.IP, error) {
			dnsCalls++
			return []net.IP{net.IPv4(192, 168, 0, 1)}, nil
		},
	})
	res := requestHTTPGolden(t, s, http.MethodPost, "engine-options", golden)
	got := assertHTTPGolden[conn.EngineOptions](t, res, http.StatusOK, golden)
	if want := httpGolden[conn.EngineOptions](t, golden+".response"); !reflect.DeepEqual(got, want) {
		t.Fatalf("engine options = %+v, want %+v", got, want)
	}
	if lookups != 1 || dnsCalls != 0 || dialCalls != 0 {
		t.Fatalf("engine options invoked %d config lookups, %d DNS resolutions, %d dials", lookups, dnsCalls, dialCalls)
	}
	if _, err := s.planner.Plan(context.Background(), req.Target); err != nil || dnsCalls != 1 {
		t.Fatalf("routing should use the DNS spy once: DNS calls = %d, err = %v", dnsCalls, err)
	}
}

func TestHTTPEngineOptionsRejectsInvalidRequest(t *testing.T) {
	s := newHTTPContractService(t, Hooks{})
	for _, raw := range []string{
		`{}`,
		`{"target":{"host":"example.test","username":"tester","engine":"unknown"}}`,
		`{"target":{"host":"example.test","username":"tester","engine":null}}`,
		`{"target":{"host":"example.test","username":"tester","Engine":"auto"}}`,
	} {
		res := requestHTTP(t, s, http.MethodPost, "engine-options", []byte(raw))
		assertHTTPAPIError(t, res, http.StatusBadRequest, conn.ErrCodeInvalidRequest)
	}
	res := requestHTTP(t, s, http.MethodGet, "engine-options", nil)
	assertHTTPAPIError(t, res, http.StatusMethodNotAllowed, conn.ErrCodeInvalidRequest)
}

func TestHTTPEngineSelectionErrors(t *testing.T) {
	s := newHTTPContractService(t, Hooks{SSHConfig: streamOpenSSHResolver{}})
	for _, tc := range []struct {
		name  string
		error conn.ErrorCode
		body  string
	}{
		{"openssh-required", conn.ErrCodeOpenSSHRequired, `{"target":{"host":"example.test","username":"tester","sshConfigAlias":"enterprise","engine":"sshcore"},"kind":"pty"}`},
		{"openssh-unsupported", conn.ErrCodeOpenSSHUnsupported, `{"target":{"host":"example.test","username":"tester","engine":"openssh"},"kind":"pty"}`},
		{"mesh-peer", conn.ErrCodeInvalidRequest, `{"target":{"peerNodeId":"peer-example","peerService":"peer","engine":"sshcore"},"kind":"pty"}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			res := requestHTTP(t, s, http.MethodPost, "ticket", []byte(tc.body))
			got := assertHTTPAPIError(t, res, http.StatusBadRequest, tc.error)
			want := httpGolden[conn.APIError](t, "q48/error."+tc.name)
			if got.Retryable || got.Stage != conn.StageRoute || len(got.EngineReasons()) == 0 ||
				!slices.Equal(got.EngineReasons(), want.EngineReasons()) {
				t.Fatalf("ticket engine error = %s, want %v", res.Body, want)
			}
		})
	}
}
