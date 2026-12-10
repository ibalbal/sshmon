package connsvc

import (
	"context"
	"errors"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func (st *activeStream) output() {
	st.service.lifecycle.RecordOutput(st.ticket.session.id)
}

func (st *activeStream) connected(pc *sshcore.PooledClient, route proto.RouteInfo, hooks conn.SessionHooks) {
	s, entry := st.service, st.ticket.session
	if pc != nil {
		hooks.FailOnProbeLoss = hooks.Reconnect == nil
		if hooks.Probe == nil {
			hooks.Probe = st.probeSSH
		}
		if hooks.OnNeedReconnect == nil {
			hooks.OnNeedReconnect = invalidateProbedSSH
		}
	}
	s.mu.Lock()
	if s.sessions[entry.id] != entry {
		s.mu.Unlock()
		return
	}
	entry.ssh = pc
	s.lifecycle.RegisterSession(entry.id, hooks)
	s.lifecycle.MarkConnected(entry.id, route)
	s.mu.Unlock()
	if hooks.Probe != nil {
		go s.lifecycle.RunRTTRefresh(st.ctx, entry.id)
	}
}

func (st *activeStream) updateRoute(route proto.RouteInfo) {
	s, entry := st.service, st.ticket.session
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.sessions[entry.id] == entry {
		s.lifecycle.PublishRoute(entry.id, route)
	}
}

func (st *activeStream) bindSSH(pc *sshcore.PooledClient) {
	s, entry := st.service, st.ticket.session
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.sessions[entry.id] == entry {
		entry.ssh = pc
	}
}

func (st *activeStream) probeSSH(ctx context.Context) (int, error) {
	_, pc := st.service.sessionSSH(st.ticket.session.id)
	rtt, err := pc.ProbeRTT(ctx, conn.DefaultProbeTimeout)
	if err != nil {
		return -1, sshProbeError{error: st.apiError(err), pc: pc}
	}
	return rtt, nil
}

type sshProbeError struct {
	error
	pc *sshcore.PooledClient
}

func (e sshProbeError) Unwrap() error { return e.error }

func invalidateProbedSSH(err error) {
	var failed sshProbeError
	if errors.As(err, &failed) {
		failed.pc.Invalidate()
	}
}

func (st *activeStream) reconnect(ctx context.Context, err error) error {
	return st.service.lifecycle.RunReconnect(ctx, st.ticket.session.id, st.apiError(err), nil)
}

func (st *activeStream) apiError(err error) conn.APIError {
	target := st.ticket.session.target
	if nonInteractive := interactionError(err, &target, st.ticket.session.interactive); nonInteractive != nil {
		err = nonInteractive
	}
	var channelErr *ssh.OpenChannelError
	if errors.As(err, &channelErr) && channelErr.Reason == ssh.ResourceShortage {
		err = conn.APIError{Code: conn.ErrCodeMaxSessions, Message: "SSH server has no available channels"}
	}
	return conn.ToAPIError(err, "", targetSecrets(target)...)
}

func (st *activeStream) acquireSSH(ctx context.Context) (*sshcore.PooledClient, proto.RouteInfo, error) {
	s, entry := st.service, st.ticket.session
	step := entry.plan.Candidates[0]
	req := entry.target.ToConnectionRequest(step)
	req.PoolLane = string(st.ticket.lane)
	var promptID string
	if st.ticket.session.interactive {
		promptID = entry.id
	}
	pc, err := s.pool.Acquire(ctx, req, s.dialOptions(req, promptID))
	if err != nil {
		return nil, proto.RouteInfo{}, st.apiError(err)
	}
	observed, _ := pc.ObserveMeshRoute()
	return pc, observedSSHRoute(s, entry, pc, observed), nil
}

func observedSSHRoute(s *Service, entry *session, pc *sshcore.PooledClient, meshRoute proto.RouteInfo) proto.RouteInfo {
	step := entry.plan.Candidates[0]
	switch {
	case step.Kind == proto.RouteJump:
		// Keep the full jump chain even when the first hop uses Mesh.
	case meshRoute.Kind != "":
		step.Kind, step.Via = meshRoute.Kind, meshRoute.Via
	case pc.MeshLinkType() == string(proto.LinkRelay):
		step.Kind, step.Via = proto.RouteMeshRelay, []string{entry.target.PeerNodeID}
		for _, candidate := range entry.plan.Candidates {
			if candidate.Kind == proto.RouteMeshRelay {
				step.Via = candidate.Via
				break
			}
		}
	case pc.MeshLinkType() == string(proto.LinkDirect) && step.Kind == proto.RouteMeshRelay:
		step.Kind, step.Via = proto.RouteMeshDirect, []string{entry.target.PeerNodeID}
	}
	name, bound := pc.BoundInterface()
	if meshRoute.Kind != "" {
		name, bound = meshRoute.Interface, meshRoute.BypassTUN
	}
	return proto.RouteInfo{
		Kind: step.Kind, Engine: proto.EngineSSHCore, Via: step.Via,
		RTTms: pc.HandshakeRTTms(), BypassTUN: bound, Interface: name,
		PeerService: step.PeerService, ObservedAt: s.now().UTC(),
	}
}
