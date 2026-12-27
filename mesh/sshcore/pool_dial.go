package sshcore

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

type dialedSSH struct {
	client                               *ssh.Client
	rawConn                              net.Conn
	jumpPooled                           *PooledClient
	serverVersion                        string
	hostKeyAlgorithm, hostKeyFingerprint string
	trustHost                            string
	trustPort                            int
	authMethods                          []string
	handshakeRTTMs                       int
	hasHandshakeRTT                      bool
}

func (d *dialedSSH) closeAll() {
	if d == nil {
		return
	}
	if d.client != nil {
		_ = d.client.Close()
	}
	if d.rawConn != nil {
		_ = d.rawConn.Close()
	}
	if d.jumpPooled != nil {
		d.jumpPooled.Release()
	}
}

func buildUpstreamJumpRequest(req ConnectionRequest, hops []JumpConfig) ConnectionRequest {
	inner := hops[len(hops)-1]
	outer := append([]JumpConfig(nil), hops[:len(hops)-1]...)

	var chainParts []string
	for _, h := range hops {
		chainParts = append(chainParts, canonicalEndpointKey(h.Host, h.Port, h.Username, h.ID))
	}
	if peer := strings.TrimSpace(req.PeerNodeID); peer != "" {
		chainParts = append(chainParts, "peer:"+peer+":"+NormalizePeerRoute(req.PeerRoute))
	}
	sum := sha256.Sum256([]byte(strings.Join(chainParts, "->")))
	jumpSrvID := "jump:" + hex.EncodeToString(sum[:8])
	if id := strings.TrimSpace(inner.ID); id != "" && len(outer) == 0 && strings.TrimSpace(req.PeerNodeID) == "" {
		jumpSrvID = "jump:" + id
	}

	upstream := ConnectionRequest{
		ServerID:                       jumpSrvID,
		Host:                           inner.Host,
		Port:                           inner.Port,
		Username:                       inner.Username,
		AuthMethod:                     inner.AuthMethod,
		PrivateKeyPath:                 inner.PrivateKeyPath,
		IdentityFiles:                  inner.IdentityFiles,
		CertificatePath:                inner.CertificatePath,
		IdentityAgent:                  inner.IdentityAgent,
		ExternalKeys:                   inner.ExternalKeys,
		ExpectedPublicKey:              inner.ExpectedPublicKey,
		RequireInlinePrivateKey:        inner.RequireInlinePrivateKey,
		RequireInlineCertificate:       inner.RequireInlineCertificate,
		ExpectedCertificateFingerprint: inner.ExpectedCertificateFingerprint,
		CredentialRevision:             inner.CredentialRevision,
		KnownHostsPath:                 req.KnownHostsPath,
		TimeoutSeconds:                 req.TimeoutSeconds,
		BypassTUN:                      req.BypassTUN,
		CanonicalHostKey:               req.CanonicalHostKey,
		EgressMode:                     req.EgressMode,
		AllowPublicDNSFallback:         req.AllowPublicDNSFallback,
		BypassOverride:                 req.BypassOverride,
		PeerNodeID:                     req.PeerNodeID,
		PeerRoute:                      req.PeerRoute,
		JumpChain:                      outer,
		DialCommand:                    req.DialCommand,
	}
	if innerIndex := len(hops) - 1; innerIndex < len(req.JumpAliases) {
		upstream.SSHConfigAlias = req.JumpAliases[innerIndex]
		upstream.JumpAliases = req.JumpAliases[:innerIndex]
	}
	return upstream
}

// Each prefix has an independent flight and owns its upstream lease.
type chainDial struct {
	pool    *Pool
	attempt *authAttempt
	opts    DialOptions
	header  identityHeader
	decl    []endpointIdentity // hops outer→inner, then the target
	want    AuthIdentity       // Recover only: the identity that must be reproduced
	origin  TransportChain     // Recover only: the generations the authorization lost
	hops    []JumpConfig       // the request's effective jump chain (material for transit borrowing)
	flight  *dialFlight
	results []EndpointAuthResult
}

// dial authenticates the endpoint at level (hop index, or len(decl)-1 for the
// target) and records the factors the server accepted.
func (d *chainDial) dial(ctx context.Context, req ConnectionRequest, level int, hopIdx *int, promptServerID string) (*dialedSSH, error) {
	hops, err := EffectiveJumpChain(req)
	if err != nil {
		return nil, err
	}
	isJumpHop := hopIdx != nil
	isHostSSH := IsHostSSHRoute(req.PeerRoute) && len(hops) == 0
	displayHost, khHost, khPort := resolveTargetHostKeyIdentity(req)
	port := normalizePort(req.Port)
	user := strings.TrimSpace(req.Username)
	timeout := normalizeTimeout(req.TimeoutSeconds)
	targetAddr := net.JoinHostPort(displayHost, strconv.Itoa(port))
	handshakeAddr := net.JoinHostPort(khHost, strconv.Itoa(khPort))

	dialed := &dialedSSH{}
	hsStart := time.Now()
	if len(hops) > 0 {
		upstreamReq := buildUpstreamJumpRequest(req, hops)
		lease, raw, jErr := d.tunnel(ctx, upstreamReq, len(hops)-1, promptServerID, targetAddr, timeout)
		if jErr != nil {
			return nil, jErr
		}
		dialed.jumpPooled, dialed.rawConn = lease, raw
	} else {
		dialCtx, cancelDial := context.WithTimeout(ctx, timeout)
		dialed.rawConn, err = dialTransport(dialCtx, targetAddr, timeout, hintFor(req), d.opts)
		cancelDial()
		if err != nil {
			if isHostSSH {
				return nil, fmt.Errorf("dial host SSH peer %s: %w", strings.TrimSpace(req.PeerNodeID), err)
			}
			return nil, fmt.Errorf("dial %s: %w", targetAddr, err)
		}
	}

	hsTimeout := timeout
	if d.opts.Broker != nil {
		hsTimeout = 3 * time.Minute
	}
	hsCtx, cancelHS := context.WithTimeout(ctx, hsTimeout)
	defer cancelHS()

	obs := newAuthObserver()
	spec := authSpecFromRequest(req, promptServerID, hopIdx, displayHost, port, d.opts)
	spec.IdentityRecord = d.decl[level].recordID
	// Pin the file snapshot used for lookup, including replacement between
	// declaration and the server's first public-key request.
	if ep := d.decl[level]; ep.certPath != "" && len(ep.fileCerts) == 1 && spec.ExpectedCertificateFingerprint == "" {
		spec.ExpectedCertificateFingerprint = ep.fileCerts[0]
	}
	if spec.pull != nil {
		spec.pull.endpoint.RecordID = spec.IdentityRecord
	}
	if !d.want.IsZero() && !d.pool.hasFreshDemand(d.flight) {
		spec.Allowed, spec.Restricted = d.want.endpoints[level].factors, true
	}
	sched, ep, err := newEndpointScheduler(d.attempt, spec, d.opts.Broker, d.opts.PromptSessionID, obs)
	if err != nil {
		dialed.closeAll()
		return nil, err
	}
	defer ep.revoke()

	var seenAlgo, seenFP string
	hk := wrapHostKeyCallback(hsCtx, promptServerID, isJumpHop, hopIdx, khHost, khPort, user, d.opts, func(algo, fp string) {
		seenAlgo, seenFP = algo, fp
	})
	client, serverVer, result, err := handshakeSSH(hsCtx, d.attempt, dialed.rawConn, handshakeAddr, user, sched, hk, timeout, d.opts.Broker != nil)
	if err != nil {
		dialed.closeAll()
		return nil, err
	}
	// Only factors the server accepted enter the identity (K1-5, K7-2).
	d.decl[level].factors = result.factors
	// Preserve the verified revision for comparison with the declaration at commit.
	if d.opts.Identity.Trust != nil {
		trustHop := -1
		if hopIdx != nil {
			trustHop = *hopIdx
		}
		d.decl[level].trust.Revision = d.opts.Identity.Trust(trustHop).Revision
	}
	d.decl[level].agentServed = result.agentServed
	if result.unprovable {
		d.decl[level].unprovable = newUnprovableNonce()
	}
	d.results = append(d.results, EndpointAuthResult{Index: level, PasswordAccepted: result.passwordAccepted, PromptID: result.passwordPromptID})
	ep.revoke()

	dialed.client = client
	dialed.serverVersion = serverVer
	dialed.hostKeyAlgorithm, dialed.hostKeyFingerprint = seenAlgo, seenFP
	dialed.trustHost, dialed.trustPort = poolTrustAddress(req, d.opts)
	dialed.authMethods = obs.list()
	dialed.handshakeRTTMs = max(0, int(time.Since(hsStart).Round(time.Millisecond)/time.Millisecond))
	dialed.hasHandshakeRTT = true
	return dialed, nil
}

// tunnel returns a lease on hop idx's transit transport and a channel through
// it to targetAddr.
func (d *chainDial) tunnel(ctx context.Context, upstreamReq ConnectionRequest, idx int, promptServerID, targetAddr string, timeout time.Duration) (*PooledClient, net.Conn, error) {
	hopAddr := net.JoinHostPort(strings.TrimSpace(upstreamReq.Host), strconv.Itoa(normalizePort(upstreamReq.Port)))
	for try := 0; try < 2; try++ {
		lease, err := d.transit(ctx, upstreamReq, idx, promptServerID)
		if err != nil {
			return nil, nil, fmt.Errorf("jump host %s: %w", hopAddr, err)
		}
		tunnelCtx, cancel := context.WithTimeout(ctx, timeout)
		c, dErr := lease.Client().DialContext(tunnelCtx, "tcp", targetAddr)
		cancel()
		if dErr == nil {
			return lease, c, nil
		}
		// A borrowed transit transport may die just as we dial through it.
		borrowed := !lease.fresh
		if try == 0 && borrowed && (!lease.IsAlive() || errors.Is(dErr, io.EOF) || errors.Is(dErr, net.ErrClosed)) {
			if _, dead, _ := lease.entry.probeAlive(ctx, 2*time.Second); dead || !lease.IsAlive() {
				lease.Invalidate()
				continue
			}
		}
		lease.Release()
		return nil, nil, fmt.Errorf("jump tunnel to %s: %w", targetAddr, dErr)
	}
	return nil, nil, fmt.Errorf("jump tunnel to %s: %w", targetAddr, net.ErrClosed)
}

func (d *chainDial) transit(ctx context.Context, req ConnectionRequest, idx int, serverID string) (*PooledClient, error) {
	var want AuthIdentity
	if !d.want.IsZero() {
		if pc := d.pool.reuseOriginHop(ctx, d.want, d.origin, idx); pc != nil {
			copy(d.decl, pc.Identity().endpoints)
			return pc, nil
		}
		want, _ = d.want.prefix(idx)
	}
	opts := d.opts
	opts.Owner = nil
	opts.OnAuthDone = nil
	a := dialPlan{req: req, opts: opts, decl: newAuthDeclaration(d.header, d.decl[:idx+1]), hop: &idx, serverID: serverID, want: want, origin: d.origin, hops: d.hops, parent: d.flight}
	pc, err := d.pool.join(ctx, a)
	if err != nil {
		return nil, err
	}
	copy(d.decl, pc.Identity().endpoints)
	d.results = append(d.results, pc.auth...)
	return pc, nil
}
