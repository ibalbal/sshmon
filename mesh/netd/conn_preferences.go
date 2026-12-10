package netd

import (
	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
)

func (d *Daemon) isBypassTUNEnabled() bool {
	if d.Service == nil {
		return false
	}
	prefs := d.Service.Preferences()
	return prefs.BypassTUNSupported && prefs.BypassTUN
}

// Serialize transport updates from login, logout, network changes and preferences.
// Always read the current snapshot before applying it to the sockets.
func (d *Daemon) refreshMeshBypass() bool {
	d.connBypassMu.Lock()
	defer d.connBypassMu.Unlock()
	d.stateMu.RLock()
	serverURL := d.session.ServerURL
	loggedIn := d.session.LoggedIn && serverURL != ""
	d.stateMu.RUnlock()
	if d.magicsock != nil {
		d.magicsock.SetBypassTUN(d.isBypassTUNEnabled() && serverURL != "" && !isLoopbackServerURL(serverURL))
	}
	return loggedIn
}

func (d *Daemon) watchConnPreferences() {
	var initialized, previous bool
	d.stopConnPrefs = d.Service.OnPreferencesChanged(func(prefs conn.Preferences) {
		enabled := prefs.BypassTUNSupported && prefs.BypassTUN
		if !initialized {
			initialized, previous = true, enabled
			d.refreshMeshBypass()
		} else if enabled != previous {
			previous = enabled
			d.applyConnBypassChange()
		}
	})
}

func (d *Daemon) applyConnBypassChange() {
	bypass.InvalidateCache()
	d.httpTransport.CloseIdleConnections()
	if !d.refreshMeshBypass() || d.ctx.Err() != nil {
		return
	}
	// Reconnect signal and relay sockets under the new preference without touching peer shells.
	d.stopSignalLoop()
	d.ensureSignalLoop()
	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		d.magicsock.ForceReconnectRelay()
		d.magicsock.sendUDPRelayRegister()
	}()
}

func (d *Daemon) notifySSHLifecycle(event conn.EnvEvent) {
	// An injected service receives process environment events through /v1/conn/environment.
	if d.Service != nil && d.cfg.ConnService == nil {
		d.Service.NotifyEnvironment(event)
	}
}
