package sshcore

import (
	"context"
	"errors"
	"net"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

func TestScopeLogoutInterruptsUnansweredForward(t *testing.T) {
	p, server, req, opts, _ := cp2PasswordPool(t)
	opts.Identity.AccountScope, opts.Identity.AccountGeneration = "logout", 3
	req.CredentialRevision = "a"
	first := mustAcquire(t, p, req, opts)
	defer first.Release()
	req.CredentialRevision = "b"
	second := mustAcquire(t, p, req, opts)
	defer second.Release()
	defer server.dropAllConnections()
	requested := make(chan struct{}, 1)
	server.mu.Lock()
	server.unansweredForward = requested
	server.mu.Unlock()
	result := make(chan error, 1)
	go func() {
		_, err := first.Client().Listen("tcp", "127.0.0.1:0")
		result <- err
	}()
	select {
	case <-requested:
	case err := <-result:
		t.Fatal("listen returned before request", err)
	case <-time.After(2 * time.Second):
		t.Fatal("no tcpip-forward request")
	}
	done := make(chan int, 1)
	go func() { done <- p.DisconnectAccount("logout", 3) }()
	select {
	case n := <-done:
		if n != 2 || first.IsAlive() || second.IsAlive() {
			t.Fatalf("logout left old transports open, disconnected %d", n)
		}
	case <-time.After(time.Second):
		t.Fatal("logout blocked by tcpip-forward")
	}
	select {
	case err := <-result:
		if !errors.Is(err, ErrScopeInvalidated) {
			t.Fatal("listen after logout", err)
		}
	case <-time.After(time.Second):
		t.Fatal("listen did not exit")
	}
}

func TestScopeDisconnectDuringDial(t *testing.T) {
	p, _, r, o, _ := cp2PasswordPool(t)
	r.CredentialRevision = "v1"
	entered, release := make(chan struct{}), make(chan struct{})
	dial := o.Transport
	o.Transport = func(ctx context.Context, a string, h TransportHint) (net.Conn, error) {
		close(entered)
		<-release
		return dial(ctx, a, h)
	}
	result := make(chan error, 1)
	go func() {
		pc, err := p.Authenticate(context.Background(), r, o)
		if pc != nil {
			pc.Release()
		}
		result <- err
	}()
	<-entered
	p.Disconnect(r.ServerID)
	close(release)
	if err := <-result; err == nil || p.ActiveCount() != 0 {
		t.Fatalf("late commit: %v, active=%d", err, p.ActiveCount())
	}
}

func TestScopeTrustChangesDuringHandshake(t *testing.T) {
	p, _, r, o, _ := cp2PasswordPool(t)
	rev := uint64(1)
	o.Identity.Trust = func(int) TrustIdentity { return TrustIdentity{Revision: rev} }
	o.HostKeyCallback = func(context.Context, HostKeyCheckInfo) error { rev++; return nil }
	pc, err := p.Authenticate(context.Background(), r, o)
	if pc != nil {
		pc.Release()
	}
	if err == nil || errors.Is(err, context.Canceled) || p.ActiveCount() != 0 {
		t.Fatalf("trust changed: %v, active=%d", err, p.ActiveCount())
	}
}

// Done is evaluated by join's wait select after the participant is registered.
type scopeWait struct {
	context.Context
	joined chan struct{}
	once   sync.Once
}

func (w *scopeWait) Done() <-chan struct{} {
	w.once.Do(func() { close(w.joined) })
	return w.Context.Done()
}

type scopeResult struct {
	pc  *PooledClient
	err error
}

func scopeDial(ctx context.Context, p *Pool, r ConnectionRequest, o DialOptions, id AuthIdentity) <-chan scopeResult {
	result := make(chan scopeResult, 1)
	go func() {
		var pc *PooledClient
		var err error
		if id.IsZero() {
			pc, err = p.Authenticate(ctx, r, o)
		} else {
			pc, err = p.Recover(ctx, id, TransportChain{}, r, o)
		}
		result <- scopeResult{pc, err}
	}()
	return result
}
func scopeBarrier(o *DialOptions) (<-chan context.Context, chan struct{}) {
	entered := make(chan context.Context, 2)
	resume := make(chan struct{})
	dial := o.Transport
	o.Transport = func(ctx context.Context, a string, h TransportHint) (net.Conn, error) {
		entered <- ctx
		<-resume
		return dial(ctx, a, h)
	}
	return entered, resume
}

func TestScopeParticipants(t *testing.T) {
	p, srv, r, o, _ := cp2PasswordPool(t)
	r.CredentialRevision = "r"
	entered, resume := scopeBarrier(&o)
	ctx, cancel := context.WithCancel(context.Background())
	first := scopeDial(ctx, p, r, o, AuthIdentity{})
	dial := <-entered
	w := &scopeWait{Context: context.Background(), joined: make(chan struct{})}
	r.PreferredLocale = "fr"
	r.TimeoutSeconds = 77
	second := scopeDial(w, p, r, o, AuthIdentity{})
	<-w.joined
	cancel()
	if x := <-first; !errors.Is(x.err, context.Canceled) || dial.Err() != nil {
		t.Fatalf("participant cancellation %v, dial %v", x.err, dial.Err())
	}
	close(resume)
	x := <-second
	if x.err != nil {
		t.Fatal(x.err)
	}
	defer x.pc.Release()
	reused := mustAcquire(t, p, r, o)
	defer reused.Release()
	if reused.entry != x.pc.entry || srv.authSuccessCount.Load() != 1 {
		t.Fatal("did not coalesce")
	}
}

func TestScopeLastRecoveryLeaves(t *testing.T) {
	p, _, r, o, _ := cp2PasswordPool(t)
	r.CredentialRevision = "r"
	old := mustAcquire(t, p, r, o)
	id := old.Identity()
	old.Invalidate()
	ctx, cancel := context.WithCancel(context.Background())
	entered, resume := scopeBarrier(&o)
	result := scopeDial(ctx, p, r, o, id)
	dial := <-entered
	p.mu.Lock()
	f := p.scopes[id.epoch.key].flight
	p.mu.Unlock()
	cancel()
	if x := <-result; !errors.Is(x.err, context.Canceled) {
		t.Fatal(x.err)
	}
	<-dial.Done()
	close(resume)
	<-f.done
	if p.ActiveCount() != 0 || f.entry != nil {
		t.Fatal("abandoned recovery published")
	}
}

func TestScopeMixedRecovery(t *testing.T) {
	for _, recoveryFirst := range []bool{false, true} {
		p := NewPool()
		defer p.Close()
		v := newMemNet()
		srv := r1PasswordServer(t, v, "a", "b")
		r := ConnectionRequest{ServerID: "m", Host: srv.host, Port: srv.port, Username: "ops", CredentialRevision: "r", AuthMethod: "password"}
		o := r1Opts(v, nil, "")
		o = fixtureCredentials(o, fixturePassword("a"))
		old := mustAcquire(t, p, r, o)
		id := old.Identity()
		old.Invalidate()
		o = fixtureCredentials(o, fixturePassword("b"))
		entered, resume := scopeBarrier(&o)
		var a, b AuthIdentity
		if recoveryFirst {
			a = id
		} else {
			b = id
		}
		first := scopeDial(context.Background(), p, r, o, a)
		<-entered
		w := &scopeWait{Context: context.Background(), joined: make(chan struct{})}
		second := scopeDial(w, p, r, o, b)
		<-w.joined
		close(resume)
		fresh, recovered := <-first, <-second
		if recoveryFirst {
			fresh, recovered = recovered, fresh
		}
		if fresh.err != nil || recovered.pc != nil || !errors.Is(recovered.err, ErrAuthRequired) || srv.total() != 2 {
			t.Fatalf("recoveryFirst=%v new=%v recovery=%v attempts=%d", recoveryFirst, fresh.err, recovered.err, srv.total())
		}
		defer fresh.pc.Release()
		if pc, err := p.Recover(context.Background(), fresh.pc.Identity(), TransportChain{}, r, o); err != nil || pc.entry != fresh.pc.entry || len(pc.AuthenticationResults()) != 0 {
			t.Fatalf("same identity: %v", err)
		} else {
			pc.Release()
		}
	}
}

func TestScopeKeyDimensions(t *testing.T) {
	p, _, r, o, _ := cp2PasswordPool(t)
	r.CredentialRevision = "r"
	key := func(r ConnectionRequest, i IdentityContext) ConnKey {
		d, err := DeclareAuth(r, i)
		if err != nil {
			t.Fatal(err)
		}
		return connectionKey(d, r, i)
	}
	base := key(r, o.Identity)
	for _, i := range []IdentityContext{{ReuseDomain: "cli"}, {AccountScope: "other"}, {AccountGeneration: 1}, {EffectiveEngine: "openssh"}, {EffectiveRoutePolicy: "relay"}, {QuickConnectActionID: "q"}, {Trust: func(int) TrustIdentity { return TrustIdentity{Revision: 2} }}} {
		if key(r, i) == base {
			t.Fatal("identity dimension missing")
		}
	}
	for _, change := range []func(*ConnectionRequest){
		func(r *ConnectionRequest) { r.ServerID = "other" }, func(r *ConnectionRequest) { r.CredentialRevision = "v2" }, func(r *ConnectionRequest) { r.SSHConfigAlias = "alias" }, func(r *ConnectionRequest) { r.AuthMethod = "automatic" }, func(r *ConnectionRequest) { r.EgressMode = proto.EgressBypassStrict }, func(r *ConnectionRequest) { r.AllowPublicDNSFallback = true },
	} {
		other := r
		change(&other)
		if key(other, o.Identity) == base {
			t.Fatal("endpoint dimension missing")
		}
	}
	r.TimeoutSeconds = 51
	r.PreferredLocale = "ja"
	r.PersistentSessionName = "x"
	if key(r, o.Identity) != base {
		t.Fatal("session parameter in key")
	}
	pc := mustAcquire(t, p, r, o)
	p.Retire(base)
	if p.ActiveCount() != 1 {
		t.Fatal("retired active transport closed")
	}
	pc.Release()
	if p.ActiveCount() != 0 {
		t.Fatal("retired idle transport kept")
	}
}

type scopeClose func()

func (c scopeClose) Close() error { c(); return nil }
func TestScopeLateBusinessCommit(t *testing.T) {
	p, _, r, o, _ := cp2PasswordPool(t)
	r.CredentialRevision = "r"
	owner, err := p.BeginBusiness(r, o)
	if err != nil {
		t.Fatal(err)
	}
	o.Owner = owner
	pc := mustAcquire(t, p, r, o)
	defer pc.Release()
	old := pc.Identity()
	closed := 0
	resource := scopeClose(func() { p.ActiveCount(); closed++ })
	if err := owner.Register(resource); err != nil {
		t.Fatal(err)
	}
	entered, resume := make(chan struct{}), make(chan struct{})
	result := make(chan error, 1)
	go func() { close(entered); <-resume; result <- pc.Register(resource) }()
	<-entered
	p.Disconnect(r.ServerID)
	close(resume)
	if err := <-result; !errors.Is(err, ErrScopeInvalidated) || closed != 2 {
		t.Fatalf("late resource %v closed=%d", err, closed)
	}
	o.Owner = nil
	next := mustAcquire(t, p, r, o)
	defer next.Release()
	if _, err := p.Recover(context.Background(), old, TransportChain{}, r, o); !errors.Is(err, ErrScopeInvalidated) {
		t.Fatal("old generation recovered", err)
	}
}

func TestScopeJumpDisconnect(t *testing.T) {
	p, _, r, o, _ := cp2PasswordPool(t)
	r.JumpChain = []JumpConfig{{ID: "outer", Host: "jump", Port: 22, Username: "ops", CredentialRevision: "j"}}
	r.CredentialRevision = "r"
	entered, resume := scopeBarrier(&o)
	x := scopeDial(context.Background(), p, r, o, AuthIdentity{})
	<-entered
	p.Disconnect("outer")
	close(resume)
	if result := <-x; !errors.Is(result.err, ErrScopeInvalidated) || p.ActiveCount() != 0 {
		t.Fatal(result.err)
	}
}

func TestScopeDormantInvalidation(t *testing.T) {
	for _, kind := range []string{"record", "trust", "account", "pool"} {
		p, _, r, o, _ := cp2PasswordPool(t)
		r.CredentialRevision = "v1"
		pc := mustAcquire(t, p, r, o)
		id := pc.Identity()
		pc.Invalidate()
		switch kind {
		case "record":
			p.Disconnect(r.ServerID)
		case "trust":
			p.DisconnectTrust(r.Host, r.Port)
		case "account":
			p.DisconnectAccount("", 0)
		case "pool":
			p.Close()
		}
		o.Transport = func(context.Context, string, TransportHint) (net.Conn, error) {
			t.Errorf("%s redial", kind)
			return nil, ErrInvalidRequest
		}
		if _, err := p.Recover(context.Background(), id, TransportChain{}, r, o); !errors.Is(err, ErrScopeInvalidated) && !errors.Is(err, errPoolClosed) {
			t.Fatalf("%s: %v", kind, err)
		}
	}
}

func TestScopeJumpCascade(t *testing.T) {
	p, _, r, o, v := cp2PasswordPool(t)
	j := startTestSSHServer(t, v, "jump", "jp", "", nil)
	host, port := j.addr()
	r.JumpChain = []JumpConfig{{ID: "outer", Host: host, Port: port, Username: "jump", AuthMethod: "password", CredentialRevision: "j"}}
	r.CredentialRevision = "r"
	o = fixtureCredentials(o, fixturePassword("jp"), fixturePassword("pw"))
	a := mustAcquire(t, p, r, o)
	defer a.Release()
	r.ServerID = "b"
	b := mustAcquire(t, p, r, o)
	defer b.Release()
	if p.ActiveCount() != 3 || j.authSuccessCount.Load() != 1 {
		t.Fatal("prefix not shared")
	}
	p.Disconnect("b")
	if p.ActiveCount() != 2 || !a.IsAlive() {
		t.Fatal("target disconnect closed prefix")
	}
	p.Disconnect("outer")
	if p.ActiveCount() != 0 || a.IsAlive() {
		t.Fatal("jump disconnect missed target")
	}
}

func TestExternalScopeLifetime(t *testing.T) {
	p, _, r, o, _ := cp2PasswordPool(t)
	r.CredentialRevision = "v1"
	begin := func() *BusinessOwner {
		b, err := p.BeginBusiness(r, o)
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	first := begin()
	scope, gen, err := first.ExternalScope()
	if err != nil {
		t.Fatal(err)
	}
	first.Close()
	second := begin()
	shared, next, err := second.ExternalScope()
	if err != nil || shared != scope || next != gen || scope.Err() != nil {
		t.Fatal("lost dormant master")
	}
	p.Retire(second.Key())
	if scope.Err() != nil {
		t.Fatal("retire interrupted active owner")
	}
	second.Close()
	if scope.Err() == nil {
		t.Fatal("retired master survived last owner")
	}
	third := begin()
	fresh, next, err := third.ExternalScope()
	if err != nil || next == gen || fresh.Err() != nil {
		t.Fatal("reused retired generation")
	}
	third.Close()
	p.Disconnect(r.ServerID)
	if fresh.Err() == nil {
		t.Fatal("dormant master survived disconnect")
	}
}
