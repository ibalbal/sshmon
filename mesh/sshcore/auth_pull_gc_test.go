package sshcore

import (
	"context"
	"errors"
	"net"
	"runtime"
	"strconv"
	"testing"
	"time"
	"unsafe"
	"weak"

	"golang.org/x/crypto/ssh"
)

// The source and the password's backing bytes share a single allocation.
// A cached password string alone must keep the weak pointer live, too.
type gcPassword [64]byte

func (p *gcPassword) Credential(context.Context, CredentialRequest) (CredentialResult, error) {
	return CredentialResult{Status: CredentialAvailable, Password: unsafe.String(&p[0], len(p))}, nil
}

func gcPasswordSource() (*credentialPull, weak.Pointer[gcPassword]) {
	p := new(gcPassword)
	copy(p[:], "handshake password")
	return &credentialPull{source: p}, weak.Make(p)
}

func TestPullHandshakeMaterialUnreachable(t *testing.T) {
	for _, outcome := range []string{"success", "rejected", "cancelled"} {
		t.Run(outcome, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			unblock := make(chan struct{})
			defer close(unblock)
			vnet := newMemNet()
			srv := startR1Server(t, vnet, &ssh.ServerConfig{PasswordCallback: func(_ ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
				if len(password) != 64 || string(password[:18]) != "handshake password" {
					return nil, errors.New("wrong material")
				}
				switch outcome {
				case "cancelled":
					cancel()
					<-unblock
				case "rejected":
					return nil, errors.New("rejected")
				}
				return nil, nil
			}})
			addr := net.JoinHostPort(srv.host, strconv.Itoa(srv.port))
			raw, err := vnet.Dial(ctx, addr)
			if err != nil {
				t.Fatal(err)
			}
			defer raw.Close()
			pull, ref := gcPasswordSource()
			attempt := newAuthAttempt(ctx)
			defer attempt.release(nil)
			sched, _, err := newEndpointScheduler(attempt, authSpec{AuthMethod: "password", pull: pull}, nil, "", newAuthObserver())
			if err != nil {
				t.Fatal(err)
			}
			runtime.GC()
			if ref.Value() == nil {
				t.Fatal("source not retained before handshake")
			}
			cfg := new(ssh.ClientConfig)
			client, _, _, err := handshakeSSHWithConfig(cfg, ctx, attempt, raw, addr, "user", sched, ssh.InsecureIgnoreHostKey(), 5*time.Second, false)
			if client != nil {
				defer client.Close()
			}
			switch outcome {
			case "success":
				if err != nil || client == nil {
					t.Fatalf("expected authenticated client, got %v", err)
				}
			case "rejected":
				if !errors.Is(err, ErrAuthFailed) || srv.count("password") == 0 {
					t.Fatalf("expected password rejection, got %v", err)
				}
			case "cancelled":
				if !errors.Is(err, context.Canceled) {
					t.Fatalf("expected cancellation, got %v", err)
				}
			}
			runtime.GC()
			if ref.Value() != nil {
				t.Error("password holder still reachable after handshake")
			}
			runtime.KeepAlive(client)
			runtime.KeepAlive(cfg)
			runtime.KeepAlive(sched)
			runtime.KeepAlive(pull)
		})
	}
}
