// Package connsvc serves the AirTTY connection management API for daemon and
// in-process hosts.
package connsvc

import (
	"context"
	"io"
	"net"
	"net/http"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/proto"
	"sshmon/mesh/ptyhost"
	"sshmon/mesh/sshcore"
)

// Hooks supplies the host capabilities and persistence used by Service.
// Mesh hooks may be nil on hosts without a Mesh session.
type Hooks struct {
	ClientVersion     string
	AgentCapabilities func() []string
	StateDir          string
	Caps              conn.PlatformCaps
	SSHConfig         conn.SSHConfigResolver
	SelfNodeID        func() string
	PeerLookup        func(peerID string) (conn.PeerRouteState, bool)
	DialPeerSubnet    func(ctx context.Context, peerID, addr string) (net.Conn, error)
	DialPeerHostSSH   func(ctx context.Context, peerID string) (net.Conn, error)
	DialTCP           func(ctx context.Context, network, addr string, opts bypass.DialOptions) (net.Conn, bypass.Bound, error)
	// BindPeerControl pins hello and PTY commands to the very same transport.
	BindPeerControl func(context.Context, string, proto.StreamOpenRequest) (PeerControlLink, error)
	// OpenPeerStream returns a classified error for any rejected or failed open.
	// Its transport also classifies read and write failures and preserves EOF.
	// A PEER_SFTP transport implements CloseWrite for half-closed transfers.
	OpenPeerStream         func(ctx context.Context, peerID string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error)
	PeerStreamRoute        func(peerID string, stream io.ReadWriteCloser, response proto.StreamOpenResponse) proto.RouteInfo
	WatchPeerStreamUpgrade func(peerID string, stream io.ReadWriteCloser) (<-chan struct{}, func())
	ProbePeer              func(context.Context, string) (proto.RouteInfo, error)
	StartLocalForward      func(ctx context.Context, peerID string, remotePort, localPort int) (proto.LocalForwardStatus, error)
	StopLocalForward       func(id string, localPort int) error
	DrainLocalForward      func(id string) error
	ListLocalForwards      func(peerID string) []proto.LocalForwardStatus
	LocalPTYCaller         func() (ptyhost.Caller, error)
	PTYHost                *ptyhost.Host
	Executable             string
	ControlSocket          string
	RefreshMeshNetwork     func()
}

// Service owns the shared connection runtime. Hosts own authentication of the
// transport and the lifetime of resources passed in Hooks.
type Service struct {
	peerControl     peerControlCache
	hooks           Hooks
	prefs           *preferenceStore
	egressPolicy    *bypass.PolicyResolver
	stopEgressPrefs func()
	pool            *sshcore.Pool
	businesses      businessRegistry
	forwards        *sshcore.ForwardManager
	forwardRules    forwardRegistry
	prompts         *conn.Broker
	trust           *conn.FileTrustStore
	dialer          *conn.NetDialer
	planner         *conn.RoutePlanner
	lifecycle       *conn.SessionLifecycle
	// The SSH shell lifecycle survives any number of ticketed attachments.
	ptyLifecycle *conn.SessionLifecycle
	sshHost      *ptyhost.Host
	events       *eventHub
	handler      http.Handler
	masters      *openssh.MasterManager
	masterErr    error

	ctx       context.Context
	cancel    context.CancelFunc
	closeOnce sync.Once

	mu                    sync.Mutex
	sessions              map[string]*session
	tickets               map[string]*ticket
	helpers               map[[32]byte]*helperGrant
	sshWork               sync.WaitGroup
	streamWork            sync.WaitGroup
	now                   func() time.Time
	onPeerInputWaitingLeg func(ackedGen uint64, opened bool)
}

// New creates the connection runtime and its management handler.
func New(h Hooks) (*Service, error) {
	var trustPath string
	var opts []conn.TrustStoreOption
	if dir := strings.TrimSpace(h.StateDir); dir != "" {
		trustPath = filepath.Join(dir, "known_hosts")
	} else {
		opts = append(opts, conn.WithUserKnownHostsPath(""))
	}
	trust, err := conn.NewFileTrustStore(trustPath, opts...)
	if err != nil {
		return nil, err
	}
	prefs, err := newPreferenceStore(strings.TrimSpace(h.StateDir), h.Caps)
	if err != nil {
		return nil, err
	}
	if h.Caps.OpenSSH && h.SSHConfig == nil {
		h.SSHConfig = conn.NewOpenSSHConfigResolver()
	}

	ctx, cancel := context.WithCancel(context.Background())
	pool := sshcore.NewPool()
	lifecycle := conn.NewLifecycle(conn.LifecycleConfig{
		OnSleep: func() { pool.SetKeepalivePaused(true) },
		OnWake: func() {
			pool.SetKeepalivePaused(false)
			pool.TriggerProbeNow()
		},
		OnNetworkChanged: pool.TriggerProbeNow,
	})
	egressPolicy := bypass.NewPolicyResolver(prefs.egressSnapshot)
	s := &Service{
		businesses: businessRegistry{account: accountBinding{scope: "local", gen: 1}},
		hooks:      h, prefs: prefs, egressPolicy: egressPolicy, pool: pool, trust: trust, lifecycle: lifecycle,
		forwards: sshcore.NewForwardManager(pool, lifecycle.ForwardReconnectPolicy()),
		prompts:  conn.NewPromptBroker(),
		dialer: conn.NewNetDialer(conn.NetDialerConfig{
			MeshSubnet: h.DialPeerSubnet, MeshHostSSH: h.DialPeerHostSSH, TCP: h.DialTCP,
			EgressPolicy: egressPolicy,
		}),
		ctx: ctx, cancel: cancel, now: time.Now,
		sessions: make(map[string]*session),
		tickets:  make(map[string]*ticket),
		helpers:  make(map[[32]byte]*helperGrant),
	}
	// The trust store's write entry is the single trust revision commit
	// point; invalidate every dependent scope.
	trust.SetRevisionObserver(func(c conn.TrustRevisionChange) { s.pool.DisconnectTrust(c.Host, c.Port) })
	// Prune idle pooled transports and dormant OpenSSH masters ONLY for scopes whose
	// effective egress policy actually changed; active sessions continue undisturbed and
	// new sessions under the updated policy use a distinct ConnKey without ErrScopeInvalidated.
	var egressPolicyInit bool
	var prevPrefs conn.Preferences
	s.stopEgressPrefs = s.OnPreferencesChanged(func(next conn.Preferences) {
		if !egressPolicyInit {
			egressPolicyInit, prevPrefs = true, clonePreferences(next)
			return
		}
		prev := prevPrefs
		prevPrefs = clonePreferences(next)
		oldPolicy := bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
			return conn.EgressPolicySnapshot(h.Caps, prev)
		})
		newPolicy := bypass.NewPolicyResolver(func() bypass.PolicySnapshot {
			return conn.EgressPolicySnapshot(h.Caps, next)
		})
		s.pool.PruneIdleEgress(func(info sshcore.EgressScopeInfo) bool {
			if info.IsMesh {
				oldDec := oldPolicy.ResolveDialPolicy(bypass.EgressMeshPeer, "")
				newDec := newPolicy.ResolveDialPolicy(bypass.EgressMeshPeer, "")
				return oldDec.Mode != newDec.Mode || oldDec.AllowPublicDNSFallback != newDec.AllowPublicDNSFallback
			}
			oldDec := bypass.ApplyDirectSSHOverride(
				oldPolicy.ResolveDialPolicy(bypass.EgressDirectSSH, info.CanonicalHostKey),
				h.Caps.BypassTUN, prev.StrictEgress, info.BypassOverride,
			)
			newDec := bypass.ApplyDirectSSHOverride(
				newPolicy.ResolveDialPolicy(bypass.EgressDirectSSH, info.CanonicalHostKey),
				h.Caps.BypassTUN, next.StrictEgress, info.BypassOverride,
			)
			return oldDec.Mode != newDec.Mode || oldDec.AllowPublicDNSFallback != newDec.AllowPublicDNSFallback
		})
	})
	s.initOpenSSH()
	s.planner = conn.NewPlanner(conn.PlannerConfig{
		Caps: h.Caps, SSHConfig: h.SSHConfig, SelfNodeID: h.SelfNodeID,
		PeerLookup: h.PeerLookup, Preferences: s.Preferences, EgressPolicy: egressPolicy,
	})
	s.events = newEventHub(s.lifecycle)
	s.ptyLifecycle = conn.NewLifecycle(conn.LifecycleConfig{})
	s.sshHost = h.PTYHost
	if h.PTYHost != nil {
		h.PTYHost.SetObserver(s.events.publishPTY)
	} else {
		// cbridge on iOS can host direct SSH only for the life of this process.
		// It exposes neither local shells nor a local session inventory.
		s.sshHost = ptyhost.NewHost()
	}
	s.handler = s.ControlMiddleware(s.managementHandler())
	return s, nil
}

// Close stops requests, pending tickets, sessions, and connection resources.
func (s *Service) Close() {
	s.closeOnce.Do(func() {
		if s.stopEgressPrefs != nil {
			s.stopEgressPrefs()
		}
		s.cancel()
		s.mu.Lock()
		for id, entry := range s.sessions {
			if entry.close != nil {
				entry.close(false)
			} else {
				s.removeSessionLocked(id, nil)
			}
		}
		for token, t := range s.tickets {
			if t.timer != nil {
				t.timer.Stop()
			}

			delete(s.tickets, token)
		}
		var helpers []*helperGrant
		for _, g := range s.helpers {
			helpers = append(helpers, g)
		}
		s.mu.Unlock()
		for _, g := range helpers {
			g.clearAuthAll()
		}
		// Closing pooled transports unblocks channel I/O while stream handlers
		// finish publishing their terminal events.
		s.pool.Close()
		s.streamWork.Wait()
		if s.hooks.PTYHost != nil {
			s.hooks.PTYHost.SetObserver(nil)
		} else {
			s.sshHost.CloseAll()
		}
		s.ptyLifecycle.Close()
		s.events.Close()
		s.sshWork.Wait()
		s.forwardRules.closeAll()
		if s.masters != nil {
			s.masters.Close()
		}
		s.prompts.Close()
		s.lifecycle.Close()
		s.forwards.CloseAll()
	})
}

// Handler returns the management API, mounted at /v1/conn/ by the host.
func (s *Service) Handler() http.Handler { return s.handler }

// NotifyEnvironment forwards host events to SSH and schedules Mesh discovery when needed.
func (s *Service) NotifyEnvironment(event conn.EnvEvent) {
	s.lifecycle.NotifyEnvironment(event)
	s.ptyLifecycle.NotifyEnvironment(event)
	if s.hooks.RefreshMeshNetwork != nil && (event == conn.EnvWake || event == conn.EnvNetworkChanged) {
		s.hooks.RefreshMeshNetwork()
	}
}

// EgressPolicy returns the single centralized HARD-P0-5 egress policy owned by Service.
func (s *Service) EgressPolicy() bypass.EgressPolicy {
	return s.egressPolicy
}

func (s *Service) dialOptions(req sshcore.ConnectionRequest, sid string) sshcore.DialOptions {
	opts := sshcore.DialOptions{
		Transport: s.dialer.Transport(),
		TrustAddress: func(req sshcore.ConnectionRequest) (string, int) {
			host, port, _ := conn.TrustNameForRequest(req)
			return host, port
		},
	}
	var broker conn.PromptBroker
	sid = strings.TrimSpace(sid)
	if sid != "" {
		broker = s.prompts
		opts.Broker = s.prompts
		opts.PromptSessionID = sid
	}
	opts.HostKeyCallback = s.trust.HostKeyCallbackForRequest(req, broker, sid, sid != "")
	opts.BackgroundHostKeyCallback = s.trust.HostKeyCallbackForRequest(req, nil, "", false)
	return opts
}
