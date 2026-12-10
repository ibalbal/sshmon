package connsvc

import (
	"context"
	"errors"
	"strings"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func (s *Service) testTarget(ctx context.Context, sid string, target conn.Target, interactive bool) (conn.TestResponse, error) {
	plan, err := s.planner.Plan(ctx, target)
	result := conn.TestResponse{EngineReasons: append([]conn.EngineReason{}, plan.EngineReasons...)}
	if err == nil && plan.Candidates[0].Engine == proto.EngineOpenSSH {
		result.Engine = proto.EngineOpenSSH
		result.ProbeReport, err = s.testOpenSSH(ctx, sid, plan, interactive)
		return result, err
	}
	defer s.prompts.CancelSession(sid)
	if errors.Is(err, conn.ErrRouteUnavailable) {
		message := conn.SanitizeErrorMessage(err.Error())
		result.ProbeReport = sshcore.ProbeReport{
			FailedStage:          "route",
			Error:                message,
			AvailableAuthMethods: []string{},
			Stages: []sshcore.ProbeStage{{
				Name: "route", Label: "路由规划", Status: "failed", Detail: message,
			}},
		}
		return result, nil
	}
	if err != nil {
		return conn.TestResponse{}, err
	}
	req, err := sshMaintenanceRequest(plan)
	if err != nil {
		return conn.TestResponse{}, err
	}
	report, cause := sshcore.ProbeConnection(ctx, req, s.dialOptions(req, sid))
	secrets := targetSecrets(plan.Target)
	report.Error = conn.SanitizeErrorMessage(report.Error, secrets...)
	report.ServerVersion = conn.SanitizeErrorMessage(report.ServerVersion, secrets...)
	report.RemoteSystemSummary = conn.SanitizeErrorMessage(report.RemoteSystemSummary, secrets...)
	for i := range report.Stages {
		report.Stages[i].Detail = conn.SanitizeErrorMessage(report.Stages[i].Detail, secrets...)
	}
	result.Engine = proto.EngineSSHCore
	result.ProbeReport = report
	return result, interactionError(cause, &plan.Target, interactive)
}

func (s *Service) deployTarget(ctx context.Context, sid string, target conn.Target, publicKey string, interactive bool) (conn.DeployKeyResponse, error) {
	plan, err := s.planner.Plan(ctx, target)
	if err == nil && plan.Candidates[0].Engine == proto.EngineOpenSSH {
		return s.deployOpenSSH(ctx, sid, plan, publicKey, interactive)
	}
	defer s.prompts.CancelSession(sid)
	if errors.Is(err, conn.ErrRouteUnavailable) {
		return conn.DeployKeyResponse{Message: conn.SanitizeErrorMessage(err.Error())}, nil
	}
	if err != nil {
		return conn.DeployKeyResponse{}, err
	}
	req, err := sshMaintenanceRequest(plan)
	if err != nil {
		return conn.DeployKeyResponse{}, err
	}
	result, cause := sshcore.DeployPublicKeyWithPool(ctx, s.pool, req, publicKey, s.dialOptions(req, sid))
	result.Message = conn.SanitizeErrorMessage(result.Message, targetSecrets(plan.Target)...)
	return result, interactionError(cause, &plan.Target, interactive)
}

func sshMaintenanceRequest(plan conn.RoutePlan) (sshcore.ConnectionRequest, error) {
	step := plan.Candidates[0]
	switch step.Engine {
	case proto.EngineSSHCore:
		return plan.ConnectionRequest(step), nil
	case proto.EngineOpenSSH:
		return sshcore.ConnectionRequest{}, conn.APIError{
			Code: conn.ErrCodeOpenSSHUnsupported, Message: "SSH port forwarding is unavailable with OpenSSH", Stage: conn.StageRoute,
		}
	default:
		return sshcore.ConnectionRequest{}, invalidRequest("operation requires an SSH server")
	}
}

func agentSockets() conn.AgentsResponse {
	agents := sshcore.DiscoverAgentSockets()
	if agents == nil {
		agents = []sshcore.AgentSocketCandidate{}
	}
	return conn.AgentsResponse{OK: true, Agents: agents}
}

func (s *Service) syncForwards(ctx context.Context, sid string, request conn.ForwardsSyncRequest, interactive bool) (conn.ForwardsSyncResponse, error) {
	serverID := strings.TrimSpace(request.ServerID)
	if serverID == "" {
		return conn.ForwardsSyncResponse{}, invalidRequest("serverId is required")
	}
	defer s.prompts.CancelSession(sid)

	result := conn.ForwardsSyncResponse{ServerID: serverID}
	var req *sshcore.ConnectionRequest
	var opts sshcore.DialOptions
	target := request.Target
	if target != nil {
		resolved := *target
		if strings.TrimSpace(resolved.ServerID) == "" {
			resolved.ServerID = serverID
		}
		plan, err := s.planner.Plan(ctx, resolved)
		if errors.Is(err, conn.ErrRouteUnavailable) {
			result.Statuses = []sshcore.PortForwardStatus{}
			result.Error = conn.SanitizeErrorMessage(err.Error())
			return result, nil
		}
		if err != nil {
			return conn.ForwardsSyncResponse{}, err
		}
		planned, err := sshMaintenanceRequest(plan)
		if err != nil {
			return conn.ForwardsSyncResponse{}, err
		}
		req, opts, target = &planned, s.dialOptions(planned, sid), &plan.Target
	}

	statuses, cause := s.forwards.SyncForwards(ctx, serverID, req, request.Rules, opts)
	var secrets []string
	if target != nil {
		secrets = targetSecrets(*target)
	}
	result.OK = cause == nil
	result.Statuses = sanitizeForwardStatuses(statuses, secrets)
	if cause != nil {
		result.Error = conn.SanitizeErrorMessage(cause.Error(), secrets...)
	}
	return result, interactionError(cause, target, interactive)
}

func (s *Service) forwardStatuses(serverID string) conn.ForwardsStatusResponse {
	serverID = strings.TrimSpace(serverID)
	return conn.ForwardsStatusResponse{
		OK: true, ServerID: serverID, Statuses: sanitizeForwardStatuses(s.forwards.ListForwards(serverID), nil),
	}
}

func sanitizeForwardStatuses(statuses []sshcore.PortForwardStatus, secrets []string) []sshcore.PortForwardStatus {
	if statuses == nil {
		return []sshcore.PortForwardStatus{}
	}
	for i := range statuses {
		statuses[i].Error = conn.SanitizeErrorMessage(statuses[i].Error, secrets...)
	}
	return statuses
}
