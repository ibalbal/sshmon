package sshcore

import (
	"context"
	"fmt"
	"net"
	"strconv"
	"strings"
	"time"
)

func (p *connectionProbe) dial(ctx, dialCtx context.Context, hops []JumpConfig) (string, error) {
	if len(hops) == 0 {
		return "tcp", p.dialDirect(dialCtx)
	}
	start := time.Now()
	for idx, hop := range hops {
		suffix := ""
		if len(hops) > 1 {
			suffix = fmt.Sprintf(" #%d", idx+1)
		}
		stage, err := p.dialHop(ctx, dialCtx, idx, hop, suffix)
		if err != nil {
			if idx != 0 || stage != "tcp" {
				p.report.JumpConnectMs = time.Since(start).Milliseconds()
			}
			return stage, err
		}
	}
	return "jumpForward", p.dialJumpTarget(ctx, start, hops[len(hops)-1])
}

func (p *connectionProbe) dialDirect(ctx context.Context) error {
	start := time.Now()
	raw, err := dialTransport(ctx, p.targetAddr, p.timeout, hintFor(p.req, PoolLaneInteractive), p.opts)
	p.rawConn = raw
	p.report.TCPConnectMs = time.Since(start).Milliseconds()
	stage := ProbeStage{Name: "tcp", Label: "TCP 连接", DurationMs: p.report.TCPConnectMs}
	if err != nil {
		stage.Status, stage.Detail = "failed", err.Error()
		p.report.Stages = append(p.report.Stages, stage)
		return err
	}

	stage.Status, stage.Detail = "ok", fmt.Sprintf("已连接到 %s", p.targetAddr)
	peerID := strings.TrimSpace(p.req.PeerNodeID)
	switch {
	case p.isHostSSH:
		stage.Detail = fmt.Sprintf("经组网节点 %s 本机 SSH 隧道连接", peerID)
	case peerID != "":
		stage.Detail = fmt.Sprintf("经组网节点 %s 连接到 %s", peerID, p.targetAddr)
	case p.req.BypassTUN:
		stage.Detail = fmt.Sprintf("直连绕过 TUN 连接到 %s", p.targetAddr)
	}
	p.report.Stages = append(p.report.Stages, stage, ProbeStage{
		Name: "jump", Label: "跳板机隧道", Status: "skipped", Detail: "未配置跳板机",
	})
	return nil
}

func (p *connectionProbe) dialHop(ctx, dialCtx context.Context, idx int, hop JumpConfig, suffix string) (string, error) {
	host, port := strings.TrimSpace(hop.Host), normalizePort(hop.Port)
	addr := net.JoinHostPort(host, strconv.Itoa(port))
	raw, stage, err := p.openHopTransport(ctx, dialCtx, idx, addr, suffix)
	if err != nil {
		return stage, err
	}
	p.jumpConns = append(p.jumpConns, raw)

	start := time.Now()
	user := strings.TrimSpace(hop.Username)
	client, err := p.handshakeHop(ctx, raw, idx, hop, host, port, user)
	auth := ProbeStage{Name: "jumpAuth", Label: "跳板机认证" + suffix, DurationMs: time.Since(start).Milliseconds()}
	if err != nil {
		auth.Status, auth.Detail = "failed", err.Error()
	} else {
		p.jumpClients = append(p.jumpClients, client)
		auth.Status, auth.Detail = "ok", fmt.Sprintf("跳板机%s %s@%s 认证通过", suffix, user, addr)
	}
	p.report.Stages = append(p.report.Stages, auth)
	return auth.Name, err
}

func (p *connectionProbe) openHopTransport(ctx, dialCtx context.Context, idx int, addr, suffix string) (net.Conn, string, error) {
	if idx == 0 {
		start := time.Now()
		raw, err := dialTransport(dialCtx, addr, p.timeout, hintFor(p.req, PoolLaneInteractive), p.opts)
		p.report.TCPConnectMs = time.Since(start).Milliseconds()
		stage := ProbeStage{Name: "tcp", Label: "TCP 连接", DurationMs: p.report.TCPConnectMs}
		stage.Status, stage.Detail = "ok", fmt.Sprintf("已连接到跳板机%s %s", suffix, addr)
		if err != nil {
			stage.Status, stage.Detail = "failed", fmt.Sprintf("连接跳板机 %s 失败: %v", addr, err)
		}
		p.report.Stages = append(p.report.Stages, stage)
		return raw, stage.Name, err
	}

	start := time.Now()
	tunCtx, cancel := context.WithTimeout(ctx, p.timeout)
	prev := p.jumpClients[len(p.jumpClients)-1]
	raw, err := prev.DialContext(tunCtx, "tcp", addr)
	cancel()
	if err != nil {
		p.report.Stages = append(p.report.Stages, ProbeStage{
			Name: "jumpForward", Label: "多级跳板转发" + suffix, Status: "failed",
			DurationMs: time.Since(start).Milliseconds(),
			Detail:     fmt.Sprintf("转发至下一跳 %s 失败: %v", addr, err),
		})
	}
	return raw, "jumpForward", err
}

func (p *connectionProbe) dialJumpTarget(ctx context.Context, start time.Time, lastHop JumpConfig) error {
	lastJump := p.jumpClients[len(p.jumpClients)-1]
	lastAddr := net.JoinHostPort(strings.TrimSpace(lastHop.Host), strconv.Itoa(normalizePort(lastHop.Port)))
	forwardStart := time.Now()
	tunCtx, cancel := context.WithTimeout(ctx, p.timeout)
	raw, err := lastJump.DialContext(tunCtx, "tcp", p.targetAddr)
	cancel()
	p.rawConn = raw
	stage := ProbeStage{Name: "jumpForward", Label: "内网隧道转发", DurationMs: time.Since(forwardStart).Milliseconds()}
	p.report.JumpConnectMs = time.Since(start).Milliseconds()
	if err != nil {
		stage.Status, stage.Detail = "failed", fmt.Sprintf("经跳板机转发至 %s 失败: %v", p.targetAddr, err)
	} else {
		stage.Status, stage.Detail = "ok", fmt.Sprintf("经 %s 建立至 %s 的隧道", lastAddr, p.targetAddr)
	}
	p.report.Stages = append(p.report.Stages, stage)
	return err
}
