package netd

import "net/http"

func (d *Daemon) registerControlRoutes(router *http.ServeMux) {
	mux := http.NewServeMux()
	var routes http.Handler = mux
	if d.Service != nil {
		// The connection handler already runs this middleware in both hosts.
		router.Handle("/v1/conn", d.Service.Handler())
		router.Handle("/v1/conn/", d.Service.Handler())
		// Only mobile meshControl dispatches non-conn routes in-process.
		if !d.cfg.SandboxInProcess || d.cfg.ControlSocket != "" {
			routes = d.Service.ControlMiddleware(mux)
		}
	}
	router.Handle("/", routes)

	mux.HandleFunc("/v1/status", d.handleControlStatus)
	mux.HandleFunc("/v1/shutdown", d.handleControlShutdown)
	mux.HandleFunc("/v1/restart", d.handleControlRestart)
	mux.HandleFunc("/v1/auth/login", d.handleControlLogin)
	mux.HandleFunc("/v1/auth/register", d.handleControlRegister)
	mux.HandleFunc("/v1/auth/logout", d.handleControlLogout)
	mux.HandleFunc("/v1/self-policy", d.handleControlSelfPolicy)
	mux.HandleFunc("/v1/host-ssh/probe", d.handleControlHostSSHProbe)
	mux.HandleFunc("/v1/shares", d.handleControlCreateShare)
	mux.HandleFunc("/v1/shares/revoke", d.handleControlRevokeShare)
	mux.HandleFunc("/v1/grants/revoke", d.handleControlRevokeGrant)
	mux.HandleFunc("/v1/shares/redeem", d.handleControlRedeemShare)
	mux.HandleFunc("/v1/peers/ping", d.handleControlPingPeer)
	mux.HandleFunc("/v1/peers/upgrade", d.handleControlUpgradePeer)
	mux.HandleFunc("/v1/peers/refresh", d.handleControlRefreshPeers)
	mux.HandleFunc("/v1/peers/trust-key", d.handleControlTrustPeerKey)
	mux.HandleFunc("/v1/net-prefs", d.handleControlNetPrefs)
	mux.HandleFunc("/v1/network-changed", d.handleControlNetworkChanged)
	mux.HandleFunc("/v1/hibernate", d.handleControlHibernate)
	mux.HandleFunc("/v1/wake", d.handleControlWake)
	mux.HandleFunc("/v1/forwards", d.handleControlForwards)
	mux.HandleFunc("/v1/forwards/start", d.handleControlForwardStart)
	mux.HandleFunc("/v1/forwards/stop", d.handleControlForwardStop)
	mux.HandleFunc("/v1/nodes/approve", d.handleControlApproveNode)
	mux.HandleFunc("/v1/nodes/delete", d.handleControlDeleteNode)
	mux.HandleFunc("/v1/snapshots/report", d.handleControlSnapshotsReport)
	mux.HandleFunc("/v1/watch/token", d.handleControlWatchToken)

	// Canonical AirTTY Agent Protocol v1 broker & local PTY control endpoints
	d.registerAgentBrokerRoutes(mux)

	// M2/M3 local worktree, autopilot, and diff control endpoints
	d.registerWorkspaceControlRoutes(mux)

	// M4 cross-machine DAG orchestration, scoring, hot handoff, and read-only AIOps endpoints
	d.registerOrchestrationControlRoutes(mux)

	// M5 agent structured transports, transcript ring, and opt-in sandbox planner endpoints
	d.registerM5ControlRoutes(mux)
}
