package connsvc

import (
	"context"
	"errors"
	"net/http"
	"slices"
	"strings"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

type maintenanceBackend struct {
	business *sshBusiness
	test     func(context.Context, string, bool) (sshcore.ProbeReport, *proto.RouteInfo, error)
	deploy   func(context.Context, string, string, bool) (conn.DeployKeyResponse, error)
	forwards func(string) forwardRoute
}

// maintenance resolves the route before admitting SSH business. Local peer
// routes and status-only planning never enter the local SSH pool.
func (s *Service) maintenance(ctx context.Context, target conn.ConnectionTarget, r *http.Request, requestID, actionID string) (conn.RoutePlan, maintenanceBackend, error) {
	plan, err := s.planner.Plan(ctx, target)
	if err != nil {
		return plan, maintenanceBackend{}, err
	}
	switch plan.Candidates[0].Engine {
	case proto.EngineSSHCore:
		var business *sshBusiness
		if r != nil {
			business, err = s.beginSSH(r, plan, requestID, actionID)
			if err != nil {
				return plan, maintenanceBackend{}, err
			}
		}
		return plan, s.sshCoreMaintenance(plan, business), nil
	case proto.EngineOpenSSH:
		var business *sshBusiness
		if r != nil {
			business, err = s.beginSSH(r, plan, requestID, actionID)
			if err != nil {
				return plan, maintenanceBackend{}, err
			}
		}
		return plan, maintenanceBackend{business: business,
			test: func(ctx context.Context, sid string, interactive bool) (sshcore.ProbeReport, *proto.RouteInfo, error) {
				return s.testOpenSSH(ctx, sid, plan, business, interactive)
			},
			deploy: func(ctx context.Context, sid, key string, interactive bool) (conn.DeployKeyResponse, error) {
				return s.deployOpenSSH(ctx, sid, plan, business, key, interactive)
			},
			forwards: func(serverID string) forwardRoute {
				return s.openSSHForwardRoute(serverID, plan, business)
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

func (s *Service) sshCoreMaintenance(plan conn.RoutePlan, business *sshBusiness) maintenanceBackend {
	return maintenanceBackend{
		business: business,
		test: func(ctx context.Context, sid string, interactive bool) (sshcore.ProbeReport, *proto.RouteInfo, error) {
			report, err := runSSHCoreMaintenance(s, ctx, sid, plan, interactive, func(ctx context.Context, entry *session, promptID string) (sshcore.ProbeReport, error) {
				report, err := sshcore.ProbePooledConnection(ctx, plan.Target.TimeoutSeconds, func(ctx context.Context) (*sshcore.PooledClient, error) {
					return s.dialBusiness(ctx, business, promptID)
				})
				if report.Authenticated {
					s.maintenanceConnected(entry, s.maintenancePlannedRoute(plan))
				}
				return report, err
			})
			return report, nil, err
		},
		deploy: func(ctx context.Context, sid, key string, interactive bool) (conn.DeployKeyResponse, error) {
			deployment, err := sshcore.PreparePublicKeyDeployment(key)
			if err != nil {
				return conn.DeployKeyResponse{DeployKeyResult: sshcore.DeployKeyResult{Message: err.Error()}}, err
			}
			return runSSHCoreMaintenance(s, ctx, sid, plan, interactive, func(ctx context.Context, entry *session, promptID string) (conn.DeployKeyResponse, error) {
				pc, err := s.dialBusiness(ctx, business, promptID)
				if err != nil {
					return conn.DeployKeyResponse{DeployKeyResult: sshcore.DeployKeyResult{
						Fingerprint: deployment.Fingerprint(),
						Message:     conn.ToAPIError(err, "").Message,
					}}, err
				}
				defer pc.Release()
				observed, _ := pc.ObserveMeshRoute()
				s.maintenanceConnected(entry, observedSSHRoute(s, entry, pc, observed))
				result, err := deployment.DeployOnClient(ctx, pc)
				return conn.DeployKeyResponse{DeployKeyResult: result}, err
			})
		},
		forwards: func(serverID string) forwardRoute { return s.sshCoreForwardRoute(serverID, plan, business) },
	}
}

func runSSHCoreMaintenance[Result any](
	s *Service, ctx context.Context, id string, plan conn.RoutePlan, interactive bool,
	run func(context.Context, *session, string) (Result, error),
) (result Result, cause error) {
	ctx, entry, finish, err := s.registerMaintenance(ctx, id, plan, interactive)
	if err != nil {
		return result, err
	}
	defer func() { finish(nil, sshBusinessError(cause)) }()
	var promptID string
	if interactive {
		promptID = entry.id
	}
	return run(ctx, entry, promptID)
}

func (s *Service) maintenancePlannedRoute(plan conn.RoutePlan) proto.RouteInfo {
	step := plan.Candidates[0]
	return proto.RouteInfo{
		Kind: step.Kind, Engine: step.Engine, Via: step.Via,
		PeerService: step.PeerService, RTTms: -1, ObservedAt: s.now().UTC(),
	}
}

func (s *Service) registerMaintenance(ctx context.Context, id string, plan conn.RoutePlan, interactive bool) (context.Context, *session, func(*int, error), error) {
	if err := ctx.Err(); err != nil {
		return nil, nil, nil, err
	}
	if strings.TrimSpace(id) == "" {
		var err error
		id, err = newSessionID()
		if err != nil {
			return nil, nil, nil, err
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ctx.Err() != nil || s.sessions[id] != nil {
		return nil, nil, nil, invalidRequest("session ID is already in use or the service is closed")
	}
	ctx, cancel := context.WithCancel(ctx)
	entry := &session{
		id: id, target: plan.Target, plan: plan, interactive: interactive,
		ctx: ctx, cancel: cancel,
	}
	s.sessions[id] = entry
	s.lifecycle.PublishState(conn.StateEvent{SessionID: id, State: conn.SessionStateConnecting})
	finish := func(code *int, err error) { s.finishMaintenance(entry, code, err) }
	return ctx, entry, finish, nil
}

func (s *Service) finishMaintenance(entry *session, code *int, err error) {
	s.mu.Lock()
	if s.sessions[entry.id] == entry {
		if err != nil && !errors.Is(err, context.Canceled) {
			s.lifecycle.FailSession(entry.id, conn.ToAPIError(err, ""))
		}
		s.removeSessionLocked(entry.id, code)
	}
	s.mu.Unlock()
}

// maintenanceConnected records successful authentication for the active RPC.
func (s *Service) maintenanceConnected(entry *session, route proto.RouteInfo) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.sessions[entry.id] == entry && entry.ctx.Err() == nil && s.ctx.Err() == nil {
		s.lifecycle.MarkConnected(entry.id, route)
	}
}

// Keep diagnostics from a completed probe, but never turn authentication,
// trust, cancellation or policy errors into a successful HTTP response.
func maintenanceError(cause error) error {
	if cause == nil {
		return nil
	}
	api := conn.ToAPIError(sshBusinessError(cause), "")
	switch api.Code {
	case conn.ErrCodeAuthRequired, conn.ErrCodeAuthFailed, conn.ErrCodeCancelled, conn.ErrCodePolicyDenied,
		conn.ErrCodeHostKeyUnknown, conn.ErrCodeHostKeyChanged, conn.ErrCodeHostKeyRevoked:
		return api
	}
	return nil
}

func (s *Service) testTarget(r *http.Request, sid string, req conn.TestRequest, interactive bool) (conn.TestResponse, error) {
	ctx := r.Context()
	plan, backend, err := s.maintenance(ctx, req.Target, r, req.RequestID, req.QuickConnectActionID)
	if backend.business != nil {
		defer backend.business.Close()
	}
	result := conn.TestResponse{EngineReasons: append([]conn.EngineReason{}, plan.EngineReasons...)}
	if errors.Is(err, conn.ErrRouteUnavailable) {
		result.ProbeReport = failedProbe("route", "路由规划", err)
		if slices.Contains(plan.EngineReasons, conn.EngineReasonMeshPeer) {
			result.Engine = proto.EngineNetd
		}
		sanitizeProbe(&result.ProbeReport, nil)
		return result, nil
	}
	if err != nil {
		return conn.TestResponse{}, sshBusinessError(err)
	}
	result.Engine = plan.Candidates[0].Engine
	report, route, cause := backend.test(ctx, sid, interactive)
	if cause != nil && report.Stages == nil {
		return conn.TestResponse{}, sshBusinessError(cause)
	}
	result.ProbeReport, result.Route = report, route
	sanitizeProbe(&result.ProbeReport, nil)
	return result, maintenanceError(cause)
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

func (s *Service) deployTarget(r *http.Request, sid string, req conn.DeployKeyRequest, interactive bool) (conn.DeployKeyResponse, error) {
	ctx := r.Context()
	plan, backend, err := s.maintenance(ctx, req.Target, r, req.RequestID, req.QuickConnectActionID)
	if backend.business != nil {
		defer backend.business.Close()
	}
	if errors.Is(err, conn.ErrRouteUnavailable) {
		if slices.Contains(plan.EngineReasons, conn.EngineReasonMeshPeer) {
			return conn.DeployKeyResponse{}, conn.MeshPeerKeyDeploymentError()
		}
		return conn.DeployKeyResponse{DeployKeyResult: sshcore.DeployKeyResult{Message: conn.SanitizeErrorMessage(err.Error())}}, nil
	}
	if err != nil {
		return conn.DeployKeyResponse{}, sshBusinessError(err)
	}
	result, cause := backend.deploy(ctx, sid, req.PublicKey, interactive)
	result.Message = conn.SanitizeErrorMessage(result.Message)
	if cause != nil && result == (conn.DeployKeyResponse{}) {
		return result, sshBusinessError(cause)
	}
	return result, maintenanceError(cause)
}

func agentSockets() conn.AgentsResponse {
	agents := sshcore.DiscoverAgentSockets()
	if agents == nil {
		agents = []sshcore.AgentSocketCandidate{}
	}
	return conn.AgentsResponse{OK: true, Agents: agents}
}
