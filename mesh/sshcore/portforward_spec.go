package sshcore

import (
	"errors"
	"fmt"
	"strings"
)

func isRemoteBoundRule(rule PortForwardRule) bool {
	return rule.Kind == ForwardKindRemote || rule.Kind == ForwardKindRemoteUnix
}

// NormalizeForwardRule validates a rule and applies the shared forwarding defaults.
func NormalizeForwardRule(rule PortForwardRule) (PortForwardRule, error) {
	r := rule
	r.ID = strings.TrimSpace(r.ID)
	r.Label = strings.TrimSpace(r.Label)
	r.Kind = strings.TrimSpace(r.Kind)
	r.BindHost = strings.TrimSpace(r.BindHost)
	r.TargetHost = strings.TrimSpace(r.TargetHost)
	r.BindSocketPath = strings.TrimSpace(r.BindSocketPath)
	r.TargetSocketPath = strings.TrimSpace(r.TargetSocketPath)

	if r.ID == "" {
		return r, errors.New("port forward rule id is required")
	}

	// Auto-promote local/remote rules when BindSocketPath is specified.
	if r.Kind == ForwardKindLocal && r.BindSocketPath != "" {
		r.Kind = ForwardKindLocalUnix
	}
	if r.Kind == ForwardKindRemote && r.BindSocketPath != "" {
		r.Kind = ForwardKindRemoteUnix
	}

	switch r.Kind {
	case ForwardKindLocal, ForwardKindRemote:
		if r.BindHost == "" {
			r.BindHost = "127.0.0.1"
		}
		if r.BindPort < 0 || r.BindPort > 65535 {
			return r, fmt.Errorf("invalid bindPort %d", r.BindPort)
		}
		if r.TargetSocketPath == "" {
			if r.TargetHost == "" {
				r.TargetHost = "127.0.0.1"
			}
			if r.TargetPort <= 0 || r.TargetPort > 65535 {
				return r, fmt.Errorf("invalid targetPort %d", r.TargetPort)
			}
		}

	case ForwardKindLocalUnix:
		if r.BindSocketPath == "" || strings.ContainsAny(r.BindSocketPath, "\x00\r\n") {
			return r, errors.New("localUnix rule requires a valid bindSocketPath")
		}
		if r.TargetSocketPath == "" {
			if r.TargetHost == "" {
				r.TargetHost = "127.0.0.1"
			}
			if r.TargetPort <= 0 || r.TargetPort > 65535 {
				return r, errors.New("localUnix rule requires targetSocketPath or targetHost:targetPort")
			}
		}

	case ForwardKindRemoteUnix:
		if r.BindSocketPath == "" || strings.ContainsAny(r.BindSocketPath, "\x00\r\n") {
			return r, errors.New("remoteUnix rule requires a valid bindSocketPath")
		}
		if r.TargetSocketPath == "" {
			if r.TargetHost == "" {
				r.TargetHost = "127.0.0.1"
			}
			if r.TargetPort <= 0 || r.TargetPort > 65535 {
				return r, errors.New("remoteUnix rule requires targetSocketPath or targetHost:targetPort")
			}
		}

	case ForwardKindDynamicSOCKS5:
		if r.BindHost == "" {
			r.BindHost = "127.0.0.1"
		}
		if r.BindPort < 0 || r.BindPort > 65535 {
			return r, fmt.Errorf("invalid bindPort %d", r.BindPort)
		}

	default:
		return r, fmt.Errorf("unsupported port forward kind %q", r.Kind)
	}
	return r, nil
}

// ForwardRulesEquivalent compares the listener and destination of normalized rules.
func ForwardRulesEquivalent(a, b PortForwardRule) bool {
	return a.ID == b.ID &&
		a.Kind == b.Kind &&
		a.BindHost == b.BindHost &&
		a.BindPort == b.BindPort &&
		a.TargetHost == b.TargetHost &&
		a.TargetPort == b.TargetPort &&
		a.BindSocketPath == b.BindSocketPath &&
		a.TargetSocketPath == b.TargetSocketPath
}
