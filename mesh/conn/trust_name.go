package conn

import (
	"cmp"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// ResolveTrustTarget resolves the configuration used for host-key verification
// without requiring a reachable route or an available SSH engine.
func (p *RoutePlanner) ResolveTrustTarget(ctx context.Context, target ConnectionTarget) (ConnectionTarget, error) {
	if err := validatePlanInput(target, StreamKindPTY); err != nil {
		return ConnectionTarget{}, err
	}
	resolved, local, err := p.prepareTarget(target)
	if err != nil {
		return ConnectionTarget{}, err
	}
	if local != "" || resolved.PeerService == proto.PeerServicePeer {
		return ConnectionTarget{}, fmt.Errorf("%w: target has no SSH host key", ErrInvalidTarget)
	}
	cfg, _, err := resolveTarget(ctx, &resolved, p.cfg.SSHConfig)
	if err != nil {
		return ConnectionTarget{}, err
	}
	if _, err := p.resolveSSHProxy(ctx, &resolved, cfg, p.cfg.SSHConfig); err != nil && !errors.Is(err, ErrOpenSSHUnsupported) {
		return ConnectionTarget{}, err
	}
	return resolved, nil
}

// TrustName computes the canonical known_hosts host token, port, and display scope (P1-00 §8 Q14).
func TrustName(t ConnectionTarget) (host string, port int, scope string) {
	peerID := strings.TrimSpace(t.PeerNodeID)
	lowerPeer, p, rawHost := strings.ToLower(peerID), normalizePort(t.Port), strings.TrimSpace(t.Host)
	if peerID != "" && t.PeerService == proto.PeerServiceHostSSH && len(t.JumpChain) == 0 {
		return sshcore.HostSSHKnownHostAlias(peerID), 22, "hostSSH: " + lowerPeer
	}
	hasJump, hasSubnet := len(t.JumpChain) > 0, peerID != "" && t.PeerService == proto.PeerServiceSubnet
	if cleanIP, ok := parseScopedPrivateIP(rawHost); ok && (hasJump || hasSubnet) {
		var parts []string
		if hasSubnet {
			parts = append(parts, "subnet: "+lowerPeer)
		}
		if hasJump {
			hops := make([]string, 0, len(t.JumpChain))
			for i, hop := range t.JumpChain {
				hh := strings.ToLower(trimHostBrackets(strings.TrimSpace(hop.Host)))
				if i == 0 && peerID != "" && t.PeerService == proto.PeerServiceHostSSH && hh == "" {
					hops = append(hops, sshcore.HostSSHKnownHostAlias(peerID))
				} else {
					hops = append(hops, net.JoinHostPort(hh, strconv.Itoa(normalizePort(hop.Port))))
				}
			}
			parts = append(parts, "jump: "+strings.Join(hops, " -> "))
		}
		scope = strings.Join(parts, " | ")
		return scopedTrustName(scope, cleanIP, p), p, scope
	}
	return rawHost, p, ""
}

// TrustNameForHop computes the trust identity for jump hop hopIndex (0 = outermost).
func TrustNameForHop(t ConnectionTarget, hopIndex int) (string, int, string) {
	if hopIndex < 0 || hopIndex >= len(t.JumpChain) {
		return "", 22, ""
	}
	peerID := strings.TrimSpace(t.PeerNodeID)
	if hopIndex == 0 && peerID != "" && t.PeerService == proto.PeerServiceHostSSH {
		return sshcore.HostSSHKnownHostAlias(peerID), 22, "hostSSH: " + strings.ToLower(peerID)
	}
	hop := t.JumpChain[hopIndex]
	sub := ConnectionTarget{Host: hop.Host, Port: hop.Port, JumpChain: t.JumpChain[:hopIndex]}
	if t.PeerService == proto.PeerServiceSubnet || (hopIndex > 0 && peerID != "" && t.PeerService == proto.PeerServiceHostSSH) {
		sub.PeerNodeID, sub.PeerService = t.PeerNodeID, t.PeerService
	}
	return TrustName(sub)
}

// TrustNameForRequest adapts legacy sshcore.ConnectionRequest callers to TrustName.
func TrustNameForRequest(req sshcore.ConnectionRequest) (string, int, string) {
	return TrustName(targetFromRequest(req))
}

// TrustNameForRequestHop adapts legacy sshcore.ConnectionRequest callers to TrustNameForHop.
func TrustNameForRequestHop(req sshcore.ConnectionRequest, hopIndex int) (string, int, string) {
	return TrustNameForHop(targetFromRequest(req), hopIndex)
}

func targetFromRequest(req sshcore.ConnectionRequest) ConnectionTarget {
	t := ConnectionTarget{ServerID: req.ServerID, Host: req.Host, Port: req.Port, Username: req.Username, PeerNodeID: req.PeerNodeID}
	if strings.TrimSpace(req.PeerNodeID) != "" {
		t.PeerService = proto.PeerServiceSubnet
		if sshcore.IsHostSSHRoute(req.PeerRoute) {
			t.PeerService = proto.PeerServiceHostSSH
		}
	}
	hops := req.JumpChain
	if len(hops) == 0 && req.Jump != nil {
		hops = []sshcore.JumpConfig{*req.Jump}
	}
	if len(hops) > 0 {
		t.JumpChain = make([]ConnectionHop, len(hops))
		for i, hop := range hops {
			id := strings.TrimSpace(hop.ID)
			if id == "" {
				id = fmt.Sprintf("hop-%d", i+1)
			}
			t.JumpChain[i] = ConnectionHop{
				ID:              id,
				Host:            hop.Host,
				Port:            hop.Port,
				Username:        hop.Username,
				AuthMethod:      hop.AuthMethod,
				PrivateKeyPath:  hop.PrivateKeyPath,
				IdentityFiles:   append([]string(nil), hop.IdentityFiles...),
				CertificatePath: hop.CertificatePath,
				IdentityAgent:   hop.IdentityAgent,
			}
		}
	}
	return t
}

func scopedTrustName(scope, cleanIP string, port int) string {
	sum := sha256.Sum256([]byte(scope))
	return fmt.Sprintf("%s%x-%s", scopedHostPrefix, sum[:6], net.JoinHostPort(cleanIP, strconv.Itoa(normalizePort(port))))
}

func parseScopedPrivateIP(raw string) (string, bool) {
	s, _, _ := strings.Cut(trimHostBrackets(strings.TrimSpace(raw)), "%")
	if ip := net.ParseIP(s); ip != nil && (ip.IsPrivate() || ip.IsLinkLocalUnicast() || ip.IsLoopback()) {
		return ip.String(), true
	}
	return "", false
}

func trimHostBrackets(s string) string {
	if strings.HasPrefix(s, "[") && strings.HasSuffix(s, "]") && !strings.Contains(s, "]:") {
		return s[1 : len(s)-1]
	}
	return s
}

// HostKeyCallback builds an sshcore.HostKeyCallbackFunc backed by this store and broker.
func (s *FileTrustStore) HostKeyCallback(target ConnectionTarget, broker PromptBroker, sessionID string, interactive bool) sshcore.HostKeyCallbackFunc {
	return func(ctx context.Context, info sshcore.HostKeyCheckInfo) error {
		var jumpHop *int
		var trustHost, scope string
		var trustPort int
		switch {
		case info.JumpHop != nil:
			v := *info.JumpHop
			jumpHop = &v
			trustHost, trustPort, scope = TrustNameForHop(target, v)
		case info.IsJump && len(target.JumpChain) > 0:
			v := 0
			jumpHop = &v
			trustHost, trustPort, scope = TrustNameForHop(target, 0)
		case !info.IsJump:
			trustHost, trustPort, scope = TrustName(target)
		}
		if trustHost == "" {
			trustHost, trustPort = strings.TrimSpace(info.Host), normalizePort(info.Port)
		}
		var hopHost, hopUser string
		hopPort := trustPort
		if jumpHop != nil && *jumpHop >= 0 && *jumpHop < len(target.JumpChain) {
			hc := target.JumpChain[*jumpHop]
			hopHost, hopUser, hopPort = hc.Host, hc.Username, normalizePort(hc.Port)
		} else {
			hopHost, hopUser = target.Host, target.Username
		}
		dHost := cmp.Or(strings.TrimSpace(info.Host), strings.TrimSpace(hopHost), trustHost)
		dPort := hopPort
		if info.Port > 0 && info.Port <= 65535 {
			dPort = info.Port
		}
		dHostPort := dHost
		if !isScopedHost(dHost) {
			dHostPort = net.JoinHostPort(trimHostBrackets(dHost), strconv.Itoa(dPort))
		}
		detail, err := s.CheckDetailed(trustHost, trustPort, info.Key)
		if err != nil {
			return err
		}
		switch detail.Result {
		case TrustKnown:
			return nil
		case TrustRevoked:
			return fmt.Errorf("%w: %w: %s", sshcore.ErrHostTrustRejected, ErrHostKeyRevoked, dHostPort)
		case TrustUnknown, TrustChanged:
			isChanged := detail.Result == TrustChanged
			algo, fp := info.Key.Type(), ssh.FingerprintSHA256(info.Key)
			if !interactive || broker == nil {
				sentinel := sshcore.ErrHostKeyUnknown
				if isChanged {
					sentinel = sshcore.ErrHostKeyChanged
				}
				return fmt.Errorf("%w: %s (%s %s)", sentinel, dHostPort, algo, fp)
			}
			p := Prompt{
				SessionID: sessionID, ServerID: cmp.Or(strings.TrimSpace(info.ServerID), strings.TrimSpace(target.ServerID)),
				JumpHop: jumpHop, Kind: sshcore.PromptHostKeyUnknown, Host: dHost, Port: dPort,
				Username:  cmp.Or(strings.TrimSpace(info.Username), strings.TrimSpace(hopUser)),
				Algorithm: algo, Fingerprint: fp, PublicKey: formatAuthorizedKey(info.Key),
				Title:      "验证服务器主机指纹",
				PromptText: fmt.Sprintf("The authenticity of host '%s' can't be established.\n%s key fingerprint is %s.\nAre you sure you want to continue connecting?", dHostPort, algo, fp),
				Echo:       false,
			}
			if isChanged {
				p.Kind, p.Title = sshcore.PromptHostKeyChanged, "警告：服务器主机密钥已变更"
				p.PromptText = fmt.Sprintf("WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED for '%s'!\nPresented %s key fingerprint: %s.\nAccept new host key?", dHostPort, algo, fp)
				p.PreviousAlgorithm, p.PreviousFingerprint = detail.PreviousAlgorithm, detail.PreviousFingerprint
			}
			ans, err := broker.Ask(ctx, p)
			if err != nil {
				return err
			}
			if !ans.Accepted {
				if ans.Reason == "cancelled" {
					return sshcore.ErrPromptCancelled
				}
				if isChanged {
					return fmt.Errorf("%w: %s", sshcore.ErrHostKeyChanged, dHostPort)
				}
				return fmt.Errorf("%w: %s", sshcore.ErrHostTrustRejected, dHostPort)
			}
			return s.accept(trustInitiatorFrom(ctx), trustHost, trustPort, info.Key, isChanged, scope)
		default:
			return fmt.Errorf("%w: unexpected trust result %q", sshcore.ErrHostTrustRejected, detail.Result)
		}
	}
}

func (s *FileTrustStore) HostKeyCallbackForRequest(req sshcore.ConnectionRequest, broker PromptBroker, sessionID string, interactive bool) sshcore.HostKeyCallbackFunc {
	return s.HostKeyCallback(targetFromRequest(req), broker, sessionID, interactive)
}
