package connsvc

import (
	"context"
	"errors"
	"slices"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

type maintenanceBackend struct {
	test     func(context.Context, string, bool) (sshcore.ProbeReport, *proto.RouteInfo, error)
	deploy   func(context.Context, string, string, bool) (conn.DeployKeyResponse, error)
	forwards func(string) forwardRoute
}

// maintenance selects the backend once for all maintenance operations.
func (s *Service) maintenance(ctx context.Context, target conn.Target) (conn.RoutePlan, maintenanceBackend, error) {
	plan, err := s.planner.Plan(ctx, target)
	if err != nil {
		return plan, maintenanceBackend{}, err
	}

	step := plan.Candidates[0]
	switch step.Engine {
	case proto.EngineSSHCore:
		return plan, s.sshCoreMaintenance(plan.ConnectionRequest(step)), nil
	case proto.EngineOpenSSH:
		return plan, maintenanceBackend{
			test: func(ctx context.Context, sid string, interactive bool) (sshcore.ProbeReport, *proto.RouteInfo, error) {
				return s.testOpenSSH(ctx, sid, plan, interactive)
			},
			deploy: func(ctx context.Context, sid, key string, interactive bool) (conn.DeployKeyResponse, error) {
				return s.deployOpenSSH(ctx, sid, plan, key, interactive)
			},
			forwards: func(serverID string) forwardRoute {
				return s.openSSHForwardRoute(serverID, plan)
			},
		}, nil
	case proto.EngineNetd:
		return plan, maintenanceBackend{
			test: func(ctx context.Context, _ string, _ bool) (sshcore.ProbeReport, *proto.RouteInfo, error) {
				return s.testMeshPeer(ctx, plan.Target.PeerNodeID)
			},
			deploy: func(context.Context, string, string, bool) (conn.DeployKeyResponse, error) {
				return conn.DeployKeyResponse{}, conn.MeshPeerKeyDeploymentError()
			},
			forwards: func(serverID string) forwardRoute {
				return s.meshForwardRoute(serverID, plan.Target.PeerNodeID)
			},
		}, nil
	default:
		return plan, maintenanceBackend{}, invalidRequest("local sessions have no remote maintenance target")
	}
}

func (s *Service) sshCoreMaintenance(req sshcore.ConnectionRequest) maintenanceBackend {
	return maintenanceBackend{
		test: func(ctx context.Context, sid string, _ bool) (sshcore.ProbeReport, *proto.RouteInfo, error) {
			report, cause := sshcore.ProbePooledConnection(ctx, s.pool, req, s.dialOptions(req, sid))
			return report, nil, cause
		},
		deploy: func(ctx context.Context, sid, key string, _ bool) (conn.DeployKeyResponse, error) {
			return sshcore.DeployPublicKeyWithPool(ctx, s.pool, req, key, s.dialOptions(req, sid))
		},
		forwards: func(serverID string) forwardRoute {
			return s.sshCoreForwardRoute(serverID, req)
		},
	}
}

func (s *Service) testTarget(ctx context.Context, sid string, target conn.Target, interactive bool) (conn.TestResponse, error) {
	defer s.prompts.CancelSession(sid)
	plan, backend, err := s.maintenance(ctx, target)
	result := conn.TestResponse{EngineReasons: append([]conn.EngineReason{}, plan.EngineReasons...)}
	if errors.Is(err, conn.ErrRouteUnavailable) {
		result.ProbeReport = failedProbe("route", "路由规划", err)
		if slices.Contains(plan.EngineReasons, conn.EngineReasonMeshPeer) {
			result.Engine = proto.EngineNetd
		}
		sanitizeProbe(&result.ProbeReport, targetSecrets(target))
		return result, nil
	}
	if err != nil {
		return conn.TestResponse{}, err
	}
	result.Engine = plan.Candidates[0].Engine
	report, route, cause := backend.test(ctx, sid, interactive)
	if cause != nil && report.Stages == nil {
		return conn.TestResponse{}, cause
	}
	result.ProbeReport, result.Route = report, route
	sanitizeProbe(&result.ProbeReport, targetSecrets(plan.Target))
	return result, interactionError(cause, &plan.Target, interactive)
}

func failedProbe(stage, label string, err error) sshcore.ProbeReport {
	return sshcore.ProbeReport{
		FailedStage: stage, Error: err.Error(), AvailableAuthMethods: []string{},
		Stages: []sshcore.ProbeStage{{Name: stage, Label: label, Status: "failed", Detail: err.Error()}},
	}
}

func sanitizeProbe(report *sshcore.ProbeReport, secrets []string) {
	report.Error = conn.SanitizeErrorMessage(report.Error, secrets...)
	report.ServerVersion = conn.SanitizeErrorMessage(report.ServerVersion, secrets...)
	report.RemoteSystemSummary = conn.SanitizeErrorMessage(report.RemoteSystemSummary, secrets...)
	for i := range report.Stages {
		report.Stages[i].Detail = conn.SanitizeErrorMessage(report.Stages[i].Detail, secrets...)
	}
}

func (s *Service) deployTarget(ctx context.Context, sid string, target conn.Target, publicKey string, interactive bool) (conn.DeployKeyResponse, error) {
	defer s.prompts.CancelSession(sid)
	plan, backend, err := s.maintenance(ctx, target)
	if errors.Is(err, conn.ErrRouteUnavailable) {
		if slices.Contains(plan.EngineReasons, conn.EngineReasonMeshPeer) {
			return conn.DeployKeyResponse{}, conn.MeshPeerKeyDeploymentError()
		}
		return conn.DeployKeyResponse{Message: conn.SanitizeErrorMessage(err.Error(), targetSecrets(target)...)}, nil
	}
	if err != nil {
		return conn.DeployKeyResponse{}, err
	}
	result, cause := backend.deploy(ctx, sid, publicKey, interactive)
	result.Message = conn.SanitizeErrorMessage(result.Message, targetSecrets(plan.Target)...)
	if cause != nil && result == (conn.DeployKeyResponse{}) {
		return result, cause
	}
	return result, interactionError(cause, &plan.Target, interactive)
}

func agentSockets() conn.AgentsResponse {
	agents := sshcore.DiscoverAgentSockets()
	if agents == nil {
		agents = []sshcore.AgentSocketCandidate{}
	}
	return conn.AgentsResponse{OK: true, Agents: agents}
}
