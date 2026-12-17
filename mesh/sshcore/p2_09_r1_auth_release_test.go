package sshcore

import (
	"context"
	"net"
	"reflect"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func TestP209R1S3AuthCallbacksRevokedAfterCleanupAndWhileLive(t *testing.T) {
	const passCanary = "S3_LIVE_PASS_CANARY_8472"
	_, pub, pemStr := generateTestKey(t, "S3_PASSPHRASE_CANARY_1934")

	// 1. After the scheduler's cleanup(), its candidates must no longer yield secrets/signers.
	spec := authSpec{
		Host:          "192.0.2.50",
		Port:          22,
		Username:      "ops",
		AuthMethod:    "automatic",
		Password:      passCanary,
		PrivateKeyPEM: pemStr,
		Passphrase:    "S3_PASSPHRASE_CANARY_1934",
	}
	sched, cleanup, err := buildAuthScheduler(context.Background(), spec, nil, "", nil)
	if err != nil {
		t.Fatalf("buildAuthScheduler: %v", err)
	}
	cleanup()
	// Scan methods slice + try invoking them via x/crypto/ssh handshake against a server that records what is sent!
	vnet := newMemNet()
	var sawPassword bool
	var sawPubKey bool
	hostSigner, _, _ := generateTestKey(t, "")
	ln, err := vnet.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		raw, aerr := ln.Accept()
		if aerr != nil {
			return
		}
		defer raw.Close()
		cfg := &ssh.ServerConfig{
			PasswordCallback: func(_ ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
				if string(pass) == passCanary {
					sawPassword = true
				}
				return nil, ErrAuthFailed
			},
			PublicKeyCallback: func(_ ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
				if string(key.Marshal()) == string(pub.Marshal()) {
					sawPubKey = true
				}
				return nil, ErrAuthFailed
			},
		}
		cfg.AddHostKey(hostSigner)
		_, _, _, _ = ssh.NewServerConn(raw, cfg)
	}()
	c, err := vnet.Dial(context.Background(), ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	_, _, _, _ = ssh.NewClientConn(c, ln.Addr().String(), &ssh.ClientConfig{
		User:            "ops",
		AuthCallback:    sched.next,
		HostKeyCallback: ssh.InsecureIgnoreHostKey(),
		Timeout:         2 * time.Second,
	})
	_ = c.Close()
	if sawPassword || sawPubKey {
		t.Fatalf("revoked auth callbacks still yielded secrets after cleanup(): sawPassword=%v sawPubKey=%v", sawPassword, sawPubKey)
	}
}

func TestP209R1S3HandshakeCancelWaitsForWorkerCompletion(t *testing.T) {
	// Custom net.Conn where Read only unblocks 80ms AFTER Close() is called, proving
	// handshakeSSH waits for the ssh.NewClientConn worker goroutine before returning.
	closed := make(chan struct{})
	var closeOnce sync.Once
	var workerUnblocked atomicBool
	conn := &delayedCloseConn{
		closed: closed,
		onClose: func() {
			closeOnce.Do(func() { close(closed) })
		},
		onReadReturn: func() {
			workerUnblocked.Store(true)
		},
	}

	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		time.Sleep(20 * time.Millisecond)
		cancel()
	}()

	attempt := newAuthAttempt(ctx)
	sched, _, serr := newEndpointScheduler(attempt, authSpec{Host: "192.0.2.99", Port: 22, Username: "ops", AuthMethod: "password", Password: "cancel-secret"}, nil, "", nil)
	if serr != nil {
		t.Fatal(serr)
	}
	_, _, _, err := handshakeSSH(ctx, attempt, conn, "192.0.2.99:22", "ops", sched, ssh.InsecureIgnoreHostKey(), 2*time.Second, false)
	if err == nil {
		t.Fatal("expected cancelled handshake error")
	}
	if !workerUnblocked.Load() {
		t.Fatalf("handshakeSSH returned on cancel BEFORE ssh.NewClientConn worker goroutine exited")
	}
	if n := sched.remaining(); n != 0 {
		t.Fatalf("handshakeSSH left %d authentication candidates after the handshake returned", n)
	}
}

type atomicBool struct {
	mu sync.Mutex
	v  bool
}

func (b *atomicBool) Store(v bool) { b.mu.Lock(); b.v = v; b.mu.Unlock() }
func (b *atomicBool) Load() bool   { b.mu.Lock(); defer b.mu.Unlock(); return b.v }

type delayedCloseConn struct {
	closed       chan struct{}
	onClose      func()
	onReadReturn func()
}

func (c *delayedCloseConn) Read([]byte) (int, error) {
	<-c.closed
	time.Sleep(80 * time.Millisecond)
	c.onReadReturn()
	return 0, net.ErrClosed
}
func (c *delayedCloseConn) Write(p []byte) (int, error) { return len(p), nil }
func (c *delayedCloseConn) Close() error                { c.onClose(); return nil }
func (c *delayedCloseConn) LocalAddr() net.Addr {
	return &net.TCPAddr{IP: net.ParseIP("127.0.0.1"), Port: 1}
}
func (c *delayedCloseConn) RemoteAddr() net.Addr {
	return &net.TCPAddr{IP: net.ParseIP("192.0.2.99"), Port: 22}
}
func (c *delayedCloseConn) SetDeadline(time.Time) error { return nil }
func (c *delayedCloseConn) SetReadDeadline(time.Time) error {
	return nil
}
func (c *delayedCloseConn) SetWriteDeadline(time.Time) error {
	return nil
}

func TestP209R1D1PooledClientHoldsNoConnectionRequestType(t *testing.T) {
	reqType := reflect.TypeOf(ConnectionRequest{})
	jumpType := reflect.TypeOf(JumpConfig{})
	visited := make(map[reflect.Type]bool)
	var check func(rt reflect.Type, path string)
	check = func(rt reflect.Type, path string) {
		for rt.Kind() == reflect.Pointer || rt.Kind() == reflect.Slice || rt.Kind() == reflect.Array {
			rt = rt.Elem()
		}
		if rt == reqType || rt == jumpType {
			t.Errorf("long-lived type retains forbidden auth-input type %s at %s", rt.String(), path)
			return
		}
		if rt.Kind() == reflect.Map {
			check(rt.Key(), path+".<key>")
			check(rt.Elem(), path+".<val>")
			return
		}
		if rt.Kind() != reflect.Struct || visited[rt] {
			return
		}
		visited[rt] = true
		for i := 0; i < rt.NumField(); i++ {
			f := rt.Field(i)
			check(f.Type, path+"."+f.Name)
		}
	}
	check(reflect.TypeOf(PooledClient{}), "PooledClient")
	check(reflect.TypeOf(serverForwards{}), "serverForwards")
}
