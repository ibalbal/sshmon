package sshcore

import (
	"bytes"
	"context"
	"errors"
	"net"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

type connectionProbe struct {
	req       ConnectionRequest
	opts      DialOptions
	report    *ProbeReport
	timeout   time.Duration
	isHostSSH bool

	displayHost string
	targetAddr  string
	khHost      string
	khPort      int
	user        string
	port        int

	rawConn     net.Conn
	jumpConns   []net.Conn
	jumpClients []*ssh.Client
	attempt     *authAttempt
}

// TestConnection performs a fresh multi-stage diagnostic probe against req and returns
// per-stage latencies, server version, host key info, advertised auth methods, and `uname -srm`.
func TestConnection(ctx context.Context, req ConnectionRequest, opts DialOptions) ProbeReport {
	report, _ := ProbeConnection(ctx, req, opts)
	return report
}

// ProbeConnection also returns the original error for callers that need to classify the failure.
func ProbeConnection(ctx context.Context, req ConnectionRequest, opts DialOptions) (ProbeReport, error) {
	start := time.Now()
	report := ProbeReport{
		AvailableAuthMethods: []string{},
		Stages:               []ProbeStage{},
	}
	finish := func(stage string, err error) (ProbeReport, error) {
		report.TotalMs = time.Since(start).Milliseconds()
		report.OK = err == nil
		if err != nil {
			report.FailedStage, report.Error = stage, err.Error()
		}
		return report, err
	}

	hops, err := probeJumpChain(req)
	if err != nil {
		report.Stages = append(report.Stages, ProbeStage{
			Name: "tcp", Label: "TCP 连接", Status: "failed", Detail: err.Error(),
		})
		return finish("tcp", err)
	}
	// Unsatisfiable policies (K7-5 password versus a required certificate)
	// are refused before any dial, as in the declaration constructor.
	if err := validateAuthPolicies(req, hops); err != nil {
		report.Stages = append(report.Stages, ProbeStage{
			Name: "auth", Label: "身份认证", Status: "failed", Detail: err.Error(),
		})
		return finish("auth", err)
	}

	displayHost, khHost, khPort := resolveTargetHostKeyIdentity(req)
	port := normalizePort(req.Port)
	p := connectionProbe{
		req: req, opts: opts, report: &report, timeout: normalizeTimeout(req.TimeoutSeconds),
		isHostSSH:   IsHostSSHRoute(req.PeerRoute),
		displayHost: displayHost, targetAddr: net.JoinHostPort(displayHost, strconv.Itoa(port)),
		khHost: khHost, khPort: khPort, user: strings.TrimSpace(req.Username), port: port,
	}
	defer p.close()
	// All endpoint pulls and prompts consume one probe budget.
	budget := p.timeout
	if opts.Broker != nil {
		budget = 3 * time.Minute
	}
	ctx, cancelProbe := context.WithTimeout(ctx, budget)
	defer cancelProbe()
	p.attempt = newAuthAttempt(ctx)
	defer p.attempt.release(nil)

	dialCtx, cancelDial := context.WithTimeout(ctx, p.timeout)
	defer cancelDial()
	stage, err := p.dial(ctx, dialCtx, hops)
	if err != nil {
		return finish(stage, err)
	}

	hsCtx, cancelHS := p.handshakeContext(ctx)
	defer cancelHS()

	obs := newAuthObserver()
	auth, authState, err := newEndpointScheduler(p.attempt,
		authSpecFromRequest(req, req.ServerID, nil, p.displayHost, p.port, opts),
		opts.Broker, opts.PromptSessionID, obs)
	if err != nil {
		report.Stages = append(report.Stages, ProbeStage{
			Name: "auth", Label: "身份认证", Status: "failed", Detail: err.Error(),
		})
		return finish("auth", err)
	}
	defer authState.revoke()

	client, stage, err := p.handshakeTarget(hsCtx, auth, authState, obs)
	authState.revoke()
	if err == nil {
		if err = p.attempt.advance(attemptAuthenticated); err == nil {
			err = p.attempt.commit(nil)
		}
		if err != nil {
			_ = client.Close()
			stage = "auth"
		}
	}
	if err != nil {
		return finish(stage, err)
	}
	defer client.Close()
	p.rawConn = nil // The SSH client owns the target connection after handshake.

	return finish("probe", p.probeSystem(ctx, standaloneProbe{client}))
}

func probeJumpChain(req ConnectionRequest) ([]JumpConfig, error) {
	if err := validateConnectionRequest(req); err != nil {
		return nil, err
	}
	return EffectiveJumpChain(req)
}

func (p *connectionProbe) close() {
	if p.rawConn != nil {
		_ = p.rawConn.Close()
	}
	for i := len(p.jumpClients) - 1; i >= 0; i-- {
		_ = p.jumpClients[i].Close()
	}
	for i := len(p.jumpConns) - 1; i >= 0; i-- {
		_ = p.jumpConns[i].Close()
	}
}

func (p *connectionProbe) probeSystem(ctx context.Context, client SSHChannels) error {
	start := time.Now()
	probeCtx, cancel := context.WithTimeout(ctx, minDuration(p.timeout, 10*time.Second))
	summary, err := runShortProbeCommand(probeCtx, client, "uname -srm")
	cancel()
	stage := ProbeStage{
		Name: "probe", Label: "远端系统探测", Status: "ok", DurationMs: time.Since(start).Milliseconds(), Detail: summary,
	}
	if err != nil {
		stage.Status, stage.Detail = "failed", err.Error()
	} else {
		p.report.RemoteSystemSummary = summary
	}
	p.report.Stages = append(p.report.Stages, stage)
	return err
}

func runShortProbeCommand(ctx context.Context, client SSHChannels, cmd string) (string, error) {
	sess, err := client.NewSession()
	if err != nil {
		return "", err
	}
	defer sess.Close()

	var stdout, stderr bytes.Buffer
	sess.Stdin = bytes.NewReader(nil)
	sess.Stdout = &stdout
	sess.Stderr = &stderr

	done := make(chan error, 1)
	go func() {
		done <- sess.Run(cmd)
	}()

	select {
	case <-ctx.Done():
		_ = sess.Close()
		return "", ctx.Err()
	case err := <-done:
		out := strings.TrimSpace(stdout.String())
		if err != nil {
			if out != "" {
				return out, nil
			}
			errText := strings.TrimSpace(stderr.String())
			if errText != "" {
				return "", errors.New(errText)
			}
			return "", err
		}
		return out, nil
	}
}

func minDuration(a, b time.Duration) time.Duration {
	if a < b {
		return a
	}
	return b
}

// A standalone probe owns the entire transport, without a pooled lease.
type standaloneProbe struct{ *ssh.Client }

func (c standaloneProbe) NewSession() (*Session, error) {
	s, err := c.Client.NewSession()
	if err != nil {
		return nil, err
	}
	return &Session{Session: s, release: func() {}}, nil
}
