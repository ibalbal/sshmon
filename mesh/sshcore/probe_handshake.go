package sshcore

import (
	"context"
	"fmt"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
)

func (p *connectionProbe) handshakeHop(ctx context.Context, raw net.Conn, idx int, hop JumpConfig, host string, port int, user string) (*ssh.Client, error) {
	hsCtx, cancel := p.handshakeContext(ctx)
	defer cancel()
	auth, state, err := newEndpointScheduler(p.attempt,
		authSpecFromJump(hop, p.req.ServerID, &idx, host, port, p.opts),
		p.opts.Broker, p.opts.PromptSessionID, nil)
	if err != nil {
		return nil, err
	}
	defer state.revoke()

	khHost, khPort := host, port
	if idx == 0 && p.isHostSSH {
		khHost, khPort = HostSSHKnownHostAlias(p.req.PeerNodeID), 22
	}
	addr := net.JoinHostPort(khHost, strconv.Itoa(khPort))
	hk := wrapHostKeyCallback(hsCtx, p.req.ServerID, true, &idx, khHost, khPort, user, p.opts, nil)
	client, _, _, err := handshakeSSH(hsCtx, p.attempt, raw, addr, user, auth, hk, p.timeout, p.opts.Broker != nil)
	state.revoke()
	return client, err
}

func (p *connectionProbe) handshakeContext(ctx context.Context) (context.Context, context.CancelFunc) {
	timeout := p.timeout
	if p.opts.Broker != nil {
		timeout = 3 * time.Minute
	}
	return context.WithTimeout(ctx, timeout)
}

type probeHostKeyTiming struct {
	started, finished      time.Time
	algorithm, fingerprint string
	err                    error
}

func (p *connectionProbe) handshakeTarget(ctx context.Context, auth *authScheduler, _ *endpointAuth, obs *authObserver) (*ssh.Client, string, error) {
	var mu sync.Mutex
	var hostKey probeHostKeyTiming
	start := time.Now()

	base := wrapHostKeyCallback(ctx, p.req.ServerID, false, nil, p.khHost, p.khPort, p.user, p.opts, func(algo, fp string) {
		mu.Lock()
		hostKey.algorithm, hostKey.fingerprint = algo, fp
		mu.Unlock()
	})
	callback := func(hostname string, remote net.Addr, key ssh.PublicKey) error {
		began := time.Now()
		mu.Lock()
		hostKey.started = began
		mu.Unlock()

		err := base(hostname, remote, key)

		finished := time.Now()
		mu.Lock()
		hostKey.err, hostKey.finished = err, finished
		mu.Unlock()
		return err
	}

	addr := net.JoinHostPort(p.khHost, strconv.Itoa(p.khPort))
	client, version, _, err := handshakeSSH(ctx, p.attempt, p.rawConn, addr, p.user, auth, callback, p.timeout, p.opts.Broker != nil)

	p.report.ServerVersion = version
	p.report.AvailableAuthMethods = obs.list()
	mu.Lock()
	result := hostKey
	mu.Unlock()
	p.report.HostKeyAlgorithm, p.report.HostKeyFingerprint = result.algorithm, result.fingerprint
	stage, err := p.recordHandshake(start, result, err)
	return client, stage, err
}

func (p *connectionProbe) recordHandshake(start time.Time, hostKey probeHostKeyTiming, handshakeErr error) (string, error) {
	report := p.report
	handshake := ProbeStage{Name: "handshake", Label: "SSH 握手"}
	if hostKey.started.IsZero() {
		report.SSHHandshakeMs = time.Since(start).Milliseconds()
		handshake.Status, handshake.DurationMs = "failed", report.SSHHandshakeMs
		handshake.Detail = fmt.Sprintf("%v", handshakeErr)
		report.Stages = append(report.Stages, handshake)
		return handshake.Name, handshakeErr
	}

	report.SSHHandshakeMs = hostKey.started.Sub(start).Milliseconds()
	handshake.Status, handshake.DurationMs = "ok", report.SSHHandshakeMs
	handshake.Detail = report.ServerVersion
	if handshake.Detail == "" {
		handshake.Detail = "SSH 传输层握手成功"
	}
	report.Stages = append(report.Stages, handshake)

	keyCheck := ProbeStage{Name: "hostKey", Label: "主机指纹校验"}
	if !hostKey.finished.IsZero() {
		keyCheck.DurationMs = hostKey.finished.Sub(hostKey.started).Milliseconds()
	}
	if hostKey.err != nil {
		keyCheck.Status, keyCheck.Detail = "failed", hostKey.err.Error()
		report.Stages = append(report.Stages, keyCheck)
		return keyCheck.Name, hostKey.err
	}
	keyCheck.Status, keyCheck.Detail = "ok", fmt.Sprintf("%s %s", report.HostKeyAlgorithm, report.HostKeyFingerprint)
	report.Stages = append(report.Stages, keyCheck)

	auth := ProbeStage{Name: "auth", Label: "身份认证"}
	if !hostKey.finished.IsZero() {
		auth.DurationMs = time.Since(hostKey.finished).Milliseconds()
	}
	if handshakeErr != nil {
		auth.Status, auth.Detail = "failed", handshakeErr.Error()
	} else {
		report.Authenticated = true
		auth.Status, auth.Detail = "ok", fmt.Sprintf("用户 %s 认证通过", p.user)
		if len(report.AvailableAuthMethods) > 0 {
			auth.Detail = fmt.Sprintf("用户 %s 认证通过 (%s)", p.user, strings.Join(report.AvailableAuthMethods, ", "))
		}
	}
	report.Stages = append(report.Stages, auth)
	return auth.Name, handshakeErr
}
