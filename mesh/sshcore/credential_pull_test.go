package sshcore

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"golang.org/x/crypto/ssh"
	"os"
	"reflect"
	"slices"
	"testing"
	"time"
)

func TestPullNoMaterialInRequest(t *testing.T) {
	for _, v := range []any{ConnectionRequest{}, JumpConfig{}, ExternalKeySpec{}} {
		for _, field := range []string{"Password", "PrivateKeyPEM", "CertificatePEM", "Passphrase", "Certificate"} {
			if _, ok := reflect.TypeOf(v).FieldByName(field); ok {
				t.Errorf("%T retains %s", v, field)
			}
		}
	}
}
func TestPullCertificateReplacement(t *testing.T) {
	ca, pub, _ := generateTestKey(t, "")
	for _, companion := range []bool{false, true} {
		name := t.TempDir() + "/id"
		r := ConnectionRequest{ServerID: "s", Host: "h", Username: "u", CredentialRevision: "r"}
		if companion {
			r.PrivateKeyPath = name
			name += "-cert.pub"
		} else {
			r.CertificatePath = name
		}
		declare := func() AuthDeclaration {
			_, line := rw1UserCert(t, ca, pub, "ops")
			if err := os.WriteFile(name, []byte(line), 0600); err != nil {
				t.Fatal(err)
			}
			d, err := DeclareAuth(r, IdentityContext{})
			if err != nil {
				t.Fatal(err)
			}
			return d
		}
		if declare().Equal(declare()) {
			t.Errorf("replacement not declared, companion=%v", companion)
		}
	}
}

func TestPullPerEndpoint(t *testing.T) {
	v := newMemNet()
	jump := startTestSSHServer(t, v, "jump", "jp", "", nil)
	jh, jp := jump.addr()
	end := startTestSSHServer(t, v, "ops", "pw", "", nil)
	h, port := end.addr()
	r := ConnectionRequest{ServerID: "target", Host: h, Port: port, Username: "ops", AuthMethod: "automatic", RequireInlinePrivateKey: true, CredentialRevision: "end-v", JumpChain: []JumpConfig{{ID: "j", Host: jh, Port: jp, Username: "jump", AuthMethod: "password", CredentialRevision: "j-v"}}}
	p := NewPool()
	defer p.Close()
	o := r1Opts(v, nil, "")
	var calls []CredentialRequest
	o.CredentialSource = CredentialSourceFunc(func(ctx context.Context, q CredentialRequest) (CredentialResult, error) {
		if d, ok := ctx.Deadline(); !ok || time.Until(d) > 5*time.Second {
			t.Error("missing silent deadline")
		}
		calls = append(calls, q)
		if q.Need != NeedPassword {
			return CredentialResult{Status: CredentialUnavailable}, nil
		}
		return CredentialResult{Status: CredentialAvailable, PromptID: q.RecordID, Password: []string{"jp", "pw"}[q.Index]}, nil
	})
	pc := mustAcquire(t, p, r, o)
	defer pc.Release()
	reused := mustAcquire(t, p, r, o)
	defer reused.Release()
	if len(calls) != 2 || len(reused.AuthenticationResults()) != 0 {
		t.Fatal(calls)
	}
	for i, q := range calls {
		if q.Index != i || q.RecordID != []string{"j", "target"}[i] || q.Role != []string{"transit", "target"}[i] || q.CredentialRevision != []string{"j-v", "end-v"}[i] || q.ServerID != "target" || q.Host != []string{jh, h}[i] || q.Port != []int{jp, port}[i] {
			t.Fatal(q)
		}
		if got := pc.AuthenticationResults()[i]; got.PromptID != q.RecordID || !got.PasswordAccepted {
			t.Fatal(got)
		}
	}
}

func TestPullEncryptedKey(t *testing.T) {
	for _, pass := range []string{"", "secret"} {
		_, pub, pem := generateTestKey(t, pass)
		v := newMemNet()
		end := startTestSSHServer(t, v, "ops", "", "", pub)
		h, port := end.addr()
		r := ConnectionRequest{ServerID: "s", Host: h, Port: port, Username: "ops", AuthMethod: "privateKey", IdentityAgent: "none", RequireInlinePrivateKey: true, ExpectedPublicKey: string(ssh.MarshalAuthorizedKey(pub))}
		p := NewPool()
		defer p.Close()
		o := r1Opts(v, nil, "")
		var calls []CredentialNeed
		o.CredentialSource = CredentialSourceFunc(func(_ context.Context, q CredentialRequest) (CredentialResult, error) {
			calls = append(calls, q.Need)
			return CredentialResult{Status: CredentialAvailable, PrivateKeyPEM: pem, Passphrase: pass}, nil
		})
		pc := mustAcquire(t, p, r, o)
		pc.Release()
		want := []CredentialNeed{NeedPrivateKey}
		if pass != "" {
			want = append(want, NeedPassphrase)
		}
		if !slices.Equal(calls, want) {
			t.Fatalf("got %v want %v", calls, want)
		}
	}
}

func TestPullStatusAndRevocation(t *testing.T) {
	for status, want := range map[CredentialStatus]error{CredentialStale: ErrConfigChanged, CredentialCancelled: ErrPromptCancelled, CredentialUnavailable: ErrCredentialsRequired, CredentialMissing: nil, "invalid": ErrCredentialsRequired} {
		n := 0
		p := &credentialPull{source: CredentialSourceFunc(func(context.Context, CredentialRequest) (CredentialResult, error) {
			n++
			return CredentialResult{Status: status, Password: "secret"}, nil
		})}
		for range 2 {
			res, err := p.get(context.Background(), NeedPassword)
			if !errors.Is(err, want) || res.Password != "" {
				t.Errorf("%s: %v", status, err)
			}
		}
		if n != 1 {
			t.Fatal(n)
		}
		p.clear()
	}
	entered, resume := make(chan struct{}), make(chan struct{})
	p := &credentialPull{source: CredentialSourceFunc(func(context.Context, CredentialRequest) (CredentialResult, error) {
		close(entered)
		<-resume
		return CredentialResult{Status: CredentialAvailable, Password: "secret"}, nil
	})}
	done := make(chan error, 1)
	go func() { _, err := p.get(context.Background(), NeedPassword); done <- err }()
	<-entered
	p.clear()
	close(resume)
	if err := <-done; !errors.Is(err, ErrAttemptAborted) || p.calls != nil || p.source != nil {
		t.Fatal("late credential retained")
	}
	r := CredentialResult{Password: "secret"}
	if _, err := json.Marshal(r); err == nil || fmt.Sprint(r) != "<redacted>" {
		t.Fatal("credential disclosure")
	}
}

func TestPullTransitCertificate(t *testing.T) {
	e := endpointIdentity{certFP: "A", factors: []authFactor{{method: "publickey", certFP: "B", keyFP: "same"}}}
	if transitCertificatesAgree([]endpointIdentity{e}) {
		t.Fatal("different certificate accepted")
	}
	e.certFP = ""
	e.fileCerts = []string{"A"}
	e.certPath = "fixed"
	if transitCertificatesAgree([]endpointIdentity{e}) {
		t.Fatal("different external certificate accepted")
	}
	e.factors[0].certFP = "A"
	if !transitCertificatesAgree([]endpointIdentity{e}) {
		t.Fatal("matching certificate rejected")
	}
}
