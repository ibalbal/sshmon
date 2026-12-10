package openssh

import (
	"context"
	"os"
	"sync"
	"time"

	"sshmon/mesh/proto"
)

// Master is one startup and, after authentication, its shared SSH transport.
// Each retry gets a fresh Master so the outcome of a failed process remains
// available to its own caller.
type Master struct {
	manager   *MasterManager
	path      string
	ready     chan struct{}
	serverIDs map[string]struct{} // guarded by MasterManager.mu

	mu            sync.Mutex
	resolved      bool
	authenticated bool
	route         proto.RouteInfo
	transportDone bool
}

// Acquire lets one process start each master. Concurrent launches wait for
// authentication or the starter's release. Release after the process is
// reaped, or immediately if it fails to start.
func (m *MasterManager) Acquire(ctx context.Context, key, serverID string) (*Master, func(), error) {
	for ctx.Err() == nil {
		m.mu.Lock()
		master := m.masters[key]
		if master == nil {
			master = &Master{
				manager: m, path: key, ready: make(chan struct{}),
				serverIDs: map[string]struct{}{serverID: {}},
			}
			m.masters[key] = master
			m.mu.Unlock()
			go master.watchSocket()
			return master, master.release, nil
		}
		m.mu.Unlock()

		select {
		case <-ctx.Done():
			return nil, nil, ctx.Err()
		case <-master.ready:
		}
		if err := ctx.Err(); err != nil {
			return nil, nil, err
		}
		if !master.reusable() {
			m.forget(master)
			continue
		}
		m.mu.Lock()
		current := m.masters[key] == master
		if current {
			master.serverIDs[serverID] = struct{}{}
		}
		m.mu.Unlock()
		if current {
			return master, func() {}, nil
		}
	}
	return nil, nil, ctx.Err()
}

func (m *Master) reusable() bool {
	m.mu.Lock()
	live := m.authenticated && !m.transportDone
	m.mu.Unlock()
	return live && m.socketExists()
}

func (m *MasterManager) forget(master *Master) {
	m.mu.Lock()
	if m.masters[master.path] == master {
		delete(m.masters, master.path)
	}
	m.mu.Unlock()
}

// PublishRoute records the transport before the dial helper begins bridging
// bytes. The returned function belongs to that transport and retires its
// master when the transport ends.
func (m *Master) PublishRoute(route proto.RouteInfo) func() {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.route.Kind != "" {
		return func() {}
	}
	m.route = route
	return m.transportClosed
}

func (m *Master) transportClosed() {
	m.mu.Lock()
	m.transportDone = true
	retire := m.authenticated
	m.mu.Unlock()
	if retire {
		m.manager.forget(m)
	}
}

// Route waits for authentication or local process exit and returns the actual
// dial route, if a helper reached the transport.
func (m *Master) Route(ctx context.Context, done <-chan struct{}) (proto.RouteInfo, bool, error) {
	select {
	case <-ctx.Done():
		return proto.RouteInfo{}, false, ctx.Err()
	case <-done:
		m.Authenticated()
	case <-m.ready:
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.route, m.authenticated, ctx.Err()
}

// Authenticated also recognizes a socket created just before the starter
// exited, without waiting for the polling interval.
func (m *Master) Authenticated() bool {
	m.mu.Lock()
	resolved, authenticated, routed := m.resolved, m.authenticated, m.route.Kind != ""
	m.mu.Unlock()
	if !resolved && routed && m.socketExists() {
		return m.resolve(true)
	}
	return authenticated
}

func (m *Master) release() {
	m.resolve(m.Authenticated())
}

func (m *Master) resolve(authenticated bool) bool {
	m.mu.Lock()
	if !m.resolved {
		m.resolved, m.authenticated = true, authenticated
		close(m.ready)
	}
	authenticated = m.authenticated
	retire := !authenticated || m.transportDone
	m.mu.Unlock()
	if retire {
		m.manager.forget(m)
	}
	return authenticated
}

func (m *Master) watchSocket() {
	// The ProxyCommand sees transport bytes before SSH authentication and
	// OpenSSH gives its parent no mux-ready notification. The socket appears
	// only after authentication, so sample it until ready or process exit.
	ticker := time.NewTicker(20 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-m.ready:
			return
		case <-ticker.C:
			m.Authenticated()
		}
	}
}

func (m *Master) socketExists() bool {
	info, err := os.Lstat(m.path)
	return err == nil && info.Mode()&os.ModeSocket != 0
}
