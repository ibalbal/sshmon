package netd

import (
	"context"
	"log"
	"net"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
)

// daemonEgressPolicy is netd's read-only view over the single centralized HARD-P0-5
// EgressPolicy owned by connsvc.Service, enriched only with the single-owner
// EnablePublicSTUN flag from net_prefs.json. Loopback exemptions are evaluated per
// actual dial destination inside bypass.Dial / ResolveUDPAddrWithDecision / ProbeNAT
// rather than from stale session.ServerURL state.
type daemonEgressPolicy struct {
	d *Daemon
}

var _ bypass.EgressPolicy = daemonEgressPolicy{}

func (p daemonEgressPolicy) ResolveDialPolicy(purpose bypass.EgressPurpose, canonicalHostKey string) bypass.DialEgressDecision {
	var decision bypass.DialEgressDecision
	if p.d != nil && p.d.Service != nil {
		decision = p.d.Service.EgressPolicy().ResolveDialPolicy(purpose, canonicalHostKey)
	} else {
		decision = bypass.DialEgressDecision{
			Mode:                 bypass.EgressDirectOS,
			AllowCoordinatorSTUN: true,
		}
	}
	if purpose == bypass.EgressDirectSSH {
		return decision
	}

	decision.CanonicalHostKey = ""
	if p.d == nil {
		return decision
	}

	switch purpose {
	case bypass.EgressSTUN:
		p.d.stateMu.RLock()
		decision.AllowPublicSTUN = p.d.netPrefs.EnablePublicSTUN
		p.d.stateMu.RUnlock()
	case bypass.EgressMeshPeer, bypass.EgressCoordination, bypass.EgressRelayUDP, bypass.EgressRelayWSS, bypass.EgressDNS:
		decision.AllowPublicSTUN = false
	default:
		decision.Mode = bypass.EgressDirectOS
		decision.AllowPublicDNSFallback = false
		decision.AllowPublicSTUN = false
	}
	return decision
}

// EgressPolicy returns the single read-only EgressPolicy consumed by netd and MagicSock.
func (d *Daemon) EgressPolicy() bypass.EgressPolicy {
	return daemonEgressPolicy{d: d}
}

func (d *Daemon) isBypassTUNEnabled() bool {
	return d.EgressPolicy().ResolveDialPolicy(bypass.EgressCoordination, "").Mode != bypass.EgressDirectOS
}

func (d *Daemon) dialCoordinationContext(ctx context.Context, network, addr string) (net.Conn, error) {
	decision := d.EgressPolicy().ResolveDialPolicy(bypass.EgressCoordination, "")
	c, _, err := bypass.Dial(ctx, network, addr, bypass.DialOptions{
		Bypass:   decision.Mode != bypass.EgressDirectOS,
		Purpose:  bypass.EgressCoordination,
		Decision: decision,
	})
	return c, err
}

// Serialize transport updates from login, logout, network changes and preferences.
// Reads exclusively through MagicSock's single EgressPolicy binding.
func (d *Daemon) refreshMeshBypass() bool {
	d.connBypassMu.Lock()
	defer d.connBypassMu.Unlock()
	d.stateMu.RLock()
	serverURL := d.session.ServerURL
	loggedIn := d.session.LoggedIn && serverURL != ""
	d.stateMu.RUnlock()
	if d.magicsock != nil {
		d.magicsock.RefreshBypassTUNBinding()
	}
	return loggedIn
}

func (d *Daemon) applyMeshEgressPolicyChangeLocked() bool {
	d.connBypassMu.Lock()
	defer d.connBypassMu.Unlock()
	d.stateMu.RLock()
	serverURL := d.session.ServerURL
	loggedIn := d.session.LoggedIn && serverURL != ""
	d.stateMu.RUnlock()
	if d.magicsock != nil {
		d.magicsock.OnEgressPolicyChanged()
	}
	return loggedIn
}

type meshEgressPrefsSnapshot struct {
	meshBypass             bool
	strictEgress           bool
	allowPublicDNSFallback bool
}

func meshEgressPrefsFrom(prefs conn.Preferences) meshEgressPrefsSnapshot {
	// Do NOT mask MeshBypassTUN by BypassTUNSupported: when StrictEgress is enabled on
	// an unsupported platform (e.g. iOS), MagicSock must still receive the transition
	// and enter strict fail-closed blocked state.
	return meshEgressPrefsSnapshot{
		meshBypass:             prefs.MeshBypassTUN,
		strictEgress:           prefs.StrictEgress,
		allowPublicDNSFallback: prefs.AllowPublicDNSFallback,
	}
}

func (d *Daemon) watchConnPreferences() {
	var initialized bool
	var previous meshEgressPrefsSnapshot
	d.stopConnPrefs = d.Service.OnPreferencesChanged(func(prefs conn.Preferences) {
		current := meshEgressPrefsFrom(prefs)
		if !initialized {
			initialized, previous = true, current
			d.refreshMeshBypass()
		} else if current != previous {
			previous = current
			d.applyConnBypassChange()
		}
	})
}

func (d *Daemon) applyConnBypassChange() {
	bypass.InvalidateCache()
	if d.coordTransport != nil {
		d.coordTransport.RotatePolicyGeneration()
	}
	loggedIn := d.applyMeshEgressPolicyChangeLocked()
	if !loggedIn || d.ctx.Err() != nil {
		return
	}
	// Reconnect signal and re-register UDP relay under the new policy generation.
	d.stopSignalLoop()
	d.ensureSignalLoop()
	d.startWorker(func() {
		if d.magicsock != nil {
			d.magicsock.sendUDPRelayRegister()
		}
	})
}

// RefreshMeshNetwork schedules address discovery and peer re-punching for a host event.
func (d *Daemon) RefreshMeshNetwork() {
	d.startWorker(func() { d.HandleNetworkChanged(d.ctx) })
}

func (d *Daemon) probeNATForDaemon(ctx context.Context, s1, s2 string, opts NATProbeOptions) (proto.NATType, []proto.CandidateEndpoint, []string) {
	probeCtx, cancel := context.WithTimeout(ctx, 2500*time.Millisecond)
	nat, cands, subnets, strictErr := d.magicsock.ProbeNATStrict(probeCtx, s1, s2, opts)
	cancel()
	if strictErr != nil {
		log.Printf("netd: NAT STUN probe refused by strict egress policy: %v", strictErr)
	}
	return nat, cands, subnets
}

// LastSTUNEgressError exposes the latest strict-egress STUN refusal observed by the daemon's
// NAT prober so callers can distinguish strict policy denials from ordinary NAT timeouts.
func (d *Daemon) LastSTUNEgressError() error {
	if d == nil || d.magicsock == nil {
		return nil
	}
	return d.magicsock.LastSTUNEgressError()
}
