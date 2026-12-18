package conn

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func TestPlannerSSHConfigResolution(t *testing.T) {
	// Empty SSHConfigAlias must NEVER invoke SSHConfigResolver (P1-00 §8 Q19).
	stub := &stubSSHConfigResolver{result: SSHConfigResult{Hostname: "wrong.example", ProxyCommand: "evil"}}
	plan, err := NewPlanner(PlannerConfig{SSHConfig: stub}).Plan(context.Background(), ConnectionTarget{Host: "203.0.113.5", Username: "alice"})
	if err != nil || stub.calls != 0 || plan.Target.Host != "203.0.113.5" || plan.Target.Port != 22 {
		t.Fatalf("calls=%d plan=%+v err=%v", stub.calls, plan, err)
	}

	// Non-empty alias merges missing fields.
	stubMerge := &stubSSHConfigResolver{
		result: SSHConfigResult{
			Hostname:      "10.9.8.7",
			Port:          2222,
			User:          "ops",
			IdentityFiles: []string{"~/.ssh/id_ops"},
			IdentityAgent: "/tmp/ops-agent.sock",
		},
	}
	plannerMerge := NewPlanner(PlannerConfig{SSHConfig: stubMerge})
	plan, err = plannerMerge.Plan(context.Background(), ConnectionTarget{SSHConfigAlias: "prod"})
	if err != nil {
		t.Fatalf("merge error: %v", err)
	}
	if stubMerge.calls != 1 || stubMerge.lastHost != "prod" || stubMerge.lastUser != "" {
		t.Fatalf("unexpected resolver invocation: calls=%d host=%q user=%q", stubMerge.calls, stubMerge.lastHost, stubMerge.lastUser)
	}
	if plan.Target.Host != "10.9.8.7" || plan.Target.Port != 2222 || plan.Target.Username != "ops" ||
		!reflect.DeepEqual(plan.Target.IdentityFiles, []string{"~/.ssh/id_ops"}) ||
		plan.Target.IdentityAgent != "/tmp/ops-agent.sock" || plan.Candidates[0].Kind != proto.RouteLAN {
		t.Fatalf("unexpected merged plan: %+v", plan)
	}

	// Explicit ConnectionTarget fields override ssh -G values.
	plan, err = plannerMerge.Plan(context.Background(), ConnectionTarget{
		SSHConfigAlias: "prod",
		Host:           "203.0.113.8",
		Port:           2200,
		Username:       "explicit",
		IdentityFiles:  []string{"~/.ssh/id_explicit"},
		IdentityAgent:  "none",
	})
	if err != nil {
		t.Fatalf("override error: %v", err)
	}
	if plan.Target.Host != "203.0.113.8" || plan.Target.Port != 2200 || plan.Target.Username != "explicit" ||
		!reflect.DeepEqual(plan.Target.IdentityFiles, []string{"~/.ssh/id_explicit"}) ||
		plan.Target.IdentityAgent != "none" {
		t.Fatalf("explicit fields were overwritten: %+v", plan.Target)
	}

	// Explicit PrivateKeyPath or InlineIdentity(privateKey) suppresses merging ssh -G IdentityFiles.
	for _, tgt := range []ConnectionTarget{
		{SSHConfigAlias: "prod", PrivateKeyPath: "~/.ssh/id_custom"},
		{SSHConfigAlias: "prod", InlineIdentity: &InlineIdentity{Kind: InlineIdentityPrivateKey, KeyType: "ssh-ed25519", PublicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"}},
	} {
		if plan, err = plannerMerge.Plan(context.Background(), tgt); err != nil || len(plan.Target.IdentityFiles) != 0 {
			t.Fatalf("expected empty IdentityFiles, got files=%v err=%v", plan.Target.IdentityFiles, err)
		}
	}

	// Alias allows empty username even when ssh -G omits User; port defaults to 22.
	plan, err = NewPlanner(PlannerConfig{SSHConfig: &stubSSHConfigResolver{result: SSHConfigResult{Hostname: "203.0.113.9"}}}).
		Plan(context.Background(), ConnectionTarget{SSHConfigAlias: "nouser"})
	if err != nil || plan.Target.Port != 22 || plan.Target.Username != "" {
		t.Fatalf("got port=%d user=%q err=%v", plan.Target.Port, plan.Target.Username, err)
	}

	// Resolver error is wrapped and returned.
	wantErr := errors.New("ssh -G failed")
	if _, err := NewPlanner(PlannerConfig{SSHConfig: &stubSSHConfigResolver{err: wantErr}}).
		Plan(context.Background(), ConnectionTarget{SSHConfigAlias: "broken"}); !errors.Is(err, wantErr) {
		t.Fatalf("err = %v, want %v", err, wantErr)
	}
}

func TestParseSSHConfigOutput(t *testing.T) {
	raw := strings.Join([]string{
		"# comment line",
		"",
		"HostName 10.20.30.40\r",
		"hostname ignored-second.example",
		"PORT\t2222",
		"port 99999",
		"User deploy",
		"ProxyCommand ssh -W %h:%p bastion",
		"proxyjump alice@jump1:22,jump2",
		"IdentityFile ~/.ssh/id_ed25519",
		"identityfile none",
		"IDENTITYFILE ~/.ssh/id_rsa",
		"identityfile ~/.ssh/id_ed25519",
		"identityfile   ",
		"IdentityAgent none",
		"SecurityKeyProvider /usr/local/lib/libsk.dylib",
		"PKCS11Provider /usr/lib/opensc-pkcs11.so",
		"GSSAPIAuthentication YES",
		"gssapiauthentication no",
		"barekeyword",
	}, "\n")

	got := ParseSSHConfigOutput(raw)
	want := SSHConfigResult{
		Hostname:             "10.20.30.40",
		Port:                 2222,
		User:                 "deploy",
		ProxyCommand:         "ssh -W %h:%p bastion",
		ProxyJump:            "alice@jump1:22,jump2",
		IdentityFiles:        []string{"~/.ssh/id_ed25519", "~/.ssh/id_rsa"},
		IdentityAgent:        "none",
		SecurityKeyProvider:  "/usr/local/lib/libsk.dylib",
		PKCS11Provider:       "/usr/lib/opensc-pkcs11.so",
		GSSAPIAuthentication: true,
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %+v, want %+v", got, want)
	}
	if res := ParseSSHConfigOutput("gssapiauthentication true\nport notanumber\n"); !res.GSSAPIAuthentication || res.Port != 0 {
		t.Fatalf("unexpected parse result: %+v", res)
	}
	if res := ParseSSHConfigOutput("gssapiauthentication no\ngssapiauthentication yes\n"); res.GSSAPIAuthentication {
		t.Fatal("expected first-match gssapiauthentication=no to win")
	}
}

func TestOpenSSHConfigResolverValidation(t *testing.T) {
	r := NewOpenSSHConfigResolver()
	r.run = func(context.Context, string, []string) (string, error) {
		t.Fatal("runner must not be called for invalid input")
		return "", nil
	}

	bad := []struct{ host, user string }{
		{"", ""},
		{"   ", ""},
		{"-oProxyCommand=evil", ""},
		{"  -v", ""},
		{"host\nname", ""},
		{"host\rname", ""},
		{"host\x00name", ""},
		{"good.example", "-l"},
		{"good.example", "alice\nbob"},
		{"good.example", "alice\x00"},
	}
	for _, tc := range bad {
		if _, err := r.Resolve(context.Background(), tc.host, tc.user); !errors.Is(err, ErrInvalidTarget) {
			t.Fatalf("Resolve(%q, %q) err = %v, want ErrInvalidTarget", tc.host, tc.user, err)
		}
	}

	cancelled, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := r.Resolve(cancelled, "good.example", "alice"); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled ctx err = %v, want context.Canceled", err)
	}
}

func TestOpenSSHConfigResolverCacheHitExpiryEviction(t *testing.T) {
	now := time.Date(2026, 12, 8, 9, 0, 0, 0, time.UTC)
	var calls int
	var lastArgs []string
	var failNext bool

	r := NewOpenSSHConfigResolver(
		WithSSHBinary("/fake/ssh"),
		WithSSHConfigCacheTTL(30*time.Second),
		WithSSHConfigCacheCapacity(2),
	)
	r.now = func() time.Time { return now }
	r.run = func(_ context.Context, binary string, args []string) (string, error) {
		if binary != "/fake/ssh" {
			return "", fmt.Errorf("unexpected binary %q", binary)
		}
		calls++
		lastArgs = append([]string(nil), args...)
		if failNext {
			failNext = false
			return "", errors.New("boom")
		}
		target := args[len(args)-1]
		return fmt.Sprintf("hostname %s.internal\nidentityfile ~/.ssh/id_%s\n", target, target), nil
	}

	res1, err := r.Resolve(context.Background(), "alpha", "")
	if err != nil || !reflect.DeepEqual(lastArgs, []string{"-G", "--", "alpha"}) || calls != 1 || res1.Hostname != "alpha.internal" {
		t.Fatalf("alpha miss: calls=%d args=%v res=%+v err=%v", calls, lastArgs, res1, err)
	}

	// Returned slice mutation must not corrupt cached entry.
	res1.IdentityFiles[0] = "tampered"
	if hit, err := r.Resolve(context.Background(), "alpha", ""); err != nil || calls != 1 || hit.IdentityFiles[0] != "~/.ssh/id_alpha" {
		t.Fatalf("alpha hit: calls=%d hit=%+v err=%v", calls, hit, err)
	}

	now = now.Add(time.Second)
	if _, err := r.Resolve(context.Background(), "beta", "alice"); err != nil || !reflect.DeepEqual(lastArgs, []string{"-G", "-l", "alice", "--", "beta"}) || calls != 2 {
		t.Fatalf("beta miss: calls=%d args=%v err=%v", calls, lastArgs, err)
	}

	// Inserting "gamma" evicts oldest ("alpha"); "beta" remains cached.
	now = now.Add(time.Second)
	if _, err := r.Resolve(context.Background(), "gamma", ""); err != nil || calls != 3 {
		t.Fatalf("gamma miss: calls=%d err=%v", calls, err)
	}
	if _, err := r.Resolve(context.Background(), "beta", "alice"); err != nil || calls != 3 {
		t.Fatalf("beta should hit cache: calls=%d err=%v", calls, err)
	}
	if _, err := r.Resolve(context.Background(), "alpha", ""); err != nil || calls != 4 {
		t.Fatalf("alpha should have been evicted: calls=%d err=%v", calls, err)
	}

	// TTL expiry triggers fresh lookup.
	now = now.Add(31 * time.Second)
	if _, err := r.Resolve(context.Background(), "alpha", ""); err != nil || calls != 5 {
		t.Fatalf("alpha should expire: calls=%d err=%v", calls, err)
	}

	// Errors are not cached.
	failNext = true
	if _, err := r.Resolve(context.Background(), "delta", ""); err == nil {
		t.Fatal("expected error for delta")
	}
	if _, err := r.Resolve(context.Background(), "delta", ""); err != nil || calls != 7 {
		t.Fatalf("retry delta: calls=%d err=%v", calls, err)
	}

	// Key separator avoids user@host collisions.
	rSep := NewOpenSSHConfigResolver()
	var sepCalls int
	rSep.run = func(_ context.Context, _ string, args []string) (string, error) {
		sepCalls++
		return "hostname " + args[len(args)-1] + "\n", nil
	}
	_, _ = rSep.Resolve(context.Background(), "c", "a@b")
	_, _ = rSep.Resolve(context.Background(), "b@c", "a")
	if sepCalls != 2 {
		t.Fatalf("cache keys collided: sepCalls=%d", sepCalls)
	}

	// TTL <= 0 disables caching.
	rNoCache := NewOpenSSHConfigResolver(WithSSHConfigCacheTTL(0))
	var noCacheCalls int
	rNoCache.run = func(context.Context, string, []string) (string, error) {
		noCacheCalls++
		return "hostname h\n", nil
	}
	_, _ = rNoCache.Resolve(context.Background(), "h", "")
	_, _ = rNoCache.Resolve(context.Background(), "h", "")
	if noCacheCalls != 2 {
		t.Fatalf("expected caching disabled, calls=%d", noCacheCalls)
	}
}

func TestOpenSSHConfigResolverExecFakeBinary(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fixture requires POSIX /bin/sh")
	}
	script := filepath.Join(t.TempDir(), "fake-ssh")
	body := `#!/bin/sh
echo "stderr noise" >&2
case "$*" in
  *failhost*) exit 2 ;;
  *slowhost*) exec sleep 5 ;;
  *bighost*)
    echo "hostname big.example"
    i=0
    while [ "$i" -lt 200 ]; do
      echo "sendenv XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX"
      i=$((i + 1))
    done
    echo "proxycommand should-be-truncated"
    ;;
  *)
    echo "hostname 192.0.2.55"
    echo "port 2200"
    echo "user ops"
    ;;
esac
`
	if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
		t.Fatalf("write fake ssh: %v", err)
	}

	r := NewOpenSSHConfigResolver(
		WithSSHBinary(script),
		WithSSHConfigTimeout(10*time.Second),
		WithSSHConfigOutputLimit(256),
		WithSSHConfigCacheTTL(0),
	)
	res, err := r.Resolve(context.Background(), "okhost", "alice")
	if err != nil || res.Hostname != "192.0.2.55" || res.Port != 2200 || res.User != "ops" {
		t.Fatalf("okhost: res=%+v err=%v", res, err)
	}
	big, err := r.Resolve(context.Background(), "bighost", "")
	if err != nil || big.Hostname != "big.example" || big.ProxyCommand != "" {
		t.Fatalf("bighost truncation failed: res=%+v err=%v", big, err)
	}
	if _, err := r.Resolve(context.Background(), "failhost", ""); err == nil {
		t.Fatal("expected error for non-zero exit")
	}
	slowR := NewOpenSSHConfigResolver(
		WithSSHBinary(script),
		WithSSHConfigTimeout(150*time.Millisecond),
		WithSSHConfigCacheTTL(0),
	)
	if _, err := slowR.Resolve(context.Background(), "slowhost", ""); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("slowhost err = %v, want context.DeadlineExceeded", err)
	}
}

func TestOpenSSHConfigResolverConcurrent(t *testing.T) {
	r := NewOpenSSHConfigResolver(WithSSHConfigCacheCapacity(8))
	var ran atomic.Int32
	r.run = func(_ context.Context, _ string, args []string) (string, error) {
		ran.Add(1)
		return "hostname " + args[len(args)-1] + "\nidentityfile ~/.ssh/id_ed25519\n", nil
	}

	var wg sync.WaitGroup
	for g := range 16 {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for i := range 20 {
				host := fmt.Sprintf("host-%d", (id+i)%12)
				res, err := r.Resolve(context.Background(), host, "alice")
				if err != nil || res.Hostname != host {
					t.Errorf("Resolve(%s) = %+v, err=%v", host, res, err)
					return
				}
				res.IdentityFiles[0] = "mutated"
			}
		}(g)
	}
	wg.Wait()
	if ran.Load() == 0 {
		t.Fatal("expected runner to execute")
	}
}
