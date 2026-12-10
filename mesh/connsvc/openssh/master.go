package openssh

import (
	"context"
	"os"
	"sync"

	"sshmon/mesh/proto"
)

// Master is one startup and, after authentication, its shared SSH transport.
// Each retry gets a fresh Master so the outcome of a failed process remains
// available to its own caller.
type Master struct {
	manager    *MasterManager
	path       string
	ready      chan struct{}
	stopWatch  func()
	trustNames map[trustEndpoint]struct{}
	serverIDs  map[string]struct{} // guarded by MasterManager.mu
	retiring   chan struct{}       // guarded by MasterManager.mu

	mu            sync.Mutex
	resolved      bool
	authenticated bool
	socket        os.FileInfo
	watchErr      error
	route         proto.RouteInfo
	transportDone bool

	forwardMu sync.Mutex
	forwards  map[forwardSpec]*Forward
}

// acquire lets one process start each master. Concurrent launches wait for
// authentication or the starter's release. Release after the process is
// reaped, or immediately if it fails to start.
func (m *MasterManager) acquire(ctx context.Context, key, serverID string, trustNames map[trustEndpoint]struct{}) (*Master, func(), error) {
	for ctx.Err() == nil {
		m.mu.Lock()
		master := m.masters[key]
		if master == nil {
			watch, err := watchControlDirectory(m.dir)
			if err != nil {
				m.mu.Unlock()
				return nil, nil, err
			}
			master = &Master{
				manager: m, path: key, ready: make(chan struct{}), stopWatch: watch.stop,
				trustNames: trustNames,
				serverIDs:  map[string]struct{}{serverID: {}},
				forwards:   make(map[forwardSpec]*Forward),
			}
			m.masters[key] = master
			m.mu.Unlock()
			go master.watchSocket(watch)
			return master, master.release, nil
		}
		retiring := master.retiring
		m.mu.Unlock()
		if retiring != nil {
			select {
			case <-retiring:
				continue
			case <-ctx.Done():
				return nil, nil, ctx.Err()
			}
		}

		select {
		case <-ctx.Done():
			return nil, nil, ctx.Err()
		case <-master.ready:
		}
		if err := ctx.Err(); err != nil {
			return nil, nil, err
		}
		master.mu.Lock()
		watchErr := master.watchErr
		master.mu.Unlock()
		if watchErr != nil {
			return nil, nil, watchErr
		}
		if !master.reusable() {
			m.forget(master)
			continue
		}
		m.mu.Lock()
		current := m.masters[key] == master && master.retiring == nil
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
	socket, live := m.socket, m.authenticated && !m.transportDone
	m.mu.Unlock()
	if !live {
		return false
	}
	current := m.socketInfo()
	return current != nil && os.SameFile(socket, current)
}

func (m *MasterManager) forget(master *Master) {
	m.mu.Lock()
	if m.masters[master.path] == master && master.retiring == nil {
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
		m.authenticatedSocket()
	case <-m.ready:
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.watchErr != nil {
		return m.route, false, m.watchErr
	}
	return m.route, m.authenticated, ctx.Err()
}

// Authenticated also recognizes a socket created just before the starter exits.
func (m *Master) Authenticated() bool { return m.authenticatedSocket() != nil }

func (m *Master) authenticatedSocket() os.FileInfo {
	m.mu.Lock()
	resolved, socket, routed := m.resolved, m.socket, m.route.Kind != ""
	m.mu.Unlock()
	if !resolved && routed {
		if current := m.socketInfo(); current != nil {
			return m.resolve(current)
		}
	}
	return socket
}

func (m *Master) release() {
	m.resolve(m.authenticatedSocket())
}

func (m *Master) resolve(socket os.FileInfo) os.FileInfo {
	m.mu.Lock()
	if !m.resolved {
		m.resolved, m.authenticated, m.socket = true, socket != nil, socket
		close(m.ready)
		m.stopWatch()
	}
	socket = m.socket
	retire := !m.authenticated || m.transportDone
	m.mu.Unlock()
	if retire {
		m.manager.forget(m)
	}
	return socket
}

func (m *Master) watchSocket(watch controlDirectoryWatch) {
	// OpenSSH links the final socket into this directory after authentication.
	// The watch is installed before launching SSH so that link cannot be missed.
	defer watch.close()
	for !m.Authenticated() {
		if err := watch.wait(); err != nil {
			m.failSocketWatch(err)
			return
		}
		select {
		case <-m.ready:
			return
		default:
		}
	}
}

type controlDirectoryWatch interface {
	wait() error
	stop()
	close()
}

func (m *Master) failSocketWatch(err error) {
	m.mu.Lock()
	if m.resolved {
		m.mu.Unlock()
		return
	}
	m.resolved = true
	m.watchErr = err
	close(m.ready)
	m.stopWatch()
	m.mu.Unlock()
	m.manager.forget(m)
}

func (m *Master) socketInfo() os.FileInfo {
	info, err := os.Lstat(m.path)
	if err == nil && info.Mode()&os.ModeSocket != 0 {
		return info
	}
	return nil
}
