package netd

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
	"github.com/quic-go/quic-go"
	"sshmon/mesh/proto"
)

type Config struct {
	StateDir              string
	ControlSocket         string
	UDPPort               int
	STUNAddr1             string        // Optional override; defaults to <serverHost>:3478
	STUNAddr2             string        // Optional override; defaults to <serverHost>:3479
	MetricsInterval       time.Duration // Defaults to 1s (QUIC PEER_METRICS stream)
	SignalMetricsInterval time.Duration // Defaults to 15s (/ws/signal scalar piggyback)
}

type peerConnEntry struct {
	conn          quic.Connection
	linkType      proto.LinkType
	remoteAddr    string
	activeStreams atomic.Int32
	draining      atomic.Bool
	closeOnce     sync.Once
}

func (e *peerConnEntry) acquire() bool {
	if e == nil || e.draining.Load() || e.conn.Context().Err() != nil {
		return false
	}
	e.activeStreams.Add(1)
	if e.draining.Load() || e.conn.Context().Err() != nil {
		if e.activeStreams.Add(-1) <= 0 && e.draining.Load() {
			e.closeGracefully()
		}
		return false
	}
	return true
}

func (e *peerConnEntry) release() {
	if e == nil {
		return
	}
	rem := e.activeStreams.Add(-1)
	if rem <= 0 && e.draining.Load() {
		e.closeGracefully()
	}
}

func (e *peerConnEntry) startDrain() {
	if e == nil {
		return
	}
	e.draining.Store(true)
	if e.activeStreams.Load() <= 0 {
		e.closeGracefully()
	}
}

func (e *peerConnEntry) closeGracefully() {
	e.closeOnce.Do(func() {
		_ = e.conn.CloseWithError(0, "connection closed")
	})
}

type trackedStream struct {
	*BufferedStream
	entry   *peerConnEntry
	relOnce sync.Once
}

func (ts *trackedStream) releaseRef() {
	ts.relOnce.Do(func() {
		if ts.entry != nil {
			ts.entry.release()
		}
	})
}

func (ts *trackedStream) Close() error {
	err := ts.BufferedStream.Close()
	ts.releaseRef()
	return err
}

func (ts *trackedStream) CancelRead(code quic.StreamErrorCode) {
	ts.BufferedStream.CancelRead(code)
	ts.releaseRef()
}

type peerRuntimeMeta struct {
	linkType   proto.LinkType
	rttMillis  int64
	remoteAddr string
	lastError  string
	lastPunch  time.Time
}

type Daemon struct {
	cfg             Config
	metricsInterval time.Duration

	ctx       context.Context
	cancel    context.CancelFunc
	closeOnce sync.Once
	wg        sync.WaitGroup

	stateMu        sync.RWMutex
	identity       *persistedIdentity
	pubKey         ed25519.PublicKey
	privKey        ed25519.PrivateKey
	tlsCert        tls.Certificate
	session        *persistedSession
	serverPubKey   ed25519.PublicKey
	selfNAT        proto.NATType
	selfEndpoints  []proto.CandidateEndpoint
	selfLANSubnets []string
	peers          map[string]proto.NodeInfo
	peerMeta       map[string]*peerRuntimeMeta
	myShares       []proto.ShareCodeInfo
	receivedGrants []proto.ShareGrantInfo

	magicsock     *MagicSock
	quicTransport *quic.Transport
	quicListener  *quic.Listener

	connMu         sync.Mutex
	activeConns    map[string]*peerConnEntry
	dialLocks      map[string]*sync.Mutex
	upgradingPeers map[string]bool

	aclMu         sync.Mutex
	nextStreamSeq uint64
	revokedGrants map[string]bool
	revokedShares map[string]bool
	grantStreams  map[uint64]*activeGrantStream

	sigMu               sync.Mutex
	sigWriteMu          sync.Mutex
	sigConn             *websocket.Conn
	sigLoopCancel       context.CancelFunc
	signalConnected     atomic.Bool
	signalMetricsNs     atomic.Int64
	signalMetricsWakeCh chan struct{}

	httpClient *http.Client
	wsDialer   *websocket.Dialer
	controlLn  net.Listener
	controlSrv *http.Server
}

func NewDaemon(cfg Config) (*Daemon, error) {
	cfg.StateDir = ExpandPath(cfg.StateDir)
	cfg.ControlSocket = ExpandPath(cfg.ControlSocket)
	if cfg.StateDir == "" {
		return nil, errors.New("--state-dir is required")
	}
	if err := EnsureSecureDir(cfg.StateDir); err != nil {
		return nil, err
	}
	if cfg.MetricsInterval <= 0 {
		cfg.MetricsInterval = time.Second
	}
	if cfg.SignalMetricsInterval <= 0 {
		cfg.SignalMetricsInterval = 15 * time.Second
	}

	id, pub, priv, err := loadOrCreateIdentity(cfg.StateDir)
	if err != nil {
		return nil, err
	}
	sess, err := loadSession(cfg.StateDir)
	if err != nil {
		return nil, err
	}
	tlsCert, err := BuildNodeTLSCertificate(priv, id.NodeID)
	if err != nil {
		return nil, err
	}

	ctx, cancel := context.WithCancel(context.Background())
	d := &Daemon{
		cfg:                 cfg,
		metricsInterval:     cfg.MetricsInterval,
		ctx:                 ctx,
		cancel:              cancel,
		identity:            id,
		pubKey:              pub,
		privKey:             priv,
		tlsCert:             tlsCert,
		session:             sess,
		selfNAT:             proto.NATUnknown,
		peers:               make(map[string]proto.NodeInfo),
		peerMeta:            make(map[string]*peerRuntimeMeta),
		myShares:            []proto.ShareCodeInfo{},
		receivedGrants:      []proto.ShareGrantInfo{},
		activeConns:         make(map[string]*peerConnEntry),
		dialLocks:           make(map[string]*sync.Mutex),
		upgradingPeers:      make(map[string]bool),
		revokedGrants:       make(map[string]bool),
		revokedShares:       make(map[string]bool),
		grantStreams:        make(map[uint64]*activeGrantStream),
		signalMetricsWakeCh: make(chan struct{}, 1),
		httpClient:          &http.Client{Timeout: 12 * time.Second},
		wsDialer:            &websocket.Dialer{HandshakeTimeout: 8 * time.Second},
	}
	d.signalMetricsNs.Store(int64(cfg.SignalMetricsInterval))

	if sess.ServerPublicKey != "" {
		if spk, err := DecodeEd25519PublicKey(sess.ServerPublicKey); err == nil {
			d.serverPubKey = spk
		}
	}

	ms, err := NewMagicSock(cfg.UDPPort, id.NodeID, pub, priv, d.lookupPeerPublicKey, d.onDirectReady)
	if err != nil {
		cancel()
		return nil, err
	}
	ms.SetRelayAuthProvider(d.provideRelayAuth)
	d.magicsock = ms

	// Discover initial local interface candidates and LAN subnets immediately
	cands, subnets, hasIPv6 := DiscoverLocalInterfaces(ms.UDPPort())
	d.selfEndpoints = cands
	d.selfLANSubnets = subnets
	if hasIPv6 {
		d.selfNAT = proto.NATPublicOrIPv6
	}

	d.quicTransport = &quic.Transport{
		Conn:               ms,
		ConnectionIDLength: 8,
	}

	serverTLS := BuildServerTLSConfig(tlsCert, d.verifyInboundHandshakeCaller)
	ln, err := d.quicTransport.Listen(serverTLS, defaultQUICConfig())
	if err != nil {
		_ = ms.Close()
		cancel()
		return nil, fmt.Errorf("listen quic: %w", err)
	}
	d.quicListener = ln

	return d, nil
}

func defaultQUICConfig() *quic.Config {
	return &quic.Config{
		HandshakeIdleTimeout:    6 * time.Second,
		MaxIdleTimeout:          60 * time.Second,
		KeepAlivePeriod:         15 * time.Second,
		MaxIncomingStreams:      256,
		MaxIncomingUniStreams:   64,
		InitialPacketSize:       1200,
		DisablePathMTUDiscovery: true,
	}
}

func (d *Daemon) Start() error {
	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		d.acceptQUICLoop()
	}()

	if d.cfg.ControlSocket != "" {
		if err := d.startControlServer(d.cfg.ControlSocket); err != nil {
			return err
		}
	}

	// If session was persisted from previous run, resume server sync & signaling in background
	d.stateMu.RLock()
	loggedIn := d.session.LoggedIn && d.session.ServerURL != "" && d.session.AccessToken != ""
	d.stateMu.RUnlock()
	if loggedIn {
		go func() {
			_ = d.syncWithServer(d.ctx)
			d.ensureSignalLoop()
		}()
	} else if d.cfg.STUNAddr1 != "" || d.cfg.STUNAddr2 != "" {
		go d.refreshNATProbe(d.ctx, "")
	}

	return nil
}

func (d *Daemon) Close() error {
	d.closeOnce.Do(func() {
		d.cancel()
		d.stopSignalLoop()

		if d.controlSrv != nil {
			ctx, c := context.WithTimeout(context.Background(), 2*time.Second)
			_ = d.controlSrv.Shutdown(ctx)
			c()
		}
		if d.controlLn != nil {
			_ = d.controlLn.Close()
		}
		if d.cfg.ControlSocket != "" {
			_ = os.Remove(d.cfg.ControlSocket)
		}

		d.connMu.Lock()
		for _, entry := range d.activeConns {
			entry.closeGracefully()
		}
		d.activeConns = make(map[string]*peerConnEntry)
		d.connMu.Unlock()

		if d.quicListener != nil {
			_ = d.quicListener.Close()
		}
		if d.quicTransport != nil {
			_ = d.quicTransport.Close()
		}
		if d.magicsock != nil {
			_ = d.magicsock.Close()
		}
		d.wg.Wait()
	})
	return nil
}

// ============================================================================
// Identity, Directory, Policy & Revocation State Accessors
// ============================================================================

func (d *Daemon) SelfNodeID() string {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	return d.identity.NodeID
}

func (d *Daemon) SelfPublicKey() ed25519.PublicKey {
	out := make([]byte, len(d.pubKey))
	copy(out, d.pubKey)
	return ed25519.PublicKey(out)
}

func (d *Daemon) SelfPublicKeyBase64() string {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	return d.identity.PublicKey
}

func (d *Daemon) UDPPort() int {
	return d.magicsock.UDPPort()
}

func (d *Daemon) MagicSock() *MagicSock {
	return d.magicsock
}

func (d *Daemon) GetSelfPolicy() proto.NodeSelfPolicy {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	return cloneSelfPolicy(d.identity.SelfPolicy)
}

func cloneSelfPolicy(p proto.NodeSelfPolicy) proto.NodeSelfPolicy {
	out := p
	if len(p.SubnetPolicy.AllowedRules) > 0 {
		out.SubnetPolicy.AllowedRules = append([]string(nil), p.SubnetPolicy.AllowedRules...)
	}
	return out
}

func (d *Daemon) SetSelfPolicyLocal(policy proto.NodeSelfPolicy) error {
	if policy.SubnetPolicy.Mode == "" {
		policy.SubnetPolicy.Mode = proto.SubnetNone
	}
	d.stateMu.Lock()
	wasMetrics := d.identity.SelfPolicy.AllowHostMetrics
	d.identity.SelfPolicy = cloneSelfPolicy(policy)
	idCopy := *d.identity
	d.stateMu.Unlock()
	err := saveIdentity(d.cfg.StateDir, &idCopy)
	if !wasMetrics && policy.AllowHostMetrics {
		d.wakeSignalMetricsLoop()
	}
	return err
}

func (d *Daemon) CurrentSignalMetricsInterval() time.Duration {
	ns := d.signalMetricsNs.Load()
	if ns <= 0 {
		return 15 * time.Second
	}
	return time.Duration(ns)
}

func (d *Daemon) wakeSignalMetricsLoop() {
	select {
	case d.signalMetricsWakeCh <- struct{}{}:
	default:
	}
}

func (d *Daemon) SetHTTPClientForTest(cli *http.Client) {
	if cli != nil {
		d.httpClient = cli
	}
}

func (d *Daemon) SetWebSocketDialerForTest(dialer *websocket.Dialer) {
	if dialer != nil {
		d.wsDialer = dialer
	}
}

func (d *Daemon) GetSelfNATType() proto.NATType {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	return d.selfNAT
}

func (d *Daemon) SetSelfNATForTest(nat proto.NATType, endpoints []proto.CandidateEndpoint, lanSubnets []string) {
	d.stateMu.Lock()
	d.selfNAT = nat
	if endpoints != nil {
		d.selfEndpoints = append([]proto.CandidateEndpoint(nil), endpoints...)
	}
	if lanSubnets != nil {
		d.selfLANSubnets = append([]string(nil), lanSubnets...)
	}
	d.stateMu.Unlock()
}

func (d *Daemon) GetSelfLANSubnets() []string {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	return append([]string(nil), d.selfLANSubnets...)
}

func (d *Daemon) GetServerPublicKey() ed25519.PublicKey {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	if len(d.serverPubKey) != ed25519.PublicKeySize {
		return nil
	}
	out := make([]byte, ed25519.PublicKeySize)
	copy(out, d.serverPubKey)
	return ed25519.PublicKey(out)
}

func (d *Daemon) SetServerPublicKey(pub ed25519.PublicKey) {
	d.stateMu.Lock()
	if len(pub) == ed25519.PublicKeySize {
		cp := make([]byte, ed25519.PublicKeySize)
		copy(cp, pub)
		d.serverPubKey = ed25519.PublicKey(cp)
	} else {
		d.serverPubKey = nil
	}
	d.stateMu.Unlock()
}

func (d *Daemon) SetOwnerUserForTest(user proto.UserInfo) {
	d.stateMu.Lock()
	u := user
	d.session.User = &u
	d.session.LoggedIn = true
	d.stateMu.Unlock()
}

func (d *Daemon) UpsertPeer(peer proto.NodeInfo) {
	if peer.ID == "" || peer.ID == d.SelfNodeID() {
		return
	}
	d.stateMu.Lock()
	d.peers[peer.ID] = peer
	if _, ok := d.peerMeta[peer.ID]; !ok {
		d.peerMeta[peer.ID] = &peerRuntimeMeta{linkType: proto.LinkDisconnected}
	}
	d.stateMu.Unlock()
}

func (d *Daemon) lookupPeerPublicKey(nodeID string) (ed25519.PublicKey, bool) {
	d.stateMu.RLock()
	p, ok := d.peers[nodeID]
	d.stateMu.RUnlock()
	if !ok || p.PublicKey == "" {
		return nil, false
	}
	pub, err := DecodeEd25519PublicKey(p.PublicKey)
	if err != nil {
		return nil, false
	}
	return pub, true
}

func (d *Daemon) findSameAccountPeerByPubKey(callerPub ed25519.PublicKey) (proto.NodeInfo, bool) {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	if d.session.User == nil || d.session.User.ID == "" {
		return proto.NodeInfo{}, false
	}
	selfOwner := d.session.User.ID
	for _, p := range d.peers {
		if p.OwnerUserID != selfOwner || p.IsSharedWithMe {
			continue
		}
		pub, err := DecodeEd25519PublicKey(p.PublicKey)
		if err == nil && subtle.ConstantTimeCompare(pub, callerPub) == 1 {
			return p, true
		}
	}
	return proto.NodeInfo{}, false
}

func (d *Daemon) findAnyKnownPeerByPubKey(callerPub ed25519.PublicKey) (proto.NodeInfo, bool) {
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	for _, p := range d.peers {
		pub, err := DecodeEd25519PublicKey(p.PublicKey)
		if err == nil && subtle.ConstantTimeCompare(pub, callerPub) == 1 {
			return p, true
		}
	}
	return proto.NodeInfo{}, false
}

func (d *Daemon) verifyInboundHandshakeCaller(pub ed25519.PublicKey, _ *x509.Certificate) error {
	// If this node has a ServerPublicKey configured, cross-account callers are authenticated via
	// signed GrantTicket on StreamOpenRequest (with caller's Ed25519 pubkey pinned in ticket.AllowedPubKeys).
	// If no ServerPublicKey is configured, only known peers in the local directory can be authorized!
	if len(d.GetServerPublicKey()) == ed25519.PublicKeySize {
		return nil
	}
	if _, ok := d.findAnyKnownPeerByPubKey(pub); ok {
		return nil
	}
	return errors.New("unrecognized peer Ed25519 public key")
}

func (d *Daemon) registerGrantStream(payload *proto.GrantTicketPayload, stream quic.Stream, cancel context.CancelFunc) (*activeGrantStream, error) {
	d.aclMu.Lock()
	defer d.aclMu.Unlock()

	if payload.GrantID != "" && d.revokedGrants[payload.GrantID] {
		return nil, errors.New("grant has been revoked")
	}
	if payload.ShareCodeID != "" && d.revokedShares[payload.ShareCodeID] {
		return nil, errors.New("share code has been revoked")
	}
	if payload.MaxSessions > 0 && payload.GrantID != "" {
		active := 0
		for _, gs := range d.grantStreams {
			if gs.grantID == payload.GrantID {
				active++
			}
		}
		if active >= payload.MaxSessions {
			return nil, fmt.Errorf("grant max concurrent sessions (%d) reached", payload.MaxSessions)
		}
	}

	d.nextStreamSeq++
	reg := &activeGrantStream{
		id:      d.nextStreamSeq,
		grantID: payload.GrantID,
		shareID: payload.ShareCodeID,
		cancel:  cancel,
		stream:  stream,
	}
	d.grantStreams[reg.id] = reg
	return reg, nil
}

func (d *Daemon) unregisterGrantStream(id uint64) {
	d.aclMu.Lock()
	delete(d.grantStreams, id)
	d.aclMu.Unlock()
}

// RevokeGrantOrShare records revocation locally and immediately force-closes any active QUIC streams using it.
func (d *Daemon) RevokeGrantOrShare(grantID, shareID string) int {
	var toKill []*activeGrantStream

	d.aclMu.Lock()
	if grantID != "" {
		d.revokedGrants[grantID] = true
	}
	if shareID != "" {
		d.revokedShares[shareID] = true
	}
	for id, gs := range d.grantStreams {
		if (grantID != "" && gs.grantID == grantID) || (shareID != "" && gs.shareID == shareID) {
			toKill = append(toKill, gs)
			delete(d.grantStreams, id)
		}
	}
	d.aclMu.Unlock()

	for _, gs := range toKill {
		if gs.cancel != nil {
			gs.cancel()
		}
		if gs.stream != nil {
			gs.stream.CancelRead(quicErrRevoked)
			gs.stream.CancelWrite(quicErrRevoked)
			_ = gs.stream.Close()
		}
	}

	// If we were the grantee of this revoked grant, prune it from local peer directory as well
	if grantID != "" {
		d.stateMu.Lock()
		for pid, p := range d.peers {
			if p.GrantID == grantID && p.IsSharedWithMe {
				delete(d.peers, pid)
			}
		}
		d.stateMu.Unlock()
	}

	return len(toKill)
}

// ============================================================================
// QUIC Listener, 0ms Instant Relay Dial & Seamless P2P Direct Upgrade
// ============================================================================

func (d *Daemon) acceptQUICLoop() {
	for {
		conn, err := d.quicListener.Accept(d.ctx)
		if err != nil {
			select {
			case <-d.ctx.Done():
				return
			default:
			}
			continue
		}
		d.wg.Add(1)
		go func(c quic.Connection) {
			defer d.wg.Done()
			d.serveInboundConn(c)
		}(conn)
	}
}

func (d *Daemon) serveInboundConn(conn quic.Connection) {
	linkType := connLinkType(conn)
	if callerPub, err := ExtractConnPeerPublicKey(conn.ConnectionState().TLS); err == nil {
		if peer, ok := d.findAnyKnownPeerByPubKey(callerPub); ok {
			d.updatePeerLinkMeta(peer.ID, linkType, conn.RemoteAddr().String(), -1, "")
		}
	}

	for {
		stream, err := conn.AcceptStream(d.ctx)
		if err != nil {
			return
		}
		go d.handleInboundStream(conn, stream)
	}
}

func (d *Daemon) OpenPeerStream(ctx context.Context, peerID string, req proto.StreamOpenRequest) (*trackedStream, proto.StreamOpenResponse, error) {
	d.stateMu.RLock()
	peer, ok := d.peers[peerID]
	d.stateMu.RUnlock()
	if !ok {
		return nil, proto.StreamOpenResponse{}, fmt.Errorf("unknown peer %q", peerID)
	}
	if peer.IsSharedWithMe && req.GrantTicket == "" && peer.GrantTicket != "" {
		req.GrantTicket = peer.GrantTicket
	}

	var entry *peerConnEntry
	var rawStream quic.Stream
	var err error

	for attempt := 0; attempt < 2; attempt++ {
		entry, err = d.getOrDialPeer(ctx, peer)
		if err != nil {
			d.updatePeerLinkMeta(peerID, proto.LinkDisconnected, "", -1, err.Error())
			return nil, proto.StreamOpenResponse{}, err
		}
		openCtx, cancelOpen := context.WithTimeout(ctx, 8*time.Second)
		rawStream, err = entry.conn.OpenStreamSync(openCtx)
		cancelOpen()
		if err == nil {
			break
		}
		// Evict broken cached connection and retry once
		d.evictConnEntry(peerID, entry)
		entry.release()
		entry = nil
	}
	if err != nil {
		d.updatePeerLinkMeta(peerID, proto.LinkDisconnected, "", -1, err.Error())
		return nil, proto.StreamOpenResponse{}, fmt.Errorf("open quic stream to %s: %w", peerID, err)
	}

	ts := &trackedStream{
		BufferedStream: NewBufferedStream(rawStream),
		entry:          entry,
	}

	if err := WriteJSONLine(ts, req); err != nil {
		_ = ts.Close()
		return nil, proto.StreamOpenResponse{}, fmt.Errorf("send stream header: %w", err)
	}

	_ = ts.SetReadDeadline(time.Now().Add(12 * time.Second))
	var resp proto.StreamOpenResponse
	if err := ReadJSONLine(ts.br, maxControlHeaderBytes, &resp); err != nil {
		_ = ts.Close()
		return nil, proto.StreamOpenResponse{}, fmt.Errorf("read stream response: %w", err)
	}
	_ = ts.SetReadDeadline(time.Time{})

	if resp.LinkType == "" {
		resp.LinkType = entry.linkType
	}
	if !resp.OK {
		errMsg := resp.Error
		if errMsg == "" {
			errMsg = "remote peer rejected stream"
		}
		d.updatePeerLinkMeta(peerID, entry.linkType, entry.remoteAddr, -1, errMsg)
		_ = ts.Close()
		return nil, resp, errors.New(errMsg)
	}

	d.updatePeerLinkMeta(peerID, entry.linkType, entry.remoteAddr, -1, "")
	return ts, resp, nil
}

func (d *Daemon) peerDialMutex(peerID string) *sync.Mutex {
	d.connMu.Lock()
	defer d.connMu.Unlock()
	m, ok := d.dialLocks[peerID]
	if !ok {
		m = &sync.Mutex{}
		d.dialLocks[peerID] = m
	}
	return m
}

func (d *Daemon) evictConnEntry(peerID string, target *peerConnEntry) {
	d.connMu.Lock()
	if cur, ok := d.activeConns[peerID]; ok && cur == target {
		delete(d.activeConns, peerID)
	}
	d.connMu.Unlock()
	if target != nil {
		target.startDrain()
	}
}

func (d *Daemon) getOrDialPeer(ctx context.Context, peer proto.NodeInfo) (*peerConnEntry, error) {
	// Fast path: reuse warm QUIC connection
	d.connMu.Lock()
	cur := d.activeConns[peer.ID]
	if cur != nil && cur.acquire() {
		isRelay := cur.linkType == proto.LinkRelay
		d.connMu.Unlock()
		if isRelay {
			if directAddr, _, ok := d.magicsock.VerifiedUDPAddr(peer.ID, directPathFreshDuration); ok {
				go d.tryUpgradeToDirect(peer.ID, directAddr)
			} else {
				d.triggerHolePunch(peer)
			}
		}
		return cur, nil
	}
	d.connMu.Unlock()

	// Serialize concurrent connection dials to the same peer
	pm := d.peerDialMutex(peer.ID)
	pm.Lock()
	defer pm.Unlock()

	d.connMu.Lock()
	cur = d.activeConns[peer.ID]
	if cur != nil && cur.acquire() {
		d.connMu.Unlock()
		return cur, nil
	}
	d.connMu.Unlock()

	expectedPub, err := DecodeEd25519PublicKey(peer.PublicKey)
	if err != nil {
		return nil, fmt.Errorf("invalid peer public key for %s: %w", peer.ID, err)
	}

	// Step 1: If we already have a verified direct UDP address (lastPong < 35s), dial QUIC directly!
	if directAddr, rtt, ok := d.magicsock.VerifiedUDPAddr(peer.ID, directPathFreshDuration); ok {
		directCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
		conn, derr := d.dialQUIC(directCtx, peer.ID, directAddr, expectedPub)
		cancel()
		if derr == nil {
			entry := d.installActiveConn(peer.ID, conn, proto.LinkDirect, directAddr.String(), rtt)
			if entry.acquire() {
				return entry, nil
			}
		} else {
			d.magicsock.InvalidatePeerDirect(peer.ID)
		}
	}

	// Trigger punch_request over signaling WSS + UDP SMDC Disco hole-punching in background
	// (also wakes target node's /relay WebSocket via punch_start!)
	d.triggerHolePunch(peer)

	// Step 2: 0ms Instant Relay! If relay is configured, dial QUIC over RelayAddr immediately while punch runs!
	var lastRelayErr error
	if d.magicsock.HasRelay() {
		relayDst := RelayAddr{NodeID: peer.ID}
		for relayAttempt := 0; relayAttempt < 2; relayAttempt++ {
			if relayAttempt == 1 {
				d.magicsock.ForceReconnectRelay()
				timer := time.NewTimer(250 * time.Millisecond)
				select {
				case <-ctx.Done():
					timer.Stop()
					return nil, ctx.Err()
				case <-timer.C:
				}
			}
			relayCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
			rConn, rerr := d.dialQUIC(relayCtx, peer.ID, relayDst, expectedPub)
			cancel()
			if rerr == nil {
				entry := d.installActiveConn(peer.ID, rConn, proto.LinkRelay, relayDst.String(), -1)
				// Also watch for direct P2P upgrade in background if hole-punch completes shortly after!
				go func(pid string) {
					waitCtx, cancelWait := context.WithTimeout(d.ctx, 10*time.Second)
					defer cancelWait()
					if addr, err := d.magicsock.WaitDirectAddr(waitCtx, pid); err == nil && addr != nil {
						d.tryUpgradeToDirect(pid, addr)
					}
				}(peer.ID)

				if entry.acquire() {
					return entry, nil
				}
			}
			lastRelayErr = rerr
		}
	}

	// Step 3: Direct P2P wait (when no relay is configured or relay temporarily failed)
	waitDur := 6 * time.Second
	if lastRelayErr != nil {
		waitDur = 3500 * time.Millisecond
	}
	waitCtx, cancelWait := context.WithTimeout(ctx, waitDur)
	punchedAddr, werr := d.magicsock.WaitDirectAddr(waitCtx, peer.ID)
	cancelWait()

	var candidateAddrs []*net.UDPAddr
	seenCand := make(map[string]bool)
	appendCandidate := func(ua *net.UDPAddr) {
		if ua == nil || ua.Port <= 0 || ua.Port > 65535 {
			return
		}
		norm := canonicalizeUDPAddr(ua)
		key := norm.String()
		if !seenCand[key] {
			seenCand[key] = true
			candidateAddrs = append(candidateAddrs, norm)
		}
	}
	if werr == nil && punchedAddr != nil {
		appendCandidate(punchedAddr)
	}
	for _, ep := range peer.Endpoints {
		if ua, err := net.ResolveUDPAddr("udp", ep.Addr); err == nil && ua != nil {
			appendCandidate(ua)
		}
	}

	if len(candidateAddrs) == 0 && lastRelayErr == nil {
		return nil, fmt.Errorf("unreachable peer %s: no direct path and no relay available", peer.ID)
	}

	var lastDirectAddr *net.UDPAddr
	var lastDirectErr error
	for _, cand := range candidateAddrs {
		if ctx.Err() != nil {
			break
		}
		dialCtx, cancelDial := context.WithTimeout(ctx, 3500*time.Millisecond)
		conn, derr := d.dialQUIC(dialCtx, peer.ID, cand, expectedPub)
		cancelDial()
		if derr == nil {
			_, rtt, _ := d.magicsock.VerifiedUDPAddr(peer.ID, directPathFreshDuration)
			entry := d.installActiveConn(peer.ID, conn, proto.LinkDirect, cand.String(), rtt)
			if !entry.acquire() {
				return nil, errors.New("connection closed immediately after dial")
			}
			return entry, nil
		}
		lastDirectAddr = cand
		lastDirectErr = derr
	}

	// Step 4: Final fast Relay retry in case target peer finished reconnecting /relay during Step 3
	if d.magicsock.HasRelay() && ctx.Err() == nil {
		relayDst := RelayAddr{NodeID: peer.ID}
		relayCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
		rConn, rerr := d.dialQUIC(relayCtx, peer.ID, relayDst, expectedPub)
		cancel()
		if rerr == nil {
			entry := d.installActiveConn(peer.ID, rConn, proto.LinkRelay, relayDst.String(), -1)
			if entry.acquire() {
				return entry, nil
			}
		}
		lastRelayErr = rerr
	}

	if lastDirectErr != nil {
		msg := fmt.Sprintf("dial direct quic to %s (%s): %v", peer.ID, lastDirectAddr, lastDirectErr)
		if lastRelayErr != nil {
			msg += fmt.Sprintf(" (relay fallback also failed: %v)", lastRelayErr)
		}
		if runtime.GOOS == "darwin" && strings.Contains(strings.ToLower(lastDirectErr.Error()), "no route to host") {
			msg += " — 请检查两台 Mac 的「系统设置 → 隐私与安全性 → 本地网络」是否已允许 SSH Mon 访问局域网"
		}
		return nil, errors.New(msg)
	}
	if lastRelayErr != nil {
		return nil, fmt.Errorf("dial relay quic to %s: %w", peer.ID, lastRelayErr)
	}
	return nil, fmt.Errorf("unreachable peer %s: no direct path and no relay available", peer.ID)
}

func (d *Daemon) dialQUIC(ctx context.Context, peerID string, addr net.Addr, expectedPub ed25519.PublicKey) (quic.Connection, error) {
	if ua, ok := addr.(*net.UDPAddr); ok {
		addr = canonicalizeUDPAddr(ua)
	}
	clientTLS, err := BuildClientTLSConfig(d.tlsCert, peerID, expectedPub)
	if err != nil {
		return nil, err
	}
	conn, err := d.quicTransport.Dial(ctx, addr, clientTLS, defaultQUICConfig())
	if err != nil {
		return nil, err
	}
	// Accept any reverse streams peer might open on this connection
	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		d.serveInboundConn(conn)
	}()
	return conn, nil
}

func (d *Daemon) installActiveConn(peerID string, conn quic.Connection, linkType proto.LinkType, remoteAddr string, rtt time.Duration) *peerConnEntry {
	entry := &peerConnEntry{
		conn:       conn,
		linkType:   linkType,
		remoteAddr: remoteAddr,
	}
	var old *peerConnEntry
	d.connMu.Lock()
	old = d.activeConns[peerID]
	// Never downgrade an already healthy LinkDirect connection to LinkRelay!
	if linkType == proto.LinkRelay && old != nil && old.linkType == proto.LinkDirect && old.conn.Context().Err() == nil && !old.draining.Load() {
		d.connMu.Unlock()
		entry.startDrain()
		return old
	}
	d.activeConns[peerID] = entry
	d.connMu.Unlock()

	if old != nil && old != entry {
		old.startDrain()
	}

	rttMS := int64(-1)
	if rtt > 0 {
		rttMS = rtt.Milliseconds()
		if rttMS == 0 {
			rttMS = 1
		}
	}
	d.updatePeerLinkMeta(peerID, linkType, remoteAddr, rttMS, "")
	return entry
}

func (d *Daemon) onDirectReady(peerID string, addr *net.UDPAddr, rtt time.Duration) {
	if rtt > 0 {
		ms := rtt.Milliseconds()
		if ms == 0 {
			ms = 1
		}
		d.stateMu.Lock()
		if meta, ok := d.peerMeta[peerID]; ok && meta.rttMillis == 0 {
			meta.rttMillis = ms
		}
		d.stateMu.Unlock()
	}

	d.connMu.Lock()
	cur := d.activeConns[peerID]
	needUpgrade := cur != nil && cur.linkType == proto.LinkRelay && cur.conn.Context().Err() == nil
	d.connMu.Unlock()

	if needUpgrade {
		d.tryUpgradeToDirect(peerID, addr)
	}
}

func (d *Daemon) tryUpgradeToDirect(peerID string, addr *net.UDPAddr) {
	if addr == nil {
		return
	}
	d.connMu.Lock()
	if d.upgradingPeers[peerID] {
		d.connMu.Unlock()
		return
	}
	cur := d.activeConns[peerID]
	if cur == nil || cur.linkType == proto.LinkDirect && cur.conn.Context().Err() == nil {
		d.connMu.Unlock()
		return
	}
	d.upgradingPeers[peerID] = true
	d.connMu.Unlock()

	defer func() {
		d.connMu.Lock()
		delete(d.upgradingPeers, peerID)
		d.connMu.Unlock()
	}()

	d.stateMu.RLock()
	peer, ok := d.peers[peerID]
	d.stateMu.RUnlock()
	if !ok {
		return
	}
	expectedPub, err := DecodeEd25519PublicKey(peer.PublicKey)
	if err != nil {
		return
	}

	upCtx, cancel := context.WithTimeout(d.ctx, 4*time.Second)
	directConn, err := d.dialQUIC(upCtx, peerID, addr, expectedPub)
	cancel()
	if err != nil {
		return
	}
	_, rtt, _ := d.magicsock.VerifiedUDPAddr(peerID, directPathFreshDuration)
	d.installActiveConn(peerID, directConn, proto.LinkDirect, addr.String(), rtt)
}

func (d *Daemon) triggerHolePunch(peer proto.NodeInfo) {
	d.stateMu.Lock()
	meta, ok := d.peerMeta[peer.ID]
	if !ok {
		meta = &peerRuntimeMeta{linkType: proto.LinkDisconnected}
		d.peerMeta[peer.ID] = meta
	}
	if time.Since(meta.lastPunch) < 1500*time.Millisecond {
		d.stateMu.Unlock()
		return
	}
	meta.lastPunch = time.Now()
	selfNAT := d.selfNAT
	selfID := d.identity.NodeID
	d.stateMu.Unlock()

	_ = d.sendSignalEnvelope(proto.SignalEnvelope{
		Type:       "punch_request",
		FromNodeID: selfID,
		ToNodeID:   peer.ID,
		Timestamp:  time.Now().Unix(),
	})
	d.magicsock.StartPunch(d.ctx, selfNAT, peer)
}

func (d *Daemon) updatePeerLinkMeta(peerID string, link proto.LinkType, remoteAddr string, rttMillis int64, lastErr string) {
	d.stateMu.Lock()
	defer d.stateMu.Unlock()
	meta, ok := d.peerMeta[peerID]
	if !ok {
		meta = &peerRuntimeMeta{}
		d.peerMeta[peerID] = meta
	}
	if link != "" {
		meta.linkType = link
	}
	if remoteAddr != "" {
		meta.remoteAddr = remoteAddr
	}
	if rttMillis >= 0 {
		meta.rttMillis = rttMillis
	}
	meta.lastError = lastErr
}

// ActivePeerLink returns the active LinkType for peerID (inspecting live QUIC connections first).
func (d *Daemon) ActivePeerLink(peerID string) (proto.LinkType, string) {
	d.connMu.Lock()
	if entry, ok := d.activeConns[peerID]; ok && entry.conn.Context().Err() == nil && !entry.draining.Load() {
		lt, ra := entry.linkType, entry.remoteAddr
		d.connMu.Unlock()
		return lt, ra
	}
	d.connMu.Unlock()

	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	if meta, ok := d.peerMeta[peerID]; ok && meta.linkType != "" {
		return meta.linkType, meta.remoteAddr
	}
	return proto.LinkDisconnected, ""
}

// PingPeer opens a PING_DIAG stream over QUIC to measure end-to-end RTT and active LinkType.
func (d *Daemon) PingPeer(ctx context.Context, peerID string) (proto.PeerRuntimeStatus, error) {
	t0 := time.Now()
	stream, resp, err := d.OpenPeerStream(ctx, peerID, proto.StreamOpenRequest{
		Kind:       proto.StreamPingDiag,
		ClientTime: t0.UnixNano(),
	})
	if err != nil {
		return d.GetPeerStatus(peerID), err
	}
	_ = stream.Close()

	rtt := time.Since(t0).Milliseconds()
	if rtt == 0 {
		rtt = 1
	}
	lt, ra := d.ActivePeerLink(peerID)
	if lt == proto.LinkDisconnected && resp.LinkType != "" {
		lt = resp.LinkType
	}
	d.updatePeerLinkMeta(peerID, lt, ra, rtt, "")
	return d.GetPeerStatus(peerID), nil
}

func (d *Daemon) GetPeerStatus(peerID string) proto.PeerRuntimeStatus {
	lt, ra := d.ActivePeerLink(peerID)
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	node := d.peers[peerID]
	var rtt int64
	var lastErr string
	if meta, ok := d.peerMeta[peerID]; ok {
		rtt = meta.rttMillis
		lastErr = meta.lastError
		if ra == "" {
			ra = meta.remoteAddr
		}
	}
	return proto.PeerRuntimeStatus{
		Node:       node,
		LinkType:   lt,
		RTTMillis:  rtt,
		RemoteAddr: ra,
		LastError:  lastErr,
	}
}

func (d *Daemon) BuildStatus() proto.DaemonStatus {
	d.stateMu.RLock()
	selfID := d.identity.NodeID
	selfPub := d.identity.PublicKey
	selfPol := cloneSelfPolicy(d.identity.SelfPolicy)
	selfNAT := d.selfNAT
	loggedIn := d.session.LoggedIn
	serverURL := d.session.ServerURL
	var userCopy *proto.UserInfo
	if d.session.User != nil {
		u := *d.session.User
		userCopy = &u
	}
	peerIDs := make([]string, 0, len(d.peers))
	for pid := range d.peers {
		peerIDs = append(peerIDs, pid)
	}
	myShares := append([]proto.ShareCodeInfo{}, d.myShares...)
	recGrants := append([]proto.ShareGrantInfo{}, d.receivedGrants...)
	d.stateMu.RUnlock()

	sort.Strings(peerIDs)
	peerStatuses := make([]proto.PeerRuntimeStatus, 0, len(peerIDs))
	for _, pid := range peerIDs {
		peerStatuses = append(peerStatuses, d.GetPeerStatus(pid))
	}

	return proto.DaemonStatus{
		Running:         true,
		Version:         DaemonVersion,
		PID:             os.Getpid(),
		LoggedIn:        loggedIn,
		ServerURL:       serverURL,
		SignalConnected: d.signalConnected.Load(),
		SelfNodeID:      selfID,
		SelfPublicKey:   selfPub,
		SelfNATType:     selfNAT,
		SelfPolicy:      selfPol,
		User:            userCopy,
		Peers:           peerStatuses,
		MyShares:        myShares,
		ReceivedGrants:  recGrants,
	}
}

// ============================================================================
// Server REST Integration & WSS Signaling (/ws/signal)
// ============================================================================

func normalizeServerURL(raw string) (string, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return "", errors.New("serverUrl is required")
	}
	if !strings.Contains(raw, "://") {
		raw = "https://" + raw
	}
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" {
		return "", fmt.Errorf("invalid serverUrl %q", raw)
	}
	u.Path = strings.TrimRight(u.Path, "/")
	u.RawQuery = ""
	u.Fragment = ""
	return u.String(), nil
}

func defaultSTUNAddrsForServer(serverURL string, override1, override2 string) (string, string) {
	s1 := strings.TrimSpace(override1)
	s2 := strings.TrimSpace(override2)
	if s1 != "" && s2 != "" {
		return s1, s2
	}
	u, err := url.Parse(serverURL)
	if err != nil || u.Hostname() == "" {
		return s1, s2
	}
	host := u.Hostname()
	if s1 == "" {
		s1 = net.JoinHostPort(host, "3478")
	}
	if s2 == "" {
		s2 = net.JoinHostPort(host, "3479")
	}
	return s1, s2
}

func (d *Daemon) refreshNATProbe(ctx context.Context, serverURL string) (proto.NATType, []proto.CandidateEndpoint, []string) {
	s1, s2 := defaultSTUNAddrsForServer(serverURL, d.cfg.STUNAddr1, d.cfg.STUNAddr2)
	probeCtx, cancel := context.WithTimeout(ctx, 2500*time.Millisecond)
	nat, cands, subnets := d.magicsock.ProbeNAT(probeCtx, s1, s2)
	cancel()

	d.stateMu.Lock()
	d.selfNAT = nat
	d.selfEndpoints = cands
	d.selfLANSubnets = subnets
	d.stateMu.Unlock()
	return nat, cands, subnets
}

func (d *Daemon) authenticate(ctx context.Context, isRegister bool, serverURL, username, password, deviceName string) (proto.DaemonStatus, error) {
	normURL, err := normalizeServerURL(serverURL)
	if err != nil {
		return d.BuildStatus(), err
	}
	endpoint := "/api/v1/auth/login"
	if isRegister {
		endpoint = "/api/v1/auth/register"
	}

	var authResp proto.AuthResponse
	if err := d.doServerJSON(ctx, normURL, "", http.MethodPost, endpoint, proto.AuthRequest{
		Username: strings.TrimSpace(username),
		Password: password,
	}, &authResp); err != nil {
		return d.BuildStatus(), err
	}

	var srvPub ed25519.PublicKey
	if authResp.ServerPublicKey != "" {
		srvPub, _ = DecodeEd25519PublicKey(authResp.ServerPublicKey)
	}

	d.stateMu.Lock()
	u := authResp.User
	d.session = &persistedSession{
		LoggedIn:        true,
		ServerURL:       normURL,
		AccessToken:     authResp.AccessToken,
		RefreshToken:    authResp.RefreshToken,
		ExpiresAt:       authResp.ExpiresAt,
		ServerPublicKey: authResp.ServerPublicKey,
		DeviceName:      strings.TrimSpace(deviceName),
		User:            &u,
	}
	d.serverPubKey = srvPub
	sessCopy := *d.session
	d.stateMu.Unlock()

	if err := saveSession(d.cfg.StateDir, &sessCopy); err != nil {
		return d.BuildStatus(), err
	}

	if err := d.syncWithServer(ctx); err != nil {
		return d.BuildStatus(), err
	}
	d.ensureSignalLoop()
	return d.BuildStatus(), nil
}

func (d *Daemon) Logout() (proto.DaemonStatus, error) {
	d.stopSignalLoop()
	d.magicsock.DisconnectRelay()

	d.connMu.Lock()
	for _, entry := range d.activeConns {
		entry.closeGracefully()
	}
	d.activeConns = make(map[string]*peerConnEntry)
	d.connMu.Unlock()

	d.stateMu.Lock()
	d.session = &persistedSession{}
	d.serverPubKey = nil
	d.peers = make(map[string]proto.NodeInfo)
	d.peerMeta = make(map[string]*peerRuntimeMeta)
	d.myShares = []proto.ShareCodeInfo{}
	d.receivedGrants = []proto.ShareGrantInfo{}
	sessCopy := *d.session
	d.stateMu.Unlock()

	err := saveSession(d.cfg.StateDir, &sessCopy)
	return d.BuildStatus(), err
}

func (d *Daemon) ensureFreshToken(ctx context.Context) (serverURL string, token string, err error) {
	d.stateMu.RLock()
	if !d.session.LoggedIn || d.session.ServerURL == "" || d.session.AccessToken == "" {
		d.stateMu.RUnlock()
		return "", "", errors.New("daemon is not logged in")
	}
	serverURL = d.session.ServerURL
	token = d.session.AccessToken
	refresh := d.session.RefreshToken
	exp := d.session.ExpiresAt
	d.stateMu.RUnlock()

	if exp > 0 && time.Now().Unix() > exp-45 && refresh != "" {
		var authResp proto.AuthResponse
		if rerr := d.doServerJSON(ctx, serverURL, "", http.MethodPost, "/api/v1/auth/refresh", map[string]string{
			"refreshToken": refresh,
		}, &authResp); rerr == nil && authResp.AccessToken != "" {
			d.stateMu.Lock()
			d.session.AccessToken = authResp.AccessToken
			if authResp.RefreshToken != "" {
				d.session.RefreshToken = authResp.RefreshToken
			}
			if authResp.ExpiresAt > 0 {
				d.session.ExpiresAt = authResp.ExpiresAt
			}
			if authResp.ServerPublicKey != "" {
				d.session.ServerPublicKey = authResp.ServerPublicKey
				if spk, derr := DecodeEd25519PublicKey(authResp.ServerPublicKey); derr == nil {
					d.serverPubKey = spk
				}
			}
			u := authResp.User
			if u.ID != "" {
				d.session.User = &u
			}
			sessCopy := *d.session
			token = d.session.AccessToken
			d.stateMu.Unlock()
			_ = saveSession(d.cfg.StateDir, &sessCopy)
			if d.magicsock != nil {
				d.magicsock.ConfigureRelay(serverURL, token, d.SelfNodeID())
			}
		}
	}
	return serverURL, token, nil
}

func (d *Daemon) provideRelayAuth(ctx context.Context, forceRefresh bool) (string, string, string, error) {
	if !forceRefresh {
		srvURL, tok, err := d.ensureFreshToken(ctx)
		if err != nil {
			return "", "", "", err
		}
		return srvURL, tok, d.SelfNodeID(), nil
	}
	d.stateMu.RLock()
	srvURL := d.session.ServerURL
	d.stateMu.RUnlock()
	if srvURL == "" {
		return "", "", "", errors.New("daemon is not logged in")
	}
	tok, err := d.forceRefreshToken(ctx, srvURL)
	if err != nil {
		return "", "", "", err
	}
	return srvURL, tok, d.SelfNodeID(), nil
}

func (d *Daemon) syncWithServer(ctx context.Context) error {
	serverURL, token, err := d.ensureFreshToken(ctx)
	if err != nil {
		return err
	}

	nat, cands, subnets := d.refreshNATProbe(ctx, serverURL)

	host, _ := os.Hostname()
	if host == "" {
		host = "sshmon-node"
	}

	d.stateMu.RLock()
	nodeID := d.identity.NodeID
	pubB64 := d.identity.PublicKey
	policy := cloneSelfPolicy(d.identity.SelfPolicy)
	devName := d.session.DeviceName
	d.stateMu.RUnlock()

	if devName == "" {
		devName = host
	}

	var registered proto.NodeInfo
	regReq := proto.RegisterNodeRequest{
		NodeID:     nodeID,
		Name:       devName,
		Hostname:   host,
		OSType:     runtime.GOOS,
		Version:    DaemonVersion,
		PublicKey:  pubB64,
		NATType:    nat,
		Endpoints:  cands,
		LANSubnets: subnets,
		Policy:     policy,
	}
	if err := d.doServerJSON(ctx, serverURL, token, http.MethodPost, "/api/v1/nodes/register", regReq, &registered); err != nil {
		return err
	}

	if registered.ID != "" && registered.ID != nodeID {
		newCert, cerr := BuildNodeTLSCertificate(d.privKey, registered.ID)
		d.stateMu.Lock()
		d.identity.NodeID = registered.ID
		if cerr == nil {
			d.tlsCert = newCert
		}
		idCopy := *d.identity
		d.stateMu.Unlock()
		d.magicsock.SetSelfNodeID(registered.ID)
		_ = saveIdentity(d.cfg.StateDir, &idCopy)
	}

	d.magicsock.ConfigureRelay(serverURL, token, d.SelfNodeID())

	if err := d.refreshDirectoryFromServer(ctx); err != nil {
		return err
	}
	return nil
}

func (d *Daemon) refreshDirectoryFromServer(ctx context.Context) error {
	serverURL, token, err := d.ensureFreshToken(ctx)
	if err != nil {
		return err
	}

	var nodesResp struct {
		Nodes []proto.NodeInfo `json:"nodes"`
	}
	if err := d.doServerJSON(ctx, serverURL, token, http.MethodGet, "/api/v1/nodes", nil, &nodesResp); err != nil {
		return err
	}

	var sharesResp struct {
		Created        []proto.ShareCodeInfo  `json:"created"`
		GrantsGiven    []proto.ShareGrantInfo `json:"grantsGiven"`
		GrantsReceived []proto.ShareGrantInfo `json:"grantsReceived"`
	}
	_ = d.doServerJSON(ctx, serverURL, token, http.MethodGet, "/api/v1/shares", nil, &sharesResp)

	selfID := d.SelfNodeID()
	d.stateMu.Lock()
	nextPeers := make(map[string]proto.NodeInfo)
	for _, n := range nodesResp.Nodes {
		if n.ID == "" || n.ID == selfID {
			continue
		}
		nextPeers[n.ID] = n
		if _, ok := d.peerMeta[n.ID]; !ok {
			d.peerMeta[n.ID] = &peerRuntimeMeta{linkType: proto.LinkDisconnected}
		}
	}
	d.peers = nextPeers
	if sharesResp.Created != nil {
		d.myShares = sharesResp.Created
	} else {
		d.myShares = []proto.ShareCodeInfo{}
	}
	if sharesResp.GrantsReceived != nil {
		d.receivedGrants = sharesResp.GrantsReceived
	} else {
		d.receivedGrants = []proto.ShareGrantInfo{}
	}
	d.stateMu.Unlock()
	return nil
}

func (d *Daemon) forceRefreshToken(ctx context.Context, serverURL string) (string, error) {
	d.stateMu.RLock()
	refresh := d.session.RefreshToken
	d.stateMu.RUnlock()
	if strings.TrimSpace(refresh) == "" {
		return "", errors.New("missing refresh token")
	}

	var authResp proto.AuthResponse
	if _, err := d.doServerJSONWithStatus(ctx, serverURL, "", http.MethodPost, "/api/v1/auth/refresh", map[string]string{
		"refreshToken": refresh,
	}, &authResp); err != nil {
		return "", err
	}
	if authResp.AccessToken == "" {
		return "", errors.New("empty access token in refresh response")
	}

	d.stateMu.Lock()
	d.session.AccessToken = authResp.AccessToken
	if authResp.RefreshToken != "" {
		d.session.RefreshToken = authResp.RefreshToken
	}
	if authResp.ExpiresAt > 0 {
		d.session.ExpiresAt = authResp.ExpiresAt
	}
	if authResp.ServerPublicKey != "" {
		d.session.ServerPublicKey = authResp.ServerPublicKey
		if spk, derr := DecodeEd25519PublicKey(authResp.ServerPublicKey); derr == nil {
			d.serverPubKey = spk
		}
	}
	u := authResp.User
	if u.ID != "" {
		d.session.User = &u
	}
	sessCopy := *d.session
	newToken := d.session.AccessToken
	d.stateMu.Unlock()

	_ = saveSession(d.cfg.StateDir, &sessCopy)
	if d.magicsock != nil {
		d.magicsock.ConfigureRelay(serverURL, newToken, d.SelfNodeID())
	}
	return newToken, nil
}

func (d *Daemon) doAuthedServerJSON(ctx context.Context, method, path string, reqBody any, respOut any) (int, error) {
	serverURL, token, err := d.ensureFreshToken(ctx)
	if err != nil {
		return http.StatusUnauthorized, err
	}
	status, err := d.doServerJSONWithStatus(ctx, serverURL, token, method, path, reqBody, respOut)
	if err != nil && status == http.StatusUnauthorized {
		if refreshedToken, rerr := d.forceRefreshToken(ctx, serverURL); rerr == nil && refreshedToken != "" {
			return d.doServerJSONWithStatus(ctx, serverURL, refreshedToken, method, path, reqBody, respOut)
		}
	}
	return status, err
}

func (d *Daemon) doServerJSON(ctx context.Context, serverURL, bearerToken, method, path string, reqBody any, respOut any) error {
	_, err := d.doServerJSONWithStatus(ctx, serverURL, bearerToken, method, path, reqBody, respOut)
	return err
}

func (d *Daemon) doServerJSONWithStatus(ctx context.Context, serverURL, bearerToken, method, path string, reqBody any, respOut any) (int, error) {
	var bodyReader io.Reader
	if reqBody != nil {
		raw, err := json.Marshal(reqBody)
		if err != nil {
			return 0, err
		}
		bodyReader = bytes.NewReader(raw)
	}
	fullURL := strings.TrimRight(serverURL, "/") + path
	req, err := http.NewRequestWithContext(ctx, method, fullURL, bodyReader)
	if err != nil {
		return 0, err
	}
	if reqBody != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	req.Header.Set("Accept", "application/json")
	if bearerToken != "" {
		req.Header.Set("Authorization", "Bearer "+bearerToken)
	}

	resp, err := d.httpClient.Do(req)
	if err != nil {
		return http.StatusBadGateway, err
	}
	defer resp.Body.Close()

	respBytes, err := io.ReadAll(io.LimitReader(resp.Body, 4*1024*1024))
	if err != nil {
		return resp.StatusCode, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		var errEnv struct {
			Error string `json:"error"`
		}
		if json.Unmarshal(respBytes, &errEnv) == nil && errEnv.Error != "" {
			return resp.StatusCode, errors.New(errEnv.Error)
		}
		return resp.StatusCode, fmt.Errorf("server HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(respBytes)))
	}
	if respOut != nil && len(bytes.TrimSpace(respBytes)) > 0 {
		if err := json.Unmarshal(respBytes, respOut); err != nil {
			return resp.StatusCode, fmt.Errorf("decode response from %s: %w", path, err)
		}
	}
	return resp.StatusCode, nil
}

func (d *Daemon) ensureSignalLoop() {
	d.sigMu.Lock()
	if d.sigLoopCancel != nil {
		d.sigMu.Unlock()
		return
	}
	sigCtx, cancel := context.WithCancel(d.ctx)
	d.sigLoopCancel = cancel
	d.sigMu.Unlock()

	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		d.runSignalLoop(sigCtx)
	}()
}

func (d *Daemon) stopSignalLoop() {
	d.sigMu.Lock()
	cancel := d.sigLoopCancel
	d.sigLoopCancel = nil
	conn := d.sigConn
	d.sigConn = nil
	d.sigMu.Unlock()

	d.signalConnected.Store(false)
	if cancel != nil {
		cancel()
	}
	if conn != nil {
		_ = conn.Close()
	}
}

func (d *Daemon) runSignalLoop(ctx context.Context) {
	backoff := 400 * time.Millisecond

	for {
		select {
		case <-ctx.Done():
			return
		default:
		}

		serverURL, token, err := d.ensureFreshToken(ctx)
		if err == nil {
			selfID := d.SelfNodeID()
			d.magicsock.ConfigureRelay(serverURL, token, selfID)

			q := url.Values{}
			q.Set("token", token)
			q.Set("nodeId", selfID)
			wsURL, uerr := toWebSocketURL(serverURL, "/ws/signal", q)
			if uerr == nil {
				hdr := http.Header{}
				hdr.Set("Authorization", "Bearer "+token)
				dialer := d.wsDialer
				if dialer == nil {
					dialer = &websocket.Dialer{HandshakeTimeout: 8 * time.Second}
				}
				conn, wsResp, derr := dialer.DialContext(ctx, wsURL, hdr)
				if derr != nil && wsResp != nil && wsResp.StatusCode == http.StatusUnauthorized {
					if refreshed, rerr := d.forceRefreshToken(ctx, serverURL); rerr == nil && refreshed != "" {
						q.Set("token", refreshed)
						if retryURL, uerr2 := toWebSocketURL(serverURL, "/ws/signal", q); uerr2 == nil {
							hdr.Set("Authorization", "Bearer "+refreshed)
							conn, _, derr = dialer.DialContext(ctx, retryURL, hdr)
						}
					}
				}
				if derr == nil {
					backoff = 400 * time.Millisecond
					d.handleSignalSession(ctx, conn)
				}
			}
		}

		timer := time.NewTimer(backoff)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
		if backoff < 5*time.Second {
			backoff *= 2
		}
	}
}

func (d *Daemon) handleSignalSession(ctx context.Context, conn *websocket.Conn) {
	d.sigMu.Lock()
	d.sigConn = conn
	d.sigMu.Unlock()
	d.signalConnected.Store(true)
	d.signalMetricsNs.Store(int64(d.cfg.SignalMetricsInterval))

	defer func() {
		d.signalConnected.Store(false)
		d.sigMu.Lock()
		if d.sigConn == conn {
			d.sigConn = nil
		}
		d.sigMu.Unlock()
		_ = conn.Close()
	}()

	// Send initial hello with latest NATType, candidate endpoints, and physical LAN subnets
	d.stateMu.RLock()
	hello := proto.SignalEnvelope{
		Type:       "hello",
		FromNodeID: d.identity.NodeID,
		NATType:    d.selfNAT,
		Endpoints:  append([]proto.CandidateEndpoint(nil), d.selfEndpoints...),
		LANSubnets: append([]string(nil), d.selfLANSubnets...),
		Timestamp:  time.Now().Unix(),
	}
	d.stateMu.RUnlock()
	_ = d.sendSignalEnvelope(hello)

	done := make(chan struct{})
	defer close(done)
	go func() {
		select {
		case <-ctx.Done():
			_ = conn.Close()
		case <-done:
		}
	}()

	// Lightweight adaptive host metrics piggyback over /ws/signal (~100 bytes)
	go d.runSignalMetricsPiggyback(ctx, done)

	for {
		var env proto.SignalEnvelope
		if err := conn.ReadJSON(&env); err != nil {
			return
		}
		d.processSignalEnvelope(env)
	}
}

func (d *Daemon) runSignalMetricsPiggyback(ctx context.Context, done <-chan struct{}) {
	sampler := newScalarMetricsSampler()

	emitIfAllowed := func() {
		if !d.GetSelfPolicy().AllowHostMetrics {
			return
		}
		sample := sampler.Sample(time.Now().UTC())
		_ = d.sendSignalEnvelope(proto.SignalEnvelope{
			Type:    "metrics",
			Metrics: &sample,
		})
	}

	// Send initial snapshot promptly after joining /ws/signal when AllowHostMetrics is enabled
	emitIfAllowed()

	timer := time.NewTimer(d.CurrentSignalMetricsInterval())
	defer timer.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-done:
			return
		case <-d.signalMetricsWakeCh:
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			emitIfAllowed()
			timer.Reset(d.CurrentSignalMetricsInterval())
		case <-timer.C:
			emitIfAllowed()
			timer.Reset(d.CurrentSignalMetricsInterval())
		}
	}
}

func (d *Daemon) sendSignalEnvelope(env proto.SignalEnvelope) error {
	d.sigMu.Lock()
	conn := d.sigConn
	d.sigMu.Unlock()
	if conn == nil {
		return errors.New("signal websocket not connected")
	}
	d.sigWriteMu.Lock()
	defer d.sigWriteMu.Unlock()
	_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	return conn.WriteJSON(env)
}

func (d *Daemon) processSignalEnvelope(env proto.SignalEnvelope) {
	selfID := d.SelfNodeID()

	switch env.Type {
	case "peers_snapshot":
		d.stateMu.Lock()
		next := make(map[string]proto.NodeInfo)
		for _, p := range env.Peers {
			if p.ID == "" || p.ID == selfID {
				continue
			}
			next[p.ID] = p
			if _, ok := d.peerMeta[p.ID]; !ok {
				d.peerMeta[p.ID] = &peerRuntimeMeta{linkType: proto.LinkDisconnected}
			}
		}
		d.peers = next
		d.stateMu.Unlock()

	case "peer_update":
		if env.Node != nil && env.Node.ID != "" && env.Node.ID != selfID {
			d.UpsertPeer(*env.Node)
		}

	case "punch_start":
		d.magicsock.WakeRelay()
		if env.FromNodeID != "" && env.FromNodeID != selfID {
			d.stateMu.Lock()
			peer := d.peers[env.FromNodeID]
			peer.ID = env.FromNodeID
			if env.NATType != "" {
				peer.NATType = env.NATType
			}
			if len(env.Endpoints) > 0 {
				peer.Endpoints = env.Endpoints
			}
			d.peers[env.FromNodeID] = peer
			selfNAT := d.selfNAT
			d.stateMu.Unlock()
			d.magicsock.StartPunch(d.ctx, selfNAT, peer)
		}

	case "grant_revoked":
		d.RevokeGrantOrShare(env.GrantID, env.ShareID)

	case "policy_updated":
		if env.Node != nil {
			if env.Node.ID == selfID {
				_ = d.SetSelfPolicyLocal(proto.NodeSelfPolicy{
					AllowHostMetrics: env.Node.AllowHostMetrics,
					AllowHostPTY:     env.Node.AllowHostPTY,
					ActAsConnector:   env.Node.ActAsConnector,
					SubnetPolicy:     env.Node.SubnetPolicy,
				})
			} else {
				d.UpsertPeer(*env.Node)
			}
		}

	case "metrics_rate":
		if env.IntervalSeconds > 0 {
			sec := env.IntervalSeconds
			if sec < 1 {
				sec = 1
			}
			if sec > 120 {
				sec = 120
			}
			newDur := time.Duration(sec) * time.Second
			prev := d.signalMetricsNs.Swap(int64(newDur))
			if prev != int64(newDur) {
				d.wakeSignalMetricsLoop()
			}
		}

	case "ping":
		_ = d.sendSignalEnvelope(proto.SignalEnvelope{
			Type:       "pong",
			FromNodeID: selfID,
			Timestamp:  time.Now().Unix(),
		})
	}
}

// Helper used by control.go for parsing optional query integers.
func parseUint16Query(s string, fallback uint16) uint16 {
	v, err := strconv.Atoi(strings.TrimSpace(s))
	if err != nil || v <= 0 || v > 65535 {
		return fallback
	}
	return uint16(v)
}
