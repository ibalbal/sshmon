package sshcore

import (
	"errors"
	"testing"
	"testing/synctest"
)

func TestShortForwardResourcesReleased(t *testing.T) {
	p, _, r, o, network := cp2PasswordPool(t)
	pc := mustAcquire(t, p, r, o)
	defer pc.Release()
	addr := startEchoServer(t, network, "")
	for i := 0; i < 10000; i++ {
		c, err := pc.Client().Dial("tcp", addr)
		if err != nil {
			t.Fatal(err)
		}
		c.Close()
	}
	s, err := pc.Client().NewSession()
	if err != nil {
		t.Fatal(err)
	}
	s.Close()
	p.mu.Lock()
	defer p.mu.Unlock()
	if n := len(pc.owner.resources); n != 0 {
		t.Fatalf("closed resources retained: %d", n)
	}
}

func TestStartupPinSealsBeforeWaiting(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p := NewPool()
		defer p.Close()
		o, err := p.BeginBusiness(ConnectionRequest{ServerID: "pin", Host: "example.org", Port: 22, Username: "user"}, DialOptions{})
		if err != nil {
			t.Fatal(err)
		}
		closed := false
		if err = o.Register(scopeClose(func() { closed = true })); err != nil {
			t.Fatal(err)
		}
		if err = o.Enter(); err != nil {
			t.Fatal(err)
		}
		done := make(chan struct{})
		go func() { p.Invalidate(o.Key()); close(done) }()
		synctest.Wait()
		if closed || o.Context().Err() == nil {
			t.Fatal("must cancel before Exit but close only after Exit")
		}
		if err = o.Enter(); !errors.Is(err, ErrScopeInvalidated) {
			t.Fatal("admitted after seal", err)
		}
		o.Exit()
		<-done
		if !closed || o.Context().Err() == nil {
			t.Fatal("invalidation did not close owner")
		}
	})
}
