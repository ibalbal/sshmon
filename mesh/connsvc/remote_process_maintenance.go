package connsvc

import (
	"context"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

const maxMaintenanceDiagnosticBytes = 64 * 1024

type openSSHMaintenanceResult struct {
	master        *openssh.Master
	route         *proto.RouteInfo
	authenticated bool
	reused        bool
	connectMs     int64
	commandMs     int64
	stdout        string
	exit          *int
}

func (s *Service) testOpenSSH(ctx context.Context, sid string, plan conn.RoutePlan, business *sshBusiness, interactive bool) (sshcore.ProbeReport, *proto.RouteInfo, error) {
	start := time.Now()
	result, cause := s.runOpenSSHMaintenance(ctx, sid, plan, business, interactive, openssh.Command, "uname -srm", "")
	report := sshcore.ProbeReport{
		OK: cause == nil, Authenticated: result.authenticated, TotalMs: time.Since(start).Milliseconds(),
		AvailableAuthMethods: []string{},
	}
	if cause == nil {
		report.RemoteSystemSummary = result.stdout
	} else {
		api := conn.ToAPIError(cause, "")
		report.Error = api.Message
		report.FailedStage = openSSHFailedProbeStage(api.Stage, result)
	}
	report.Stages = openSSHProbeStages(report, result)
	return report, result.route, cause
}

func openSSHFailedProbeStage(stage conn.ErrorStage, result openSSHMaintenanceResult) string {
	switch stage {
	case conn.StageRoute, conn.StageTCP, conn.StageHandshake, conn.StageAuth:
		return string(stage)
	case conn.StageHostIdentity:
		return "hostKey"
	case conn.StageChannel:
		return "probe"
	}
	if result.authenticated {
		return "probe"
	}
	if result.route != nil {
		return "auth"
	}
	return "tcp"
}

func openSSHProbeStages(report sshcore.ProbeReport, result openSSHMaintenanceResult) []sshcore.ProbeStage {
	stages := []sshcore.ProbeStage{
		{Name: "route", Label: "路由规划", Status: "ok"},
		{Name: "tcp", Label: "TCP 连接", Status: "ok"},
		{Name: "handshake", Label: "SSH 握手", Status: "ok"},
		{Name: "hostKey", Label: "主机指纹校验", Status: "ok"},
		{Name: "auth", Label: "SSH 连接与认证", Status: "ok", DurationMs: result.connectMs},
		{Name: "probe", Label: "远端系统探测", Status: "ok", DurationMs: result.commandMs, Detail: report.RemoteSystemSummary},
	}
	if result.reused {
		for i := 1; i < len(stages)-1; i++ {
			stages[i].Detail = "复用现有 SSH 连接"
		}
	}
	for i := range stages {
		if stages[i].Name == report.FailedStage {
			stages[i].Status, stages[i].Detail = "failed", report.Error
			return stages[:i+1]
		}
	}
	return stages
}

func (s *Service) deployOpenSSH(ctx context.Context, sid string, plan conn.RoutePlan, business *sshBusiness, publicKey string, interactive bool) (conn.DeployKeyResponse, error) {
	result, err := sshcore.DeployPublicKeyWithCommand(publicKey, func(command, input string) (string, error) {
		result, err := s.runOpenSSHMaintenance(ctx, sid, plan, business, interactive, openssh.Command, command, input)
		return result.stdout, err
	})
	return conn.DeployKeyResponse{DeployKeyResult: result}, err
}

func (s *Service) openSSHForwardDeclarationKey(plan conn.RoutePlan) (string, error) {
	if err := s.openSSHAvailable(""); err != nil {
		return "", err
	}
	return openssh.ForwardDeclarationKey(plan.Target, plan.OpenSSHJumpAliases())
}

func (s *Service) openSSHForwardMaster(ctx context.Context, sid string, plan conn.RoutePlan, business *sshBusiness, interactive bool) (*openssh.Master, error) {
	result, err := s.runOpenSSHMaintenance(ctx, sid, plan, business, interactive, openssh.MasterOnly, "", "")
	return result.master, err
}

func (s *Service) runOpenSSHMaintenance(ctx context.Context, sid string, plan conn.RoutePlan, business *sshBusiness, interactive bool, mode openssh.Mode, command, input string) (result openSSHMaintenanceResult, cause error) {

	if err := s.openSSHAvailable(""); err != nil {
		return result, conn.ToAPIError(err, "")
	}
	ctx, entry, finish, err := s.registerMaintenance(ctx, sid, plan, interactive)
	if err != nil {
		return result, conn.ToAPIError(err, "")
	}
	defer func() { finish(result.exit, cause) }()
	connectStart := time.Now()
	inv, grant, err := s.prepareScopedOpenSSH(ctx, entry, business, "", mode, command)
	if err != nil {
		return result, conn.ToAPIError(err, "")
	}
	result.master, result.reused = inv.Master, inv.Reused
	if mode == openssh.MasterOnly && inv.Reused {

		defer inv.Cleanup()
		return s.finishOpenSSHMaintenance(ctx, entry, grant, result, connectStart, nil, nil)
	}
	proc, err := inv.Start(ctx, grant.auth.secretsSnapshot)
	if err != nil {
		grant.clearAuthAll()
		return result, conn.ToAPIError(err, "")
	}
	grant.watchAuth(inv.Master, proc.FinishAuthPhase)
	defer proc.Close()
	remote := &recordedOpenSSHProcess{Process: proc, service: s, grant: grant, declarationKey: inv.DeclarationKey}
	return s.finishOpenSSHMaintenance(ctx, entry, grant, result, connectStart, remote, collectOpenSSHMaintenance(remote, input))
}

func (s *Service) finishOpenSSHMaintenance(ctx context.Context, entry *session, grant *helperGrant, result openSSHMaintenanceResult, connectStart time.Time, proc *recordedOpenSSHProcess, done <-chan openSSHCommandResult) (openSSHMaintenanceResult, error) {
	var exited <-chan struct{}
	if proc != nil {
		exited = proc.Done()
	}
	route, authenticated, err := grant.master.Route(ctx, exited)
	if route.Kind != "" {
		result.route = &route
	}
	result.authenticated = authenticated
	result.connectMs = time.Since(connectStart).Milliseconds()
	if authenticated {

		s.maintenanceConnected(entry, route)
	}
	if proc != nil {
		if err != nil {
			err = errors.Join(err, proc.Close())
		}
		commandStart := time.Now()
		output := <-done
		result.stdout, result.exit = output.stdout, remoteExitCode(output.code)
		result.commandMs = time.Since(commandStart).Milliseconds()
		if err == nil {
			err = output.err
		}
	}
	if err != nil {
		err = conn.ToAPIError(err, "")

	}
	if ctx.Err() != nil {
		return result, ctx.Err()
	}
	if err == nil && !authenticated {
		err = sshcore.ErrNotConnected
	}
	return result, err
}

type openSSHCommandResult struct {
	stdout string
	code   int
	err    error
}

type openSSHDiagnostic struct {
	text string
	err  error
}

func collectOpenSSHMaintenance(proc remoteProcess, input string) <-chan openSSHCommandResult {
	done := make(chan openSSHCommandResult, 1)
	go func() {
		inputDone := make(chan error, 1)
		go func() {
			stdin := proc.Stdin()
			_, err := io.WriteString(stdin, input)
			inputDone <- errors.Join(err, stdin.Close())
		}()
		stderr := make(chan openSSHDiagnostic, 1)
		go func() {
			text, err := readRemoteDiagnostic(proc.Stderr())
			stderr <- openSSHDiagnostic{text: text, err: err}
		}()
		stdout, stdoutErr := readRemoteDiagnostic(proc.Stdout())
		diagnostic, inputErr := <-stderr, <-inputDone
		code, err := proc.Wait()
		if err == nil && code != 0 {
			message := diagnostic.text
			if message == "" {
				message = fmt.Sprintf("remote command exited with status %d", code)
			}
			err = conn.APIError{Code: conn.ErrCodeInternal, Stage: conn.StageChannel, Message: message}
		}
		err = errors.Join(err, inputErr, stdoutErr, diagnostic.err)
		done <- openSSHCommandResult{stdout: stdout, code: code, err: err}
	}()
	return done
}

func readRemoteDiagnostic(r io.Reader) (string, error) {
	var out strings.Builder
	if _, err := io.CopyN(&out, r, maxMaintenanceDiagnosticBytes); err != nil {
		if errors.Is(err, io.EOF) {
			return strings.TrimSpace(out.String()), nil
		}
		return strings.TrimSpace(out.String()), err
	}
	_, err := io.Copy(io.Discard, r)
	return strings.TrimSpace(out.String()), err
}
