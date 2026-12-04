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

	hops, err := EffectiveJumpChain(req)
	if err != nil {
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
		rawConn     net.Conn
		jumpConns   []net.Conn
		jumpClients []*ssh.Client
	)
	defer func() {
		if rawConn != nil {
			_ = rawConn.Close()
		}
		for i := len(jumpClients) - 1; i >= 0; i-- {
			_ = jumpClients[i].Close()
		}
		for i := len(jumpConns) - 1; i >= 0; i-- {
			_ = jumpConns[i].Close()
		}
	}()

	dialCtx, cancelDial := context.WithTimeout(ctx, timeout)
	defer cancelDial()

	if len(hops) > 0 {
		jumpOverallStart := time.Now()
		for idx, hop := range hops {
			jHost := strings.TrimSpace(hop.Host)
			jPort := normalizePort(hop.Port)
			jUser := strings.TrimSpace(hop.Username)
			jAddr := net.JoinHostPort(jHost, strconv.Itoa(jPort))
			jKHHost, jKHPort := jHost, jPort
			if idx == 0 && isHostSSH {
				jKHHost = HostSSHKnownHostAlias(req.PeerNodeID)
				jKHPort = 22
			}
			jHandshakeAddr := net.JoinHostPort(jKHHost, strconv.Itoa(jKHPort))

			hopLabelSuffix := ""
			if len(hops) > 1 {
				hopLabelSuffix = fmt.Sprintf(" #%d", idx+1)
			}

			var hopConn net.Conn
			if idx == 0 {
				tcpStart := time.Now()
				hopConn, err = dialTransportWithControlSocket(dialCtx, jAddr, timeout, req.BypassTUN, req.PeerNodeID, req.PeerRoute, req.MeshControlSocket, opts)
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
					Detail:     fmt.Sprintf("已连接到跳板机%s %s", hopLabelSuffix, jAddr),
				})
			} else {
				prevClient := jumpClients[len(jumpClients)-1]
				hopTunStart := time.Now()
				tunCtx, cancelTun := context.WithTimeout(ctx, timeout)
				hopConn, err = prevClient.DialContext(tunCtx, "tcp", jAddr)
				cancelTun()
				hopTunMs := time.Since(hopTunStart).Milliseconds()
				if err != nil {
					report.JumpConnectMs = time.Since(jumpOverallStart).Milliseconds()
					report.Stages = append(report.Stages, ProbeStage{
						Name:       "jumpForward",
						Label:      "多级跳板转发" + hopLabelSuffix,
						Status:     "failed",
						DurationMs: hopTunMs,
						Detail:     fmt.Sprintf("转发至下一跳 %s 失败: %v", jAddr, err),
					})
					return finalize("jumpForward", err)
				}
			}
			jumpConns = append(jumpConns, hopConn)

			hopAuthStart := time.Now()
			jAuth, cleanupJAuth, jErr := buildAuthMethods(
				ctx,
				authSpecFromJump(hop, jHost, jPort, opts),
				opts.Broker,
				opts.PromptSessionID,
				nil,
				false,
			)
			if jErr != nil {
				hopAuthMs := time.Since(hopAuthStart).Milliseconds()
				report.JumpConnectMs = time.Since(jumpOverallStart).Milliseconds()
				report.Stages = append(report.Stages, ProbeStage{
					Name:       "jumpAuth",
					Label:      "跳板机认证" + hopLabelSuffix,
					Status:     "failed",
					DurationMs: hopAuthMs,
					Detail:     jErr.Error(),
				})
				return finalize("jumpAuth", jErr)
			}

			jHK := buildHostKeyCallback(ctx, true, jKHHost, jKHPort, jUser, req.KnownHostsPath, opts, nil)
			hsCtx := ctx
			var cancelJHS context.CancelFunc
			if opts.Broker == nil {
				hsCtx, cancelJHS = context.WithTimeout(ctx, timeout)
			} else {
				hsCtx, cancelJHS = context.WithTimeout(ctx, 3*time.Minute)
			}
			hopClient, _, hErr := handshakeSSH(hsCtx, hopConn, jHandshakeAddr, jUser, jAuth, jHK, timeout, opts.Broker != nil)
			cancelJHS()
			cleanupJAuth()
			hopAuthMs := time.Since(hopAuthStart).Milliseconds()
			if hErr != nil {
				report.JumpConnectMs = time.Since(jumpOverallStart).Milliseconds()
				report.Stages = append(report.Stages, ProbeStage{
					Name:       "jumpAuth",
					Label:      "跳板机认证" + hopLabelSuffix,
					Status:     "failed",
					DurationMs: hopAuthMs,
					Detail:     hErr.Error(),
				})
				return finalize("jumpAuth", hErr)
			}
			jumpClients = append(jumpClients, hopClient)
			report.Stages = append(report.Stages, ProbeStage{
				Name:       "jumpAuth",
				Label:      "跳板机认证" + hopLabelSuffix,
				Status:     "ok",
				DurationMs: hopAuthMs,
				Detail:     fmt.Sprintf("跳板机%s %s@%s 认证通过", hopLabelSuffix, jUser, jAddr),
			})
		}

		// Inner TCP forward tunnel through innermost jump host
		lastJump := jumpClients[len(jumpClients)-1]
		lastHop := hops[len(hops)-1]
		lastAddr := net.JoinHostPort(strings.TrimSpace(lastHop.Host), strconv.Itoa(normalizePort(lastHop.Port)))
		jumpFwdStart := time.Now()
		tunCtx, cancelTun := context.WithTimeout(ctx, timeout)
		rawConn, err = lastJump.DialContext(tunCtx, "tcp", targetAddr)
		cancelTun()
		jumpFwdMs := time.Since(jumpFwdStart).Milliseconds()
		report.JumpConnectMs = time.Since(jumpOverallStart).Milliseconds()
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
			Detail:     fmt.Sprintf("经 %s 建立至 %s 的隧道", lastAddr, targetAddr),
		})
	} else {
		// Stage 1: Direct / BypassTUN / Mesh SUBNET_TCP / Mesh HOST_SSH
		tcpStart := time.Now()
		rawConn, err = dialTransportWithControlSocket(dialCtx, targetAddr, timeout, req.BypassTUN, req.PeerNodeID, req.PeerRoute, req.MeshControlSocket, opts)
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
	targetAuth, cleanupTargetAuth, err := buildAuthMethods(
		ctx,
		authSpecFromRequest(req, displayHost, port, opts),
		opts.Broker,
		opts.PromptSessionID,
		obs,
		true,
	)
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
		stageMu        sync.Mutex
		handshakeStart = time.Now()
		hostKeyCalled  bool
		hostKeyErr     error
		hostKeyStart   time.Time
		hostKeyDurMs   int64
		handshakeDurMs int64
		authStart      time.Time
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
