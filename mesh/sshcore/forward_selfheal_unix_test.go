package sshcore

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

type streamLocalMockSSHD struct {
	vnet           *memNet
	listener       net.Listener
	hostSigner     ssh.Signer
	allowedPub     ssh.PublicKey
	connCount      atomic.Int32
	mu             sync.Mutex
	conns          []*ssh.ServerConn
	remoteUnixEcho map[string]string
	fwdTCPAddr     string
}

func startStreamLocalMockSSHD(t *testing.T, vnet *memNet, allowedPub ssh.PublicKey) *streamLocalMockSSHD {
	t.Helper()
	ln, err := vnet.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	hostSigner, _, _ := generateTestKey(t, "")
	s := &streamLocalMockSSHD{
		vnet:           vnet,
		listener:       ln,
		hostSigner:     hostSigner,
		allowedPub:     allowedPub,
		remoteUnixEcho: map[string]string{"/var/run/docker.sock": "DOCKER_UNIX:"},
	}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			s.connCount.Add(1)
			go s.serve(c)
		}
	}()
	t.Cleanup(func() {
		_ = ln.Close()
		s.dropAllConnections()
	})
	return s
}

func (s *streamLocalMockSSHD) addr() (string, int) {
	h, pStr, _ := net.SplitHostPort(s.listener.Addr().String())
	p, _ := strconv.Atoi(pStr)
	return h, p
}

func (s *streamLocalMockSSHD) dropAllConnections() {
	s.mu.Lock()
	conns := s.conns
	s.conns = nil
	s.mu.Unlock()
	for _, sc := range conns {
		_ = sc.Close()
	}
}

func (s *streamLocalMockSSHD) triggerRemoteUnixConnect(socketPath string, payload []byte) ([]byte, error) {
	s.mu.Lock()
	var sc *ssh.ServerConn
	if len(s.conns) > 0 {
		sc = s.conns[len(s.conns)-1]
	}
	s.mu.Unlock()
	if sc == nil {
		return nil, errors.New("no active server conn")
	}
	ch, reqs, err := sc.OpenChannel(openSSHForwardedStreamLocalChannel, ssh.Marshal(&forwardedStreamLocalOpenMsg{
		SocketPath: socketPath,
	}))
	if err != nil {
		return nil, err
	}
	go ssh.DiscardRequests(reqs)
	defer ch.Close()
	if _, err := ch.Write(payload); err != nil {
		return nil, err
	}
	_ = ch.CloseWrite()
	return io.ReadAll(ch)
}

func (s *streamLocalMockSSHD) serve(raw net.Conn) {
	cfg := &ssh.ServerConfig{
		PublicKeyCallback: func(c ssh.ConnMetadata, pub ssh.PublicKey) (*ssh.Permissions, error) {
			if c.User() == "ops" && s.allowedPub != nil && bytes.Equal(pub.Marshal(), s.allowedPub.Marshal()) {
				return nil, nil
			}
			return nil, errors.New("denied")
		},
	}
	cfg.AddHostKey(s.hostSigner)
	sc, chans, reqs, err := ssh.NewServerConn(raw, cfg)
	if err != nil {
		_ = raw.Close()
		return
	}
	s.mu.Lock()
	s.conns = append(s.conns, sc)
	s.mu.Unlock()

	var connFwdListeners []net.Listener
	defer func() {
		_ = sc.Close()
		for _, fl := range connFwdListeners {
			_ = fl.Close()
		}
	}()

	go func() {
		for req := range reqs {
			switch req.Type {
			case "keepalive@openssh.com", openSSHStreamLocalForwardRequest, openSSHCancelStreamLocalRequest:
				if req.WantReply {
					_ = req.Reply(true, nil)
				}
			case "tcpip-forward":
				var p struct {
					BindAddr string
					BindPort uint32
				}
				_ = ssh.Unmarshal(req.Payload, &p)
				ln, lerr := s.vnet.Listen("tcp", fmt.Sprintf("%s:%d", p.BindAddr, p.BindPort))
				if lerr != nil {
					if req.WantReply {
						_ = req.Reply(false, nil)
					}
					continue
				}
				connFwdListeners = append(connFwdListeners, ln)
				_, portStr, _ := net.SplitHostPort(ln.Addr().String())
				boundPort, _ := strconv.Atoi(portStr)
				s.mu.Lock()
				s.fwdTCPAddr = ln.Addr().String()
				s.mu.Unlock()
				if req.WantReply {
					b := [4]byte{byte(boundPort >> 24), byte(boundPort >> 16), byte(boundPort >> 8), byte(boundPort)}
					_ = req.Reply(true, b[:])
				}
				go func(l net.Listener, bAddr string, bPort uint32) {
					for {
						ic, aerr := l.Accept()
						if aerr != nil {
							return
						}
						go func(c net.Conn) {
							defer c.Close()
							fwd := ssh.Marshal(struct {
								Addr       string
								Port       uint32
								OriginAddr string
								OriginPort uint32
							}{Addr: bAddr, Port: bPort, OriginAddr: "127.0.0.1", OriginPort: 40000})
							ch, creqs, oerr := sc.OpenChannel("forwarded-tcpip", fwd)
							if oerr != nil {
								return
							}
							go ssh.DiscardRequests(creqs)
							defer ch.Close()
							proxyConns(newSSHChannelConn(ch, "srv", "cli"), c)
						}(ic)
					}
				}(ln, p.BindAddr, uint32(boundPort))
			default:
				if req.WantReply {
					_ = req.Reply(false, nil)
				}
			}
		}
	}()

	for newCh := range chans {
		switch newCh.ChannelType() {
		case "direct-tcpip":
			var dp struct {
				DestHost   string
				DestPort   uint32
				OriginHost string
				OriginPort uint32
			}
			_ = ssh.Unmarshal(newCh.ExtraData(), &dp)
			up, derr := s.vnet.Dial(context.Background(), net.JoinHostPort(dp.DestHost, strconv.Itoa(int(dp.DestPort))))
			if derr != nil {
				_ = newCh.Reject(ssh.ConnectionFailed, derr.Error())
				continue
			}
			ch, creqs, aerr := newCh.Accept()
			if aerr != nil {
				_ = up.Close()
				continue
			}
			go ssh.DiscardRequests(creqs)
			go func() {
				defer ch.Close()
				defer up.Close()
				proxyConns(newSSHChannelConn(ch, "srv", "cli"), up)
			}()
		case openSSHDirectStreamLocalChannel:
			var msg directStreamLocalOpenMsg
			if err := ssh.Unmarshal(newCh.ExtraData(), &msg); err != nil {
				_ = newCh.Reject(ssh.Prohibited, "bad streamlocal")
				continue
			}
			prefix, ok := s.remoteUnixEcho[msg.SocketPath]
			if !ok {
				_ = newCh.Reject(ssh.ConnectionFailed, "no such unix socket")
				continue
			}
			ch, creqs, aerr := newCh.Accept()
			if aerr != nil {
				continue
			}
			go ssh.DiscardRequests(creqs)
			go func(p string) {
				defer ch.Close()
				data, _ := io.ReadAll(ch)
				_, _ = ch.Write([]byte(p + string(data)))
			}(prefix)
		default:
			_ = newCh.Reject(ssh.UnknownChannelType, "unsupported")
		}
	}
}

func startPrefixedEchoListener(t *testing.T, ln net.Listener, prefix string) {
	t.Helper()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				b, _ := io.ReadAll(conn)
				_, _ = conn.Write(append([]byte(prefix), b...))
			}(c)
		}
	}()
}

func TestForwardManagerSelfHealingHostSSHAndUnixStreamLocal(t *testing.T) {
	_, clientPub, clientPEM := generateTestKey(t, "")
	clientKeyPath := filepath.Join(t.TempDir(), "id_ed25519")
	if err := os.WriteFile(clientKeyPath, []byte(clientPEM), 0o600); err != nil {
		t.Fatalf("write client key: %v", err)
	}
	vnet := newMemNet()
	sshd := startStreamLocalMockSSHD(t, vnet, clientPub)
	sHost, sPort := sshd.addr()

	echoLn, err := vnet.Listen("tcp", "10.99.0.5:8080")
	if err != nil {
		t.Fatalf("listen echo: %v", err)
	}
	defer echoLn.Close()
	startPrefixedEchoListener(t, echoLn, "TCP_ECHO:")

	localSvcLn, err := vnet.Listen("tcp", "127.0.0.1:9091")
	if err != nil {
		t.Fatalf("listen local svc: %v", err)
	}
	defer localSvcLn.Close()
	startPrefixedEchoListener(t, localSvcLn, "REV_ECHO:")

	shortTmp, err := os.MkdirTemp("/tmp", "smu-*")
	if err != nil {
		t.Fatalf("mkdirtemp: %v", err)
	}
	defer os.RemoveAll(shortTmp)
	realSockCheck := filepath.Join(shortTmp, "perm-check.sock")
	realLn, err := listenLocalUnixSocket(nil, realSockCheck)
	if err != nil {
		t.Fatalf("listenLocalUnixSocket failed: %v", err)
	}
	if st, serr := os.Lstat(realSockCheck); serr != nil || st.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 unix socket permissions, err=%v st=%v", serr, st)
	}
	_ = realLn.Close()
	regularFile := filepath.Join(shortTmp, "not-a-socket.txt")
	_ = os.WriteFile(regularFile, []byte("keep"), 0o600)
	if _, err := listenLocalUnixSocket(nil, regularFile); err == nil {
		t.Fatal("expected listenLocalUnixSocket to refuse overwriting regular file")
	}

	unixListeners := make(map[string]*memListener)
	var unixMu sync.Mutex
	listenUnixMem := func(sockPath string) (net.Listener, error) {
		p := ExpandPath(sockPath)
		unixMu.Lock()
		defer unixMu.Unlock()
		ln := &memListener{
			addr: p, ch: make(chan net.Conn, 16), closed: make(chan struct{}),
			onRemove: func() { unixMu.Lock(); delete(unixListeners, p); unixMu.Unlock() },
		}
		unixListeners[p] = ln
		return ln, nil
	}
	dialUnixMem := func(_ context.Context, sockPath string) (net.Conn, error) {
		p := ExpandPath(sockPath)
		unixMu.Lock()
		ln := unixListeners[p]
		unixMu.Unlock()
		if ln == nil {
			return nil, fmt.Errorf("no unix listener at %s", p)
		}
		c1, c2 := newMemConnPair("unix-client", p)
		ln.ch <- c2
		return c1, nil
	}

	localTargetSock := filepath.Join(shortTmp, "local-svc.sock")
	localUnixSvcLn, err := listenUnixMem(localTargetSock)
	if err != nil {
		t.Fatalf("listen local unix target: %v", err)
	}
	defer localUnixSvcLn.Close()
	startPrefixedEchoListener(t, localUnixSvcLn, "LOCAL_UNIX_SVC:")

	localDockerSock := filepath.Join(shortTmp, "docker-fwd.sock")
	pool := NewPool()
	defer pool.Close()

	fm := NewForwardManager(pool, ForwardReconnectPolicy{
		BackoffDelay: func(attempt int) time.Duration {
			switch attempt {
			case 1:
				return 40 * time.Millisecond
			case 2:
				return 80 * time.Millisecond
			default:
				return 120 * time.Millisecond
			}
		},
		StableReset: 30 * time.Second,
	})
	fm.LocalListen = func(network, address string) (net.Listener, error) {
		if network == "unix" {
			return listenUnixMem(address)
		}
		return vnet.Listen(network, address)
	}
	fm.LocalDial = vnet.Dial
	fm.LocalUnixDial = dialUnixMem
	defer fm.CloseAll()

	opts := DialOptions{
		Transport: testMeshTransport{hostSSH: func(ctx context.Context, peerNodeID string) (net.Conn, error) {
			if peerNodeID != "peer-mac-host" {
				return nil, errors.New("wrong peer")
			}
			return vnet.Dial(ctx, net.JoinHostPort(sHost, strconv.Itoa(sPort)))
		}}.fn(),
		HostKeyCallback: acceptAnyHostKey,
	}

	connReq := &ConnectionRequest{
		ServerID: "srv-self-heal", Host: "", Username: "ops",
		AuthMethod: "privateKey", PrivateKeyPath: clientKeyPath,
		PeerNodeID: "peer-mac-host", PeerRoute: PeerRouteHostSSH,
	}
	rules := []PortForwardRule{
		{ID: "r-local", Enabled: true, Kind: ForwardKindLocal, BindHost: "127.0.0.1", BindPort: 18080, TargetHost: "10.99.0.5", TargetPort: 8080},
		{ID: "r-remote", Enabled: true, Kind: ForwardKindRemote, BindHost: "127.0.0.1", BindPort: 28080, TargetHost: "127.0.0.1", TargetPort: 9091},
		{ID: "r-local-unix", Enabled: true, Kind: ForwardKindLocalUnix, BindSocketPath: localDockerSock, TargetSocketPath: "/var/run/docker.sock"},
		{ID: "r-remote-unix", Enabled: true, Kind: ForwardKindRemoteUnix, BindSocketPath: "/tmp/remote-agent.sock", TargetSocketPath: localTargetSock},
	}

	statuses, err := fm.SyncForwards(context.Background(), "srv-self-heal", poolForwardTransport(pool, connReq, opts), rules)
	if err != nil {
		t.Fatalf("SyncForwards failed: %v (statuses=%+v)", err, statuses)
	}
	for _, st := range statuses {
		if st.State != ForwardStateActive {
			t.Fatalf("expected active status, got %+v", st)
		}
	}

	uConn, err := dialUnixMem(context.Background(), localDockerSock)
	if err != nil {
		t.Fatalf("dial localDockerSock: %v", err)
	}
	_, _ = uConn.Write([]byte("GET /containers/json"))
	_ = uConn.(interface{ CloseWrite() error }).CloseWrite()
	uReply, _ := io.ReadAll(uConn)
	_ = uConn.Close()
	if string(uReply) != "DOCKER_UNIX:GET /containers/json" {
		t.Fatalf("unexpected direct-streamlocal reply: %q", string(uReply))
	}

	ruReply, err := sshd.triggerRemoteUnixConnect("/tmp/remote-agent.sock", []byte("ping-unix"))
	if err != nil || string(ruReply) != "LOCAL_UNIX_SVC:ping-unix" {
		t.Fatalf("unexpected remoteUnix reply: err=%v reply=%q", err, string(ruReply))
	}

	sshd.dropAllConnections()

	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		if sshd.connCount.Load() >= 2 {
			allActive := true
			for _, st := range fm.ListForwards("srv-self-heal") {
				if st.State != ForwardStateActive {
					allActive = false
					break
				}
			}
			if allActive {
				break
			}
		}
		time.Sleep(25 * time.Millisecond)
	}
	if sshd.connCount.Load() < 2 {
		t.Fatalf("expected ForwardManager to self-heal, connCount=%d statuses=%+v", sshd.connCount.Load(), fm.ListForwards("srv-self-heal"))
	}

	lConn, err := vnet.Dial(context.Background(), "127.0.0.1:18080")
	if err != nil {
		t.Fatalf("dial healed -L: %v", err)
	}
	_, _ = lConn.Write([]byte("after-drop"))
	_ = lConn.(interface{ CloseWrite() error }).CloseWrite()
	lOut, _ := io.ReadAll(lConn)
	_ = lConn.Close()
	if !bytes.Equal(lOut, []byte("TCP_ECHO:after-drop")) {
		t.Fatalf("healed -L failed: got %q", string(lOut))
	}

	rConn, err := vnet.Dial(context.Background(), "127.0.0.1:28080")
	if err != nil {
		t.Fatalf("dial healed -R: %v", err)
	}
	_, _ = rConn.Write([]byte("rev-after-drop"))
	_ = rConn.(interface{ CloseWrite() error }).CloseWrite()
	rOut, _ := io.ReadAll(rConn)
	_ = rConn.Close()
	if !bytes.Equal(rOut, []byte("REV_ECHO:rev-after-drop")) {
		t.Fatalf("healed -R failed: got %q", string(rOut))
	}

	ruReply2, err := sshd.triggerRemoteUnixConnect("/tmp/remote-agent.sock", []byte("after-heal"))
	if err != nil || !strings.EqualFold(string(ruReply2), "LOCAL_UNIX_SVC:after-heal") {
		t.Fatalf("healed remoteUnix failed: err=%v reply=%q", err, string(ruReply2))
	}
}
