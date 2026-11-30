package sshcore

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
)

// TestConnection performs a fresh multi-stage diagnostic probe against req and returns
// per-stage latencies, server version, host key info, advertised auth methods, and `uname -srm`.
func TestConnection(ctx context.Context, req ConnectionRequest, opts DialOptions) ProbeReport {
	totalStart := time.Now()
	report := ProbeReport{
		AvailableAuthMethods: []string{},
		Stages:               []ProbeStage{},
	}

	finalize := func(failedStage string, err error) ProbeReport {
		report.TotalMs = time.Since(totalStart).Milliseconds()
		if err != nil {
			report.OK = false
			report.FailedStage = failedStage
			report.Error = err.Error()
		}
		return report
	}

	if err := validateConnectionRequest(req); err != nil {
		report.Stages = append(report.Stages, ProbeStage{
			Name:   "tcp",
			Label:  "TCP 连接",
			Status: "failed",
			Detail: err.Error(),
		})
		return finalize("tcp", err)
	}

	isHostSSH := IsHostSSHRoute(req.PeerRoute)
	displayHost, khHost, khPort := resolveTargetHostKeyIdentity(req)
	port := normalizePort(req.Port)
	user := strings.TrimSpace(req.Username)
	timeout := normalizeTimeout(req.TimeoutSeconds)
	targetAddr := net.JoinHostPort(displayHost, strconv.Itoa(port))
	handshakeAddr := net.JoinHostPort(khHost, strconv.Itoa(khPort))

	var (
		rawConn    net.Conn
		jumpConn   net.Conn
		jumpClient *ssh.Client
	)
	defer func() {
		if rawConn != nil {
			_ = rawConn.Close()
		}
		if jumpClient != nil {
			_ = jumpClient.Close()
		}
		if jumpConn != nil {
			_ = jumpConn.Close()
		}
	}()

	hasJump := req.Jump != nil && strings.TrimSpace(req.Jump.Host) != ""
	dialCtx, cancelDial := context.WithTimeout(ctx, timeout)
	defer cancelDial()

	if hasJump {
		if err := validateHostAndUser(req.Jump.Host, req.Jump.Username); err != nil {
			report.Stages = append(report.Stages, ProbeStage{
				Name:   "tcp",
				Label:  "TCP 连接",
				Status: "failed",
				Detail: "跳板机地址或用户名无效",
			})
			return finalize("tcp", fmt.Errorf("jump host invalid: %w", err))
		}
		jHost := strings.TrimSpace(req.Jump.Host)
		jPort := normalizePort(req.Jump.Port)
		jUser := strings.TrimSpace(req.Jump.Username)
		jAddr := net.JoinHostPort(jHost, strconv.Itoa(jPort))
		jKHHost, jKHPort := jHost, jPort
		if isHostSSH {
			jKHHost = HostSSHKnownHostAlias(req.PeerNodeID)
			jKHPort = 22
		}
		jHandshakeAddr := net.JoinHostPort(jKHHost, strconv.Itoa(jKHPort))

		// Stage 1: TCP to jump host
		tcpStart := time.Now()
		var err error
		jumpConn, err = dialTransport(dialCtx, jAddr, timeout, req.BypassTUN, req.PeerNodeID, req.PeerRoute, opts)
		report.TCPConnectMs = time.Since(tcpStart).Milliseconds()
		if err != nil {
			report.Stages = append(report.Stages, ProbeStage{
				Name:       "tcp",
				Label:      "TCP 连接",
				Status:     "failed",
				DurationMs: report.TCPConnectMs,
				Detail:     fmt.Sprintf("连接跳板机 %s 失败: %v", jAddr, err),
			})
			return finalize("tcp", err)
		}
		report.Stages = append(report.Stages, ProbeStage{
			Name:       "tcp",
			Label:      "TCP 连接",
			Status:     "ok",
			DurationMs: report.TCPConnectMs,
			Detail:     fmt.Sprintf("已连接到跳板机 %s", jAddr),
		})

		// Stage 2: Jump SSH handshake + authentication
		jumpStart := time.Now()
		jAuth, cleanupJAuth, jErr := buildAuthMethods(ctx, authSpec{
			Host:           jHost,
			Port:           jPort,
			Username:       jUser,
			AuthMethod:     req.Jump.AuthMethod,
			Password:       req.Jump.Password,
			PrivateKeyPath: req.Jump.PrivateKeyPath,
			PrivateKeyPEM:  req.Jump.PrivateKeyPEM,
			Passphrase:     req.Jump.Passphrase,
		}, opts.Broker, opts.PromptSessionID, nil, false)
		if jErr != nil {
			jumpAuthMs := time.Since(jumpStart).Milliseconds()
			report.JumpConnectMs = jumpAuthMs
			report.Stages = append(report.Stages, ProbeStage{
				Name:       "jumpAuth",
				Label:      "跳板机认证",
				Status:     "failed",
				DurationMs: jumpAuthMs,
				Detail:     jErr.Error(),
			})
			return finalize("jumpAuth", jErr)
		}
		defer cleanupJAuth()

		jHK := buildHostKeyCallback(ctx, true, jKHHost, jKHPort, jUser, req.KnownHostsPath, opts, nil)
		hsCtx := ctx
		var cancelJHS context.CancelFunc
		if opts.Broker == nil {
			hsCtx, cancelJHS = context.WithTimeout(ctx, timeout)
		} else {
			hsCtx, cancelJHS = context.WithTimeout(ctx, 3*time.Minute)
		}
		jumpClient, _, err = handshakeSSH(hsCtx, jumpConn, jHandshakeAddr, jUser, jAuth, jHK, timeout, opts.Broker != nil)
		cancelJHS()
		jumpAuthMs := time.Since(jumpStart).Milliseconds()
		if err != nil {
			report.JumpConnectMs = jumpAuthMs
			report.Stages = append(report.Stages, ProbeStage{
				Name:       "jumpAuth",
				Label:      "跳板机认证",
				Status:     "failed",
				DurationMs: jumpAuthMs,
				Detail:     err.Error(),
			})
			return finalize("jumpAuth", err)
		}
		report.Stages = append(report.Stages, ProbeStage{
			Name:       "jumpAuth",
			Label:      "跳板机认证",
			Status:     "ok",
			DurationMs: jumpAuthMs,
			Detail:     fmt.Sprintf("跳板机 %s@%s 认证通过", jUser, jAddr),
		})

		// Stage 3: Inner TCP forward tunnel through authenticated jump host
		jumpFwdStart := time.Now()
		tunCtx, cancelTun := context.WithTimeout(ctx, timeout)
		rawConn, err = jumpClient.DialContext(tunCtx, "tcp", targetAddr)
		cancelTun()
		jumpFwdMs := time.Since(jumpFwdStart).Milliseconds()
		report.JumpConnectMs = time.Since(jumpStart).Milliseconds()
		if err != nil {
			report.Stages = append(report.Stages, ProbeStage{
				Name:       "jumpForward",
				Label:      "内网隧道转发",
				Status:     "failed",
				DurationMs: jumpFwdMs,
				Detail:     fmt.Sprintf("经跳板机转发至 %s 失败: %v", targetAddr, err),
			})
			return finalize("jumpForward", err)
		}
		report.Stages = append(report.Stages, ProbeStage{
			Name:       "jumpForward",
			Label:      "内网隧道转发",
			Status:     "ok",
			DurationMs: jumpFwdMs,
			Detail:     fmt.Sprintf("经 %s 建立至 %s 的隧道", jAddr, targetAddr),
		})
	} else {
		// Stage 1: Direct / BypassTUN / Mesh SUBNET_TCP / Mesh HOST_SSH
		tcpStart := time.Now()
		var err error
		rawConn, err = dialTransport(dialCtx, targetAddr, timeout, req.BypassTUN, req.PeerNodeID, req.PeerRoute, opts)
		report.TCPConnectMs = time.Since(tcpStart).Milliseconds()
		if err != nil {
			report.Stages = append(report.Stages, ProbeStage{
				Name:       "tcp",
				Label:      "TCP 连接",
				Status:     "failed",
				DurationMs: report.TCPConnectMs,
				Detail:     err.Error(),
			})
			return finalize("tcp", err)
		}
		detail := fmt.Sprintf("已连接到 %s", targetAddr)
		if isHostSSH {
			detail = fmt.Sprintf("经组网节点 %s 本机 SSH 隧道连接", strings.TrimSpace(req.PeerNodeID))
		} else if strings.TrimSpace(req.PeerNodeID) != "" {
			detail = fmt.Sprintf("经组网节点 %s 连接到 %s", strings.TrimSpace(req.PeerNodeID), targetAddr)
		} else if req.BypassTUN {
			detail = fmt.Sprintf("直连绕过 TUN 连接到 %s", targetAddr)
		}
		report.Stages = append(report.Stages, ProbeStage{
			Name:       "tcp",
			Label:      "TCP 连接",
			Status:     "ok",
			DurationMs: report.TCPConnectMs,
			Detail:     detail,
		})
		// Stage 2: Jump skipped
		report.Stages = append(report.Stages, ProbeStage{
			Name:       "jump",
			Label:      "跳板机隧道",
			Status:     "skipped",
			DurationMs: 0,
			Detail:     "未配置跳板机",
		})
	}

	// Stage 3, 4, 5: SSH Handshake + Host Key + Auth
	obs := newAuthObserver()
	targetAuth, cleanupTargetAuth, err := buildAuthMethods(ctx, authSpec{
		Host:           displayHost,
		Port:           port,
		Username:       user,
		AuthMethod:     req.AuthMethod,
		Password:       req.Password,
		PrivateKeyPath: req.PrivateKeyPath,
		PrivateKeyPEM:  req.PrivateKeyPEM,
		Passphrase:     req.Passphrase,
	}, opts.Broker, opts.PromptSessionID, obs, true)
	if err != nil {
		report.Stages = append(report.Stages, ProbeStage{
			Name:   "auth",
			Label:  "身份认证",
			Status: "failed",
			Detail: err.Error(),
		})
		return finalize("auth", err)
	}
	defer cleanupTargetAuth()

	var (
		stageMu          sync.Mutex
		handshakeStart   = time.Now()
		hostKeyCalled    bool
		hostKeyErr       error
		hostKeyStart     time.Time
		hostKeyDurMs     int64
		handshakeDurMs   int64
		authStart        time.Time
	)

	baseHK := buildHostKeyCallback(ctx, false, khHost, khPort, user, req.KnownHostsPath, opts, func(algo, fp string) {
		stageMu.Lock()
		report.HostKeyAlgorithm = algo
		report.HostKeyFingerprint = fp
		stageMu.Unlock()
	})

	wrappedHK := func(hostname string, remote net.Addr, key ssh.PublicKey) error {
		now := time.Now()
		stageMu.Lock()
		hostKeyCalled = true
		hostKeyStart = now
		handshakeDurMs = now.Sub(handshakeStart).Milliseconds()
		stageMu.Unlock()

		hkErr := baseHK(hostname, remote, key)

		end := time.Now()
		stageMu.Lock()
		hostKeyErr = hkErr
		hostKeyDurMs = end.Sub(hostKeyStart).Milliseconds()
		authStart = end
		stageMu.Unlock()
		return hkErr
	}

	hsCtx := ctx
	var cancelHS context.CancelFunc
	if opts.Broker == nil {
		hsCtx, cancelHS = context.WithTimeout(ctx, timeout)
	} else {
		hsCtx, cancelHS = context.WithTimeout(ctx, 3*time.Minute)
	}
	client, serverVer, hsErr := handshakeSSH(hsCtx, rawConn, handshakeAddr, user, targetAuth, wrappedHK, timeout, opts.Broker != nil)
	cancelHS()

	report.ServerVersion = serverVer
	report.AvailableAuthMethods = obs.list()

	stageMu.Lock()
	hkCalled := hostKeyCalled
	hkErr := hostKeyErr
	hsMs := handshakeDurMs
	hkMs := hostKeyDurMs
	aStart := authStart
	stageMu.Unlock()

	if !hkCalled {
		// Failed before host key verification (banner/KEX failure)
		report.SSHHandshakeMs = time.Since(handshakeStart).Milliseconds()
		report.Stages = append(report.Stages, ProbeStage{
			Name:       "handshake",
			Label:      "SSH 握手",
			Status:     "failed",
			DurationMs: report.SSHHandshakeMs,
			Detail:     fmt.Sprintf("%v", hsErr),
		})
		return finalize("handshake", hsErr)
	}

	report.SSHHandshakeMs = hsMs
	hsDetail := "SSH 传输层握手成功"
	if serverVer != "" {
		hsDetail = serverVer
	}
	report.Stages = append(report.Stages, ProbeStage{
		Name:       "handshake",
		Label:      "SSH 握手",
		Status:     "ok",
		DurationMs: hsMs,
		Detail:     hsDetail,
	})

	if hkErr != nil {
		report.Stages = append(report.Stages, ProbeStage{
			Name:       "hostKey",
			Label:      "主机指纹校验",
			Status:     "failed",
			DurationMs: hkMs,
			Detail:     hkErr.Error(),
		})
		return finalize("hostKey", hkErr)
	}
	report.Stages = append(report.Stages, ProbeStage{
		Name:       "hostKey",
		Label:      "主机指纹校验",
		Status:     "ok",
		DurationMs: hkMs,
		Detail:     fmt.Sprintf("%s %s", report.HostKeyAlgorithm, report.HostKeyFingerprint),
	})

	authDurMs := int64(0)
	if !aStart.IsZero() {
		authDurMs = time.Since(aStart).Milliseconds()
	}
	if hsErr != nil {
		report.Stages = append(report.Stages, ProbeStage{
			Name:       "auth",
			Label:      "身份认证",
			Status:     "failed",
			DurationMs: authDurMs,
			Detail:     hsErr.Error(),
		})
		return finalize("auth", hsErr)
	}
	defer client.Close()
	// Prevent double-close of rawConn since client.Close() closes it.
	rawConn = nil

	report.Authenticated = true
	authDetail := fmt.Sprintf("用户 %s 认证通过", user)
	if len(report.AvailableAuthMethods) > 0 {
		authDetail = fmt.Sprintf("用户 %s 认证通过 (%s)", user, strings.Join(report.AvailableAuthMethods, ", "))
	}
	report.Stages = append(report.Stages, ProbeStage{
		Name:       "auth",
		Label:      "身份认证",
		Status:     "ok",
		DurationMs: authDurMs,
		Detail:     authDetail,
	})

	// Stage 6: Remote system probe (`uname -srm`)
	probeStart := time.Now()
	probeCtx, cancelProbe := context.WithTimeout(ctx, minDuration(timeout, 10*time.Second))
	summary, probeErr := runShortProbeCommand(probeCtx, client, "uname -srm")
	cancelProbe()
	probeDurMs := time.Since(probeStart).Milliseconds()

	if probeErr != nil {
		report.Stages = append(report.Stages, ProbeStage{
			Name:       "probe",
			Label:      "远端系统探测",
			Status:     "failed",
			DurationMs: probeDurMs,
			Detail:     probeErr.Error(),
		})
		return finalize("probe", probeErr)
	}

	report.RemoteSystemSummary = summary
	report.Stages = append(report.Stages, ProbeStage{
		Name:       "probe",
		Label:      "远端系统探测",
		Status:     "ok",
		DurationMs: probeDurMs,
		Detail:     summary,
	})
	report.OK = true
	report.TotalMs = time.Since(totalStart).Milliseconds()
	return report
}

func runShortProbeCommand(ctx context.Context, client *ssh.Client, cmd string) (string, error) {
	sess, err := client.NewSession()
	if err != nil {
		return "", err
	}
	defer sess.Close()

	var stdout, stderr bytes.Buffer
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
