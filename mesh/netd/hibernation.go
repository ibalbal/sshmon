package netd

import (
	"context"
	"errors"
	"net/http"
	"time"

	"sshmon/mesh/proto"
)

// IsHibernated reports whether the daemon is currently parked in zero-idle-wake hibernation.
func (d *Daemon) IsHibernated() bool {
	if d == nil {
		return false
	}
	return d.hibernated.Load()
}

// SetLazyRelayDial configures MagicSock to dial WSS /relay strictly on-demand when SMUR UDP is
// unavailable and an outbound packet actually targets RelayAddr.
func (d *Daemon) SetLazyRelayDial(lazy bool) {
	if d != nil && d.magicsock != nil {
		d.magicsock.SetLazyRelayDial(lazy)
	}
}

// IsWSSRelayConnected reports whether a fallback /relay WebSocket connection is currently open.
func (d *Daemon) IsWSSRelayConnected() bool {
	if d == nil || d.magicsock == nil {
		return false
	}
	return d.magicsock.IsWSSRelayConnected()
}

// Hibernate suspends background /ws/signal, WSS /relay, SMUR registration, LAN multicast, UPnP port-mapping,
// and idle QUIC keepalives while keeping persisted credentials, TOFU peer keys, and remote 12h PTY sessions intact.
func (d *Daemon) Hibernate() proto.DaemonStatus {
	changed := !d.hibernated.Swap(true)
	d.stopSignalLoop()

	if d.lanDiscoverer != nil {
		d.lanDiscoverer.SetPaused(true)
	}
	if d.portMapper != nil {
		d.portMapper.SetEnabled(false)
	}
	if d.magicsock != nil {
		d.magicsock.DisconnectRelay()
	}

	d.connMu.Lock()
	closingConns := d.activeConns
	d.activeConns = make(map[string]*peerConnEntry)
	d.connMu.Unlock()
	for _, entry := range closingConns {
		entry.closeGracefully()
	}

	if changed || len(closingConns) != 0 {
		d.publishDaemonStatusChange()
	}
	return d.BuildStatus()
}

// WakeOnDemand exits hibernation and restores signaling, relay configuration, and LAN discovery on demand.
func (d *Daemon) WakeOnDemand(ctx context.Context) proto.DaemonStatus {
	if ctx == nil {
		ctx = d.ctx
	}
	wasHibernated := d.hibernated.Swap(false)
	if !wasHibernated {
		return d.BuildStatus()
	}
	d.stateMu.RLock()
	loggedIn := d.session.LoggedIn && d.session.ServerURL != "" && d.session.AccessToken != ""
	serverURL := d.session.ServerURL
	token := d.session.AccessToken
	selfID := d.identity.NodeID
	prefs := d.netPrefs
	d.stateMu.RUnlock()

	if d.lanDiscoverer != nil {
		d.lanDiscoverer.SetPaused(false)
	}
	if d.portMapper != nil && prefs.EnablePortMap && !isLoopbackServerURL(serverURL) {
		d.portMapper.SetEnabled(true)
	}
	if loggedIn {
		if d.magicsock != nil {
			d.magicsock.ConfigureRelay(serverURL, token, selfID)
		}
		d.ensureSignalLoop()
		go func() {
			wCtx, cancel := context.WithTimeout(d.ctx, 4*time.Second)
			defer cancel()
			d.refreshNATProbeAndBroadcast(wCtx)
		}()
	}
	d.publishDaemonStatusChange()
	return d.BuildStatus()
}

func (d *Daemon) handleControlHibernate(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	st := d.Hibernate()
	writeControlJSON(w, http.StatusOK, map[string]any{
		"ok":         true,
		"hibernated": true,
		"status":     d.withActivePTYCount(st),
	})
}

func (d *Daemon) handleControlWake(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	st := d.WakeOnDemand(r.Context())
	writeControlJSON(w, http.StatusOK, map[string]any{
		"ok":         true,
		"hibernated": false,
		"status":     d.withActivePTYCount(st),
	})
}
