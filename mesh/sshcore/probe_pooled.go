package sshcore

import (
	"context"
	"fmt"
	"time"
)

// ProbePooledConnection tests the same SSH transport used by sessions and
// forwards. acquire is the caller's pool operation (Authenticate or Borrow).
func ProbePooledConnection(ctx context.Context, timeoutSeconds int, acquire func(context.Context) (*PooledClient, error)) (ProbeReport, error) {
	start := time.Now()
	client, err := acquire(ctx)
	elapsed := time.Since(start).Milliseconds()
	report := ProbeReport{AvailableAuthMethods: []string{}, TotalMs: elapsed}
	if err != nil {
		stage := ProbeStage{Name: "ssh", Label: "SSH 连接", Status: "failed", DurationMs: elapsed, Detail: err.Error()}
		report.FailedStage, report.Error = stage.Name, stage.Detail
		report.Stages = []ProbeStage{stage}
		return report, err
	}
	defer client.Release()

	report.Authenticated = true
	report.AvailableAuthMethods = append(report.AvailableAuthMethods, client.entry.dialed.authMethods...)
	report.ServerVersion = client.ServerVersion()
	report.HostKeyAlgorithm = client.HostKeyAlgorithm()
	report.HostKeyFingerprint = client.HostKeyFingerprint()
	report.Stages = []ProbeStage{
		{Name: "ssh", Label: "SSH 连接", Status: "ok", DurationMs: elapsed, Detail: report.ServerVersion},
		{Name: "hostKey", Label: "主机指纹校验", Status: "ok", Detail: fmt.Sprintf("%s %s", report.HostKeyAlgorithm, report.HostKeyFingerprint)},
		{Name: "auth", Label: "身份认证", Status: "ok"},
	}
	probe := connectionProbe{report: &report, timeout: normalizeTimeout(timeoutSeconds)}
	err = probe.probeSystem(ctx, client.Client())
	report.TotalMs = time.Since(start).Milliseconds()
	report.OK = err == nil
	if err != nil {
		report.FailedStage, report.Error = "probe", err.Error()
	}
	return report, err
}
