package connsvc

import (
	"context"
	"fmt"
	"io"
	"strings"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/sshcore"
)

const maxMaintenanceDiagnosticBytes = 64 * 1024

func (s *Service) testOpenSSH(ctx context.Context, sid string, plan conn.RoutePlan, interactive bool) (sshcore.ProbeReport, error) {
	ctx, entry, finish, err := s.registerOpenSSHMaintenance(ctx, sid, plan, interactive)
	if err != nil {
		return sshcore.ProbeReport{}, err
	}
	start := time.Now()
	stdout, exit, err := s.runOpenSSHMaintenance(ctx, entry, "uname -srm", "")
	finish(exit, err)
	duration := time.Since(start).Milliseconds()
	report := sshcore.ProbeReport{
		OK: err == nil, Authenticated: err == nil, TotalMs: duration, AvailableAuthMethods: []string{},
	}
	stage := sshcore.ProbeStage{Name: "probe", Label: "远端系统探测", Status: "ok", DurationMs: duration}
	if err != nil {
		api := conn.ToAPIError(err, "", targetSecrets(plan.Target)...)
		stage.Name = string(api.Stage)
		if stage.Name == "" || api.Stage == conn.StageChannel {
			stage.Name = "probe"
		} else {
			stage.Label = "SSH 连接"
		}
		stage.Status, stage.Detail = "failed", api.Message
		report.FailedStage, report.Error = stage.Name, stage.Detail
	} else {
		report.RemoteSystemSummary = conn.SanitizeErrorMessage(strings.TrimSpace(stdout), targetSecrets(plan.Target)...)
		stage.Detail = report.RemoteSystemSummary
	}
	report.Stages = []sshcore.ProbeStage{stage}
	return report, interactionError(err, &plan.Target, interactive)
}

func (s *Service) deployOpenSSH(ctx context.Context, sid string, plan conn.RoutePlan, publicKey string, interactive bool) (conn.DeployKeyResponse, error) {
	ctx, entry, finish, err := s.registerOpenSSHMaintenance(ctx, sid, plan, interactive)
	if err != nil {
		return conn.DeployKeyResponse{}, err
	}
	var exit *int
	result, cause := sshcore.DeployPublicKeyWithCommand(publicKey, func(command, input string) (string, error) {
		stdout, code, err := s.runOpenSSHMaintenance(ctx, entry, command, input)
		exit = code
		return stdout, err
	})
	finish(exit, cause)
	result.Message = conn.SanitizeErrorMessage(result.Message, targetSecrets(plan.Target)...)
	return result, interactionError(cause, &plan.Target, interactive)
}

func (s *Service) runOpenSSHMaintenance(ctx context.Context, entry *session, command, input string) (string, *int, error) {
	seconds := entry.target.TimeoutSeconds
	if seconds <= 0 {
		seconds = 15
	}
	ctx, cancel := context.WithTimeout(ctx, time.Duration(min(max(seconds, 3), 300))*time.Second)
	defer cancel()
	proc, err := s.launchOpenSSH(ctx, entry, openssh.Command, command)
	if err != nil {
		return "", nil, err
	}
	defer proc.Close()
	stop := context.AfterFunc(ctx, func() { _ = proc.Close() })
	defer stop()
	route, _, err := proc.route(ctx)
	if err != nil {
		return "", nil, err
	}
	stdout, code, err := collectRemoteCommand(proc, input)
	if ctx.Err() != nil {
		return "", nil, ctx.Err()
	}
	if err == nil {
		s.mu.Lock()
		if s.sessions[entry.id] == entry {
			s.lifecycle.MarkConnected(entry.id, route)
		}
		s.mu.Unlock()
	}
	return stdout, remoteExitCode(code), err
}

func collectRemoteCommand(proc remoteProcess, input string) (string, int, error) {
	inputDone := writeRemoteInput(proc.Stdin(), input)
	stderr := make(chan string, 1)
	go func() { stderr <- readRemoteDiagnostic(proc.Stderr()) }()
	stdout := readRemoteDiagnostic(proc.Stdout())
	diagnostic := <-stderr
	<-inputDone
	code, err := proc.Wait()
	if err == nil && code != 0 {
		if diagnostic == "" {
			diagnostic = fmt.Sprintf("remote command exited with status %d", code)
		}
		err = conn.APIError{Code: conn.ErrCodeInternal, Stage: conn.StageChannel, Message: diagnostic}
	}
	return stdout, code, err
}

func readRemoteDiagnostic(r io.Reader) string {
	var out strings.Builder
	if _, err := io.CopyN(&out, r, maxMaintenanceDiagnosticBytes); err == nil {
		_, _ = io.Copy(io.Discard, r)
	}
	return strings.TrimSpace(out.String())
}
