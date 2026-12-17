package openssh

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"os"
	"path/filepath"
	"sync"
	"time"

	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// Master is one startup and, after authentication, its shared SSH transport.
// Each retry gets a fresh Master so the outcome of a failed process remains
// available to its own caller.
type Master struct {
	manager    *MasterManager
	key        string
	scope      context.Context
	stopScope  func() bool
	invalidate func() error
	path       string
	ready      chan struct{}
	stopWatch  func()
	trustNames map[trustEndpoint]struct{}
	serverIDs  map[string]struct{} // guarded by MasterManager.mu
	retiring   chan struct{}       // guarded by MasterManager.mu

	mu                sync.Mutex
	resolved          bool
	authenticated     bool
	verifyPassword    func() bool
	socket            os.FileInfo
	watchErr          error
	route             proto.RouteInfo
	transportDone     bool
	releaseDraining   func()
	authDoneCallbacks []func()

	forwardMu sync.Mutex
	forwards  map[forwardSpec]*Forward
}

// acquire lets one process start each master. Concurrent launches wait for
// authentication or the starter's release. Release after the process is
// reaped, or immediately if it fails to start.
func (m *MasterManager) acquire(ctx, scope context.Context, key, serverID string, trustNames map[trustEndpoint]struct{}) (*Master, func(), error) {
	for ctx.Err() == nil {
		if scope.Err() != nil {
			return nil, nil, sshcore.ErrScopeInvalidated
		}
		m.mu.Lock()
		master := m.masters[key]
		if master == nil {
			watch, err := watchControlDirectory(m.dir)
			if err != nil {
				m.mu.Unlock()
				return nil, nil, err
			}
			// A late socket from a failed startup must never be a candidate
			// for ControlMaster=auto, even for the same public declaration.
			var nonce [controlHashBytes / 2]byte
			rand.Read(nonce[:])
			master = &Master{
				manager: m, key: key, scope: scope,
				path:  filepath.Join(m.dir, hex.EncodeToString(nonce[:])),
				ready: make(chan struct{}), stopWatch: watch.stop,
				trustNames: trustNames,
				serverIDs:  map[string]struct{}{serverID: {}},
				forwards:   make(map[forwardSpec]*Forward),
			}
			m.masters[key] = master
			master.invalidate = sync.OnceValue(func() error {
				master.resolve(nil)
				master.manager.forget(master)
				return master.exitSocket()
			})
			master.stopScope = context.AfterFunc(scope, func() { _ = master.invalidate() })
			m.mu.Unlock()
			go master.watchSocket(watch)
			return master, master.release, nil
		}
		retiring := master.retiring
		m.mu.Unlock()
		if retiring != nil {
			select {
			case <-scope.Done():
				return nil, nil, sshcore.ErrScopeInvalidated
			case <-retiring:
				continue
			case <-ctx.Done():
				return nil, nil, ctx.Err()
			}
		}

		select {
		case <-ctx.Done():
			return nil, nil, ctx.Err()
		case <-scope.Done():
			return nil, nil, sshcore.ErrScopeInvalidated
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
		if current && scope.Err() == nil {
			return master, func() {}, nil
		}
	}
	return nil, nil, ctx.Err()
}

func (m *Master) reusable() bool {
	m.mu.Lock()
	socket, live := m.socket, m.authenticated && !m.transportDone
	m.mu.Unlock()
	if !live || m.scope.Err() != nil {
		return false
	}
	current := m.socketInfo()
	return current != nil && os.SameFile(socket, current)
}

func (m *MasterManager) forget(master *Master) {
	m.mu.Lock()
	if m.masters[master.key] == master && master.retiring == nil {
		delete(m.masters, master.key)
		master.stopScope()
	}
	m.mu.Unlock()
}

// PublishRoute records the transport before the dial helper begins bridging
// bytes. The returned function belongs to that transport and retires its
// master when the transport ends.
func (m *Master) PublishRoute(route proto.RouteInfo) func() {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.scope.Err() != nil || m.route.Kind != "" {
		return func() {}
	}
	m.route = route
	return m.transportClosed
}

// OpenSSH does not report individual mux stream EOFs. After -O cancel,
// ControlPersist keeps the transport alive until the last channel drains.
// One owner per master keeps retirement from killing those channels.
func (m *Master) HoldDrainingOwner(release func()) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.transportDone || m.releaseDraining != nil {
		return false
	}
	m.releaseDraining = release
	return true
}

func (m *Master) transportClosed() {
	m.mu.Lock()
	m.transportDone = true
	release := m.releaseDraining
	m.releaseDraining = nil
	retire := m.authenticated
	m.mu.Unlock()
	if retire {
		m.manager.forget(m)
	}
	if release != nil {
		release()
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
	if m.scope.Err() != nil {
		return m.route, false, sshcore.ErrScopeInvalidated
	}
	if m.watchErr != nil {
		return m.route, false, m.watchErr
	}
	return m.route, m.authenticated, ctx.Err()
}

// AuthDone returns a channel closed once authentication succeeds or fails.
func (m *Master) AuthDone() <-chan struct{} { return m.ready }

// OnAuthDone registers fn to run as soon as authentication succeeds or fails
// (or immediately if the master has already resolved). Callbacks run before
// AuthDone/Route waiters unblock.
func (m *Master) OnAuthDone(fn func()) {
	if fn == nil {
		return
	}
	m.mu.Lock()
	if m.resolved {
		m.mu.Unlock()
		fn()
		return
	}
	m.authDoneCallbacks = append(m.authDoneCallbacks, fn)
	m.mu.Unlock()
}

// Authenticated also recognizes a socket created just before the starter exits.
func (m *Master) Authenticated() bool { return m.authenticatedSocket() != nil }

func (m *Master) authenticatedSocket() os.FileInfo {
	if m.scope.Err() != nil {
		return nil
	}
	m.mu.Lock()
	verify := m.verifyPassword
	resolved, socket, routed := m.resolved, m.socket, m.route.Kind != ""
	m.mu.Unlock()
	if !resolved && routed {
		if current := m.socketInfo(); current != nil {
			// OpenSSH publishes the control socket after writing its
			// authentication diagnostic. Drain it before committing the master.
			if verify != nil && !verify() {
				m.failSocketWatch(sshcore.ErrAuthFailed)
				_ = m.exitSocket()
				return nil
			}
			return m.resolve(current)
		}
	}
	return socket
}

func (m *Master) release() {
	m.resolve(m.authenticatedSocket())
	// A process may have published a socket between cancellation and reap.
	if m.scope.Err() != nil {
		m.exitSocket()
	}
}

func (m *Master) resolve(socket os.FileInfo) os.FileInfo {
	var callbacks []func()
	var resolvedNow bool
	m.mu.Lock()
	if !m.resolved {
		if m.scope.Err() != nil || m.transportDone {
			socket = nil
		}
		m.verifyPassword = nil
		m.resolved, m.authenticated, m.socket = true, socket != nil, socket
		callbacks = m.authDoneCallbacks
		m.authDoneCallbacks = nil
		resolvedNow = true
		m.stopWatch()
	}
	socket = m.socket
	retire := !m.authenticated || m.transportDone
	m.mu.Unlock()
	if resolvedNow {
		for _, cb := range callbacks {
			cb()
		}
		close(m.ready)
	}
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
	m.verifyPassword = nil
	m.watchErr = err
	callbacks := m.authDoneCallbacks
	m.authDoneCallbacks = nil
	m.stopWatch()
	m.mu.Unlock()
	for _, cb := range callbacks {
		cb()
	}
	close(m.ready)
	m.manager.forget(m)
}

func (m *Master) socketInfo() os.FileInfo {
	info, err := os.Lstat(m.path)
	if err == nil && info.Mode()&os.ModeSocket != 0 {
		return info
	}
	return nil
}

func (m *Master) ControlSocket() string { return m.path }

func (m *Master) exitSocket() error {
	m.forwardMu.Lock()
	defer m.forwardMu.Unlock()
	current := m.socketInfo()
	m.mu.Lock()
	original := m.socket
	m.mu.Unlock()
	if current == nil || original != nil && !os.SameFile(original, current) {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_, err := m.manager.exitMaster(ctx, m.path)
	return err
}
