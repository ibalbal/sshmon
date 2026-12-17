package connsvc

import (
	"context"
	"fmt"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func (s *Service) testMeshPeer(ctx context.Context, peerID string) (sshcore.ProbeReport, *proto.RouteInfo, error) {
	start := s.now()
	stage := sshcore.ProbeStage{Name: "route", Label: "Mesh 对端连通性", Status: "ok"}
	report := sshcore.ProbeReport{AvailableAuthMethods: []string{}}
	if s.hooks.ProbePeer == nil {
		err := fmt.Errorf("%w: Mesh peer probing unavailable", conn.ErrRouteUnavailable)
		return failedProbe(stage.Name, stage.Label, err), nil, err
	}
	route, err := s.hooks.ProbePeer(ctx, peerID)
	if err != nil {
		report = failedProbe(stage.Name, stage.Label, err)
		report.TotalMs = s.now().Sub(start).Milliseconds()
		report.Stages[0].DurationMs = report.TotalMs
		return report, nil, err
	}
	report.OK = true
	report.TotalMs = s.now().Sub(start).Milliseconds()
	stage.DurationMs = report.TotalMs
	report.Stages = []sshcore.ProbeStage{stage}
	return report, &route, nil
}

func (s *Service) meshForwardRoute(_ string, peerID string) forwardRoute {
	return forwardRoute{
		sync: func(ctx context.Context, _ string, _ bool, state *forwardServerState, rules []sshcore.PortForwardRule) ([]sshcore.PortForwardStatus, error) {
			return syncManagedForwards(ctx, state, peerID, rules, func(ctx context.Context, rule sshcore.PortForwardRule) (runningForward, error) {
				return s.startMeshForward(ctx, peerID, rule)
			})
		},
		list: listManagedForwards,
	}
}

func (s *Service) startMeshForward(ctx context.Context, peerID string, rule sshcore.PortForwardRule) (runningForward, error) {
	if rule.Kind != sshcore.ForwardKindLocal || rule.BindHost != "127.0.0.1" ||
		(rule.TargetHost != "127.0.0.1" && rule.TargetHost != "localhost" && rule.TargetHost != "::1") ||
		rule.TargetSocketPath != "" {
		return nil, invalidRequest("Mesh forwards require a local TCP rule between loopback addresses")
	}
	if s.hooks.StartLocalForward == nil || s.hooks.ListLocalForwards == nil || s.hooks.StopLocalForward == nil {
		return nil, fmt.Errorf("%w: Mesh forwarding unavailable", conn.ErrRouteUnavailable)
	}
	opened, err := s.hooks.StartLocalForward(ctx, peerID, rule.TargetPort, rule.BindPort)
	if err != nil {
		return nil, err
	}
	return &meshLocalForward{s, peerID, opened.ID, rule.ID}, nil
}

type meshLocalForward struct {
	service *Service
	peerID  string
	id      string
	ruleID  string
}

func (f *meshLocalForward) Status() sshcore.PortForwardStatus {
	return f.status(f.service.hooks.ListLocalForwards(f.peerID))
}

func (f *meshLocalForward) status(forwards []proto.LocalForwardStatus) sshcore.PortForwardStatus {
	for _, forward := range forwards {
		if forward.ID == f.id {
			return sshcore.PortForwardStatus{
				RuleID: f.ruleID, State: sshcore.ForwardStateActive, BoundAddress: forward.BindAddr,
				Error: forward.LastError, ActiveConnections: forward.ActiveConnections,
			}
		}
	}
	return sshcore.PortForwardStatus{RuleID: f.ruleID, State: sshcore.ForwardStateStopped}
}

func (f *meshLocalForward) Drain(ctx context.Context) error {
	if drain := f.service.hooks.DrainLocalForward; drain != nil {
		return drain(f.id)
	}
	return f.Stop(ctx)
}

func (f *meshLocalForward) Stop(context.Context) error {
	err := f.service.hooks.StopLocalForward(f.id, 0)
	if err != nil && f.Status().State == sshcore.ForwardStateStopped {
		return nil
	}
	return err
}
