package conn

import (
	"context"
	"fmt"
	"strings"

	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

func validatePlanInput(t Target, kind StreamKind) error {
	if !t.Engine.Valid() {
		return fmt.Errorf("%w: invalid engine preference %q", ErrInvalidTarget, t.Engine)
	}
	if t.PeerService == proto.PeerServicePeer && !t.Engine.automatic() {
		return APIError{Code: ErrCodeInvalidRequest, Stage: StageRoute,
			Message:       "native Mesh peers require automatic engine selection",
			engineReasons: &[]EngineReason{EngineReasonMeshPeer}}
	}
	if !kind.Valid() {
		return fmt.Errorf("%w: invalid stream kind %q", ErrInvalidTarget, kind)
	}
	if !t.BypassOverride.Valid() {
		return fmt.Errorf("%w: invalid bypassOverride %q", ErrInvalidTarget, t.BypassOverride)
	}
	if !t.PeerService.Valid() {
		return fmt.Errorf("%w: invalid peerService %q", ErrInvalidTarget, t.PeerService)
	}
	if t.Port < 0 || t.Port > 65535 {
		return fmt.Errorf("%w: invalid port %d", ErrInvalidTarget, t.Port)
	}
	return checkTargetControlChars(t)
}

func (p *RoutePlanner) prepareTarget(t Target) (Target, string, error) {
	resolved := clonePlannerTarget(t)
	var localReason string
	if resolved.Local {
		if resolved.Host != "" || resolved.PeerNodeID != "" || len(resolved.JumpChain) > 0 || resolved.PeerService != "" {
			return Target{}, "", fmt.Errorf("%w: local target must not set host, peerNodeId, peerService, or jumpChain", ErrInvalidTarget)
		}
		localReason = "local target"
	} else if resolved.PeerNodeID != "" && p.cfg.SelfNodeID != nil {
		if self := strings.TrimSpace(p.cfg.SelfNodeID()); self != "" && strings.EqualFold(resolved.PeerNodeID, self) {
			localReason = fmt.Sprintf("local node (%s)", resolved.PeerNodeID)
		}
	}
	if localReason != "" && !t.Engine.automatic() {
		return Target{}, "", fmt.Errorf("%w: local targets require automatic engine selection", ErrInvalidTarget)
	}
	return resolved, localReason, nil
}

// Resolve configuration only for an explicit alias (P1-00 §8 Q19).
func resolveTarget(ctx context.Context, resolved *Target, lookup SSHConfigResolver) (SSHConfigResult, bool, error) {
	var cfg SSHConfigResult
	var merged bool
	if resolved.SSHConfigAlias != "" && lookup != nil {
		var err error
		cfg, err = lookup.Resolve(ctx, resolved.SSHConfigAlias, resolved.Username)
		if err != nil {
			return cfg, false, fmt.Errorf("resolve ssh_config alias %q: %w", resolved.SSHConfigAlias, err)
		}
		explicitKeyConfig := len(resolved.IdentityFiles) > 0 ||
			strings.TrimSpace(resolved.PrivateKeyPath) != "" ||
			strings.TrimSpace(resolved.PrivateKeyPEM) != ""
		merged, err = mergeSSHConfig(resolved, cfg, explicitKeyConfig)
		if err != nil {
			return cfg, false, err
		}
	}
	return cfg, merged, validateResolvedTarget(resolved)
}

func mergeSSHConfig(resolved *Target, sshCfg SSHConfigResult, explicitKeyConfig bool) (bool, error) {
	mergeField := func(dst *string, raw, name string) error {
		if *dst != "" {
			return nil
		}
		if v := strings.TrimSpace(raw); v != "" {
			if strings.ContainsAny(v, "\r\n\x00") {
				return fmt.Errorf("%w: resolved %s contains control characters", ErrInvalidTarget, name)
			}
			*dst = v
		}
		return nil
	}
	if err := mergeField(&resolved.Host, sshCfg.Hostname, "hostname"); err != nil {
		return false, err
	}
	if resolved.Port == 0 && sshCfg.Port > 0 && sshCfg.Port <= 65535 {
		resolved.Port = sshCfg.Port
	}
	if err := mergeField(&resolved.Username, sshCfg.User, "user"); err != nil {
		return false, err
	}
	mergedIdentities := false
	if !explicitKeyConfig && len(sshCfg.IdentityFiles) > 0 {
		resolved.IdentityFiles = append([]string(nil), sshCfg.IdentityFiles...)
		mergedIdentities = true
	}
	if strings.TrimSpace(resolved.IdentityAgent) == "" {
		resolved.IdentityAgent = strings.TrimSpace(sshCfg.IdentityAgent)
	}
	return mergedIdentities, nil
}

func validateResolvedTarget(resolved *Target) error {
	peerID, host, svc := resolved.PeerNodeID, resolved.Host, resolved.PeerService
	if peerID == "" && svc != "" {
		return fmt.Errorf("%w: peerService %q requires peerNodeId", ErrInvalidTarget, svc)
	}
	if peerID == "" && host == "" {
		return fmt.Errorf("%w: host or peerNodeId is required", ErrInvalidTarget)
	}
	if peerID != "" && svc == "" {
		if host == "" {
			return fmt.Errorf("%w: peerService is required when peerNodeId is set without host", ErrInvalidTarget)
		}
		svc = proto.PeerServiceSubnet
		resolved.PeerService = svc
	}
	if svc == proto.PeerServiceSubnet && host == "" && len(resolved.JumpChain) == 0 {
		return fmt.Errorf("%w: subnet peerService requires host or jumpChain", ErrInvalidTarget)
	}
	if svc == proto.PeerServicePeer && len(resolved.JumpChain) > 0 {
		return fmt.Errorf("%w: peer service cannot be used with jumpChain", ErrInvalidTarget)
	}
	if resolved.Port == 0 && svc != proto.PeerServicePeer {
		resolved.Port = 22
	}
	if resolved.Username == "" && resolved.SSHConfigAlias == "" && svc != proto.PeerServicePeer {
		return fmt.Errorf("%w: username is required unless sshConfigAlias is set", ErrInvalidTarget)
	}
	if strings.HasPrefix(resolved.Host, "-") || strings.HasPrefix(resolved.Username, "-") {
		return fmt.Errorf("%w: host and username must not start with '-'", ErrInvalidTarget)
	}
	if peerID != "" && (strings.HasPrefix(peerID, "-") || strings.ContainsAny(peerID, " \t")) {
		return fmt.Errorf("%w: invalid peerNodeId %q", ErrInvalidTarget, peerID)
	}
	return validateJumpChainForPlan(resolved.JumpChain, peerID, svc)
}

func checkTargetControlChars(t Target) error {
	for _, f := range [4][2]string{{"host", t.Host}, {"username", t.Username}, {"peerNodeId", t.PeerNodeID}, {"sshConfigAlias", t.SSHConfigAlias}} {
		if strings.ContainsAny(f[1], "\r\n\x00") {
			return fmt.Errorf("%w: %s contains control characters", ErrInvalidTarget, f[0])
		}
	}
	for i, hop := range t.JumpChain {
		if strings.ContainsAny(hop.Host, "\r\n\x00") || strings.ContainsAny(hop.Username, "\r\n\x00") {
			return fmt.Errorf("%w: jump hop %d contains control characters", ErrInvalidTarget, i+1)
		}
	}
	return nil
}

func clonePlannerTarget(t Target) Target {
	out := t
	out.DialCommand = ""
	out.ServerID = strings.TrimSpace(t.ServerID)
	out.Host = strings.TrimSpace(t.Host)
	out.Username = strings.TrimSpace(t.Username)
	out.PeerNodeID = strings.TrimSpace(t.PeerNodeID)
	out.SSHConfigAlias = strings.TrimSpace(t.SSHConfigAlias)
	out.BypassOverride = t.BypassOverride.Effective()
	if t.IdentityFiles != nil {
		out.IdentityFiles = append([]string(nil), t.IdentityFiles...)
	}
	if t.ExternalKeys != nil {
		out.ExternalKeys = append([]sshcore.ExternalKeySpec(nil), t.ExternalKeys...)
	}
	if t.JumpChain != nil {
		out.JumpChain = make([]sshcore.JumpConfig, len(t.JumpChain))
		for i, hop := range t.JumpChain {
			hop.Host = strings.TrimSpace(hop.Host)
			hop.Username = strings.TrimSpace(hop.Username)
			if hop.IdentityFiles != nil {
				hop.IdentityFiles = append([]string(nil), hop.IdentityFiles...)
			}
			if hop.ExternalKeys != nil {
				hop.ExternalKeys = append([]sshcore.ExternalKeySpec(nil), hop.ExternalKeys...)
			}
			out.JumpChain[i] = hop
		}
	}
	return out
}

func validateJumpChainForPlan(chain []sshcore.JumpConfig, peerID string, svc PeerService) error {
	if len(chain) > sshcore.MaxJumpChainHops {
		return fmt.Errorf("%w: jump chain exceeds %d hops", ErrInvalidTarget, sshcore.MaxJumpChainHops)
	}
	for i, hop := range chain {
		if hop.Port < 0 || hop.Port > 65535 {
			return fmt.Errorf("%w: jump hop %d has invalid port %d", ErrInvalidTarget, i+1, hop.Port)
		}
		allowEmptyHost := i == 0 && peerID != "" && svc == proto.PeerServiceHostSSH
		if (!allowEmptyHost && hop.Host == "") || strings.HasPrefix(hop.Host, "-") {
			return fmt.Errorf("%w: jump hop %d has invalid host", ErrInvalidTarget, i+1)
		}
		if hop.Username == "" || strings.HasPrefix(hop.Username, "-") {
			return fmt.Errorf("%w: jump hop %d has invalid username", ErrInvalidTarget, i+1)
		}
	}
	return nil
}
