package conn

import (
	"context"
	"fmt"
	"net"
	"net/url"
	"strconv"
	"strings"

	"sshmon/mesh/sshcore"
)

func (p *RoutePlanner) resolveProxyJump(ctx context.Context, target *Target, directive string, lookup SSHConfigResolver) ([]string, error) {
	var chain []Target
	for directive != "" {
		tokens := strings.Split(directive, ",")
		if len(chain)+len(tokens) > sshcore.MaxJumpChainHops {
			return nil, fmt.Errorf("%w: ProxyJump exceeds %d hops", ErrInvalidTarget, sshcore.MaxJumpChainHops)
		}
		outer := make([]Target, len(tokens), len(tokens)+len(chain))
		var firstCfg SSHConfigResult
		for i, token := range tokens {
			hop, cfg, err := p.resolveProxyJumpHop(ctx, strings.TrimSpace(token), target.Username, lookup)
			if err != nil {
				return nil, fmt.Errorf("ProxyJump hop %d: %w", i+1, err)
			}
			if i == 0 {
				firstCfg = cfg
				if hop.SSHConfigAlias == target.SSHConfigAlias && hop.Host == target.Host && hop.Port == target.Port {
					return nil, fmt.Errorf("%w: ProxyJump points to the destination", ErrInvalidTarget)
				}
				for _, inner := range chain {
					if hop.SSHConfigAlias == inner.SSHConfigAlias && hop.Host == inner.Host && hop.Port == inner.Port {
						return nil, fmt.Errorf("%w: ProxyJump configuration contains a loop", ErrInvalidTarget)
					}
				}
			}
			outer[i] = hop
		}
		chain = append(outer, chain...)
		// OpenSSH's implicit -J argument overrides config on each hop except
		// the outermost one. Only that alias can add another proxy transport.
		directive = effectiveProxy(firstCfg.ProxyJump)
		if proxy := effectiveProxy(firstCfg.ProxyCommand); proxy != "" {
			if !p.cfg.Caps.OpenSSH {
				return proxyJumpAliases(chain), ErrOpenSSHUnsupported
			}
			var err error
			target.DialCommand, err = expandProxyCommand(proxy, chain[0])
			if err != nil {
				return nil, err
			}
			break
		}
	}
	for _, hop := range chain {
		target.JumpChain = append(target.JumpChain, sshcore.JumpConfig{
			Host: hop.Host, Port: hop.Port, Username: hop.Username,
			IdentityFiles: hop.IdentityFiles, IdentityAgent: hop.IdentityAgent,
		})
	}
	return proxyJumpAliases(chain), validateResolvedTarget(target)
}

func proxyJumpAliases(chain []Target) []string {
	aliases := make([]string, len(chain))
	for i, hop := range chain {
		aliases[i] = hop.SSHConfigAlias
	}
	return aliases
}

func (p *RoutePlanner) resolveProxyJumpHop(ctx context.Context, raw, defaultUser string, lookup SSHConfigResolver) (Target, SSHConfigResult, error) {
	alias, user, port, err := parseProxyJumpHop(raw)
	if err != nil {
		return Target{}, SSHConfigResult{}, err
	}
	hop := Target{SSHConfigAlias: alias, Username: user, Port: port}
	cfg, err := lookup.Resolve(ctx, alias, user)
	if err != nil {
		return hop, cfg, err
	}
	if _, err := mergeSSHConfig(&hop, cfg, false); err != nil {
		return hop, cfg, err
	}
	if hop.Host == "" {
		hop.Host = alias
	}
	if hop.Username == "" {
		hop.Username = defaultUser
	}
	hop.Host = stripIPv6Brackets(hop.Host)
	hop.Port = normalizePort(hop.Port)
	return hop, cfg, nil
}

func parseProxyJumpHop(raw string) (alias, user string, port int, err error) {
	invalid := fmt.Errorf("%w: invalid ProxyJump destination", ErrInvalidTarget)
	var portText string
	if len(raw) >= 6 && strings.EqualFold(raw[:6], "ssh://") {
		uri, err := url.Parse(raw)
		if err != nil || (uri.Path != "" && uri.Path != "/") || uri.RawQuery != "" || uri.Fragment != "" {
			return "", "", 0, invalid
		}
		if uri.User != nil {
			if _, hasSecret := uri.User.Password(); hasSecret {
				return "", "", 0, invalid
			}
			user = uri.User.Username()
		}
		alias, portText = uri.Hostname(), uri.Port()
	} else {
		host := raw
		if at := strings.LastIndexByte(host, '@'); at >= 0 {
			user, host = host[:at], host[at+1:]
		}
		if h, p, splitErr := net.SplitHostPort(host); splitErr == nil {
			alias, portText = h, p
		} else {
			alias = stripIPv6Brackets(host)
			if strings.Contains(alias, ":") && net.ParseIP(strings.SplitN(alias, "%", 2)[0]) == nil {
				return "", "", 0, invalid
			}
		}
	}
	if portText != "" {
		port, err = strconv.Atoi(portText)
		if err != nil || port < 1 || port > 65535 {
			return "", "", 0, invalid
		}
	}
	if alias == "" || !safeProxyToken(alias) || !safeProxyToken(user) {
		return "", "", 0, invalid
	}
	return alias, user, port, nil
}
