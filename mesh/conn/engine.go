package conn

import (
	"context"
	"fmt"
	"strings"

	"sshmon/mesh/proto"
)

// EnginePreference is the requested policy, as distinct from a running Engine.
type EnginePreference string

const (
	EngineAuto          EnginePreference = "auto"
	EnginePreferSSHCore EnginePreference = "sshcore"
	EnginePreferOpenSSH EnginePreference = "openssh"
)

func (e EnginePreference) Valid() bool {
	return e == "" || e == EngineAuto || e == EnginePreferSSHCore || e == EnginePreferOpenSSH
}

func (e EnginePreference) automatic() bool { return e == "" || e == EngineAuto }

// Automatic reports an empty or "auto" engine preference.
func (e EnginePreference) Automatic() bool { return e.automatic() }

func (e *EnginePreference) UnmarshalJSON(data []byte) error {
	raw, err := unmarshalStrictString(data, "engine preference")
	if err != nil {
		return err
	}
	if v := EnginePreference(raw); !v.Valid() {
		return fmt.Errorf("invalid engine preference %q", raw)
	}
	*e = EnginePreference(raw)
	return nil
}

// EngineReason is a wire code explaining a selection or unavailable option.
type EngineReason string

const (
	EngineReasonProxyJump           EngineReason = "proxyJump"
	EngineReasonFIDO2               EngineReason = "fido2"
	EngineReasonGSSAPI              EngineReason = "gssapi"
	EngineReasonPKCS11              EngineReason = "pkcs11"
	EngineReasonProxyCommand        EngineReason = "proxyCommand"
	EngineReasonPlatformUnsupported EngineReason = "platformUnsupported"
	EngineReasonMeshPeer            EngineReason = "meshPeer"
)

func (r *EngineReason) UnmarshalJSON(data []byte) error {
	raw, err := unmarshalStrictString(data, "engine reason")
	if err != nil {
		return err
	}
	switch v := EngineReason(raw); v {
	case EngineReasonProxyJump, EngineReasonFIDO2, EngineReasonGSSAPI, EngineReasonPKCS11,
		EngineReasonProxyCommand, EngineReasonPlatformUnsupported, EngineReasonMeshPeer:
		*r = v
		return nil
	default:
		return fmt.Errorf("invalid engine reason %q", raw)
	}
}

type EngineOptionsRequest struct {
	Target ConnectionTarget `json:"target"`
}

type AutomaticEngine struct {
	Engine  Engine         `json:"engine,omitempty"`
	Reasons []EngineReason `json:"reasons"`
}

type EngineAvailability struct {
	Available bool           `json:"available"`
	Reasons   []EngineReason `json:"reasons"`
}

type EngineOptions struct {
	Auto    AutomaticEngine    `json:"auto"`
	SSHCore EngineAvailability `json:"sshcore"`
	OpenSSH EngineAvailability `json:"openssh"`
}

func assessEngines(caps PlatformCaps, required []EngineReason, proxyUnsupported bool) EngineOptions {
	options := EngineOptions{
		Auto:    AutomaticEngine{Engine: proto.EngineSSHCore, Reasons: []EngineReason{}},
		SSHCore: EngineAvailability{Available: true, Reasons: []EngineReason{}},
		OpenSSH: EngineAvailability{Available: caps.OpenSSH, Reasons: []EngineReason{}},
	}
	if !caps.OpenSSH {
		options.OpenSSH.Reasons = []EngineReason{EngineReasonPlatformUnsupported}
	}
	if proxyUnsupported {
		required = appendEngineReason(required, EngineReasonProxyCommand)
	}
	if len(required) > 0 {
		options.SSHCore.Available = false
		options.SSHCore.Reasons = required
		options.Auto = AutomaticEngine{Engine: proto.EngineOpenSSH, Reasons: required}
		if !caps.OpenSSH {
			options.Auto.Reasons = appendEngineReason(required, EngineReasonPlatformUnsupported)
		}
	}
	return options
}

func appendEngineReason(reasons []EngineReason, reason EngineReason) []EngineReason {
	return append(append([]EngineReason{}, reasons...), reason)
}

func nativeEngineOptions(engine Engine, reasons []EngineReason) EngineOptions {
	return EngineOptions{
		Auto:    AutomaticEngine{Engine: engine, Reasons: reasons},
		SSHCore: EngineAvailability{Reasons: reasons},
		OpenSSH: EngineAvailability{Reasons: reasons},
	}
}

func (options EngineOptions) selectEngine(preference EnginePreference) (AutomaticEngine, error) {
	switch preference {
	case EnginePreferSSHCore:
		if options.SSHCore.Available {
			return AutomaticEngine{Engine: proto.EngineSSHCore, Reasons: options.SSHCore.Reasons}, nil
		}
		reasons := options.SSHCore.Reasons
		return AutomaticEngine{}, APIError{Code: ErrCodeOpenSSHRequired, Stage: StageRoute,
			Message: "target requires system OpenSSH", engineReasons: &reasons}
	case EnginePreferOpenSSH:
		if !options.OpenSSH.Available {
			return AutomaticEngine{}, opensshUnsupported(options.OpenSSH.Reasons)
		}
		var reasons []EngineReason
		if options.Auto.Engine == proto.EngineOpenSSH {
			reasons = options.Auto.Reasons
		}
		return AutomaticEngine{Engine: proto.EngineOpenSSH, Reasons: reasons}, nil
	default:
		if options.Auto.Engine == proto.EngineOpenSSH && !options.OpenSSH.Available {
			return AutomaticEngine{}, opensshUnsupported(options.Auto.Reasons)
		}
		return options.Auto, nil
	}
}

func opensshUnsupported(reasons []EngineReason) APIError {
	return APIError{Code: ErrCodeOpenSSHUnsupported, Stage: StageRoute,
		Message: ErrOpenSSHUnsupported.Error(), engineReasons: &reasons}
}

// MeshPeerKeyDeploymentError reports that a native Mesh peer has no SSH account.
func MeshPeerKeyDeploymentError() APIError {
	return APIError{
		Code: ErrCodeInvalidRequest, Stage: StageRoute,
		Message: "native Mesh peers do not use SSH public keys", engineReasons: &[]EngineReason{EngineReasonMeshPeer},
	}
}

func detectOpenSSHFallback(ctx context.Context, t ConnectionTarget, sshCfg SSHConfigResult, mergedSSHConfigIdentities bool, jumpAliases []string, managed func(string) bool, fido2 *fido2Probe) []EngineReason {
	reasons := []EngineReason{}
	for _, alias := range jumpAliases {
		if managed == nil || !managed(alias) {
			reasons = append(reasons, EngineReasonProxyJump)
			break
		}
	}
	if fido2.requires(ctx, t, sshCfg, mergedSSHConfigIdentities) {
		reasons = append(reasons, EngineReasonFIDO2)
	}
	if sshCfg.GSSAPIAuthentication {
		reasons = append(reasons, EngineReasonGSSAPI)
	}
	if v := strings.TrimSpace(sshCfg.PKCS11Provider); v != "" && !strings.EqualFold(v, "none") {
		reasons = append(reasons, EngineReasonPKCS11)
	}
	return reasons
}

// EngineOptions evaluates configuration and platform capabilities before route
// discovery. The requested preference is validated but does not select an option.
func (p *RoutePlanner) EngineOptions(ctx context.Context, t ConnectionTarget) (EngineOptions, error) {
	if err := validatePlanInput(t, StreamKindPTY); err != nil {
		return EngineOptions{}, err
	}
	resolved, localReason, err := p.prepareTarget(t)
	if err != nil {
		return EngineOptions{}, err
	}
	if localReason != "" {
		return nativeEngineOptions("", []EngineReason{}), nil
	}
	if ctx == nil {
		ctx = context.Background()
	}
	lookup := p.cfg.SSHConfig
	if resolver, ok := lookup.(*OpenSSHConfigResolver); ok && resolved.SSHConfigAlias != "" && resolved.PeerService != proto.PeerServicePeer {
		offline, cleanup, err := resolver.offlineResolver(ctx)
		if err != nil {
			return EngineOptions{}, err
		}
		defer cleanup()
		lookup = offline
	}
	options, _, err := p.resolveEngines(ctx, &resolved, lookup, &fido2Probe{})
	return options, err
}

func (p *RoutePlanner) resolveEngines(ctx context.Context, target *ConnectionTarget, lookup SSHConfigResolver, fido2 *fido2Probe) (EngineOptions, []string, error) {
	if target.PeerService == proto.PeerServicePeer {
		return nativeEngineOptions(proto.EngineNetd, []EngineReason{EngineReasonMeshPeer}), nil, validateResolvedTarget(target)
	}
	cfg, mergedIdentities, err := resolveTarget(ctx, target, lookup)
	if err != nil {
		return EngineOptions{}, nil, err
	}
	aliases, err := p.resolveSSHProxy(ctx, target, cfg, lookup)
	if err != nil && err != ErrOpenSSHUnsupported {
		return EngineOptions{}, nil, err
	}
	required := detectOpenSSHFallback(ctx, *target, cfg, mergedIdentities, aliases, p.cfg.ManagedHosts, fido2)
	return assessEngines(p.cfg.Caps, required, err == ErrOpenSSHUnsupported), aliases, nil
}
