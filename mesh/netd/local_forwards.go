package netd

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

type managedLocalForward struct {
	id         string
	peerNodeID string
	localPort  int
	remotePort int
	bindAddr   string
	createdAt  time.Time
	ln         *net.TCPListener
	ctx        context.Context
	cancel     context.CancelFunc
	standalone bool

	activeConns atomic.Int32
	bytesTX     atomic.Int64
	bytesRX     atomic.Int64

	metaMu    sync.RWMutex
	lastError string

	// Owned by manager.mu until removed from forwards. After removal stop
	// has exclusive access and may close the sockets outside the lock.
	draining bool
	conns    map[uint64]io.Closer
	connSeq  uint64
}

func (f *managedLocalForward) stop() {
	f.cancel()
	_ = f.ln.Close()
	for _, c := range f.conns {
		_ = c.Close()
	}
	f.conns = nil
}

func (f *managedLocalForward) status(d *Daemon) proto.LocalForwardStatus {
	f.metaMu.RLock()
	lastErr := f.lastError
	f.metaMu.RUnlock()

	var route *proto.RouteInfo
	if d != nil {
		route = d.GetPeerStatus(f.peerNodeID).Route
	}

	return proto.LocalForwardStatus{
		ID:                f.id,
		PeerNodeID:        f.peerNodeID,
		LocalPort:         f.localPort,
		RemotePort:        f.remotePort,
		BindAddr:          f.bindAddr,
		LocalURL:          fmt.Sprintf("http://127.0.0.1:%d", f.localPort),
		ActiveConnections: int(f.activeConns.Load()),
		BytesTX:           f.bytesTX.Load(),
		BytesRX:           f.bytesRX.Load(),
		Route:             route,
		LastError:         lastErr,
		CreatedAt:         f.createdAt,
	}
}

type MeshForwardManager struct {
	daemon        *Daemon
	statusChanged func()
	mu            sync.Mutex
	forwards      map[string]*managedLocalForward
}

// The connection service can outlive an individual daemon after Mesh logout.
// Forward IDs must remain unique across daemon instances in the same process.
var meshForwardSequence atomic.Uint64

func newMeshForwardManager(d *Daemon) *MeshForwardManager {
	return &MeshForwardManager{
		daemon:        d,
		statusChanged: d.publishDaemonStatusChange,
		forwards:      make(map[string]*managedLocalForward),
	}
}

func (m *MeshForwardManager) notifyStatusChange(changed bool) {
	if changed && m.statusChanged != nil {
		m.statusChanged()
	}
}

// updateForward reports changes only while this forward is still listed.
func (m *MeshForwardManager) updateForward(f *managedLocalForward, update func() bool) {
	m.mu.Lock()
	changed := m.forwards[f.id] == f && !f.draining && update()
	m.mu.Unlock()
	m.notifyStatusChange(changed)
}

func (m *MeshForwardManager) CloseAll() {
	if m == nil {
		return
	}
	m.mu.Lock()
	list := make([]*managedLocalForward, 0, len(m.forwards))
	for id, f := range m.forwards {
		list = append(list, f)
		delete(m.forwards, id)
	}
	m.mu.Unlock()
	for _, f := range list {
		f.stop()
	}
	m.notifyStatusChange(len(list) != 0)
}

func (m *MeshForwardManager) CloseByPeer(peerNodeID string) {
	if m == nil || peerNodeID == "" {
		return
	}
	var list []*managedLocalForward
	m.mu.Lock()
	for id, f := range m.forwards {
		if f.peerNodeID == peerNodeID {
			list = append(list, f)
			delete(m.forwards, id)
		}
	}
	m.mu.Unlock()
	for _, f := range list {
		f.stop()
	}
	m.notifyStatusChange(len(list) != 0)
}

func (m *MeshForwardManager) List(peerNodeID string) []proto.LocalForwardStatus {
	if m == nil {
		return []proto.LocalForwardStatus{}
	}
	filterPeer := strings.TrimSpace(peerNodeID)
	m.mu.Lock()
	items := make([]*managedLocalForward, 0, len(m.forwards))
	for _, f := range m.forwards {
		if !f.draining && (filterPeer == "" || f.peerNodeID == filterPeer) {
			items = append(items, f)
		}
	}
	m.mu.Unlock()

	out := make([]proto.LocalForwardStatus, 0, len(items))
	for _, f := range items {
		out = append(out, f.status(m.daemon))
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].LocalPort != out[j].LocalPort {
			return out[i].LocalPort < out[j].LocalPort
		}
		return out[i].ID < out[j].ID
	})
	return out
}

func (m *MeshForwardManager) start(ctx context.Context, peerNodeID string, remotePort, localPort int, standalone bool) (proto.LocalForwardStatus, error) {
	if m == nil || m.daemon == nil {
		return proto.LocalForwardStatus{}, errors.New("forward manager unavailable")
	}
	peerNodeID = strings.TrimSpace(peerNodeID)
	if peerNodeID == "" {
		return proto.LocalForwardStatus{}, errors.New("peerNodeId is required")
	}
	if peerNodeID == m.daemon.SelfNodeID() {
		return proto.LocalForwardStatus{}, errors.New(errSelfPeerTunnel)
	}
	if remotePort <= 0 || remotePort > 65535 {
		return proto.LocalForwardStatus{}, fmt.Errorf("remotePort must be between 1 and 65535, got %d", remotePort)
	}
	if localPort < 0 || localPort > 65535 {
		return proto.LocalForwardStatus{}, fmt.Errorf("localPort must be between 0 and 65535, got %d", localPort)
	}

	m.daemon.stateMu.RLock()
	peer, ok := m.daemon.peers[peerNodeID]
	conflict := m.daemon.peerKeyConflict[peerNodeID]
	m.daemon.stateMu.RUnlock()
	if !ok {
		return proto.LocalForwardStatus{}, fmt.Errorf("unknown peer %q", peerNodeID)
	}
	if conflict {
		return proto.LocalForwardStatus{}, errors.New("安全拦截：检测到对端节点 Ed25519 公钥指纹异常变更，已阻断转发")
	}
	if peer.PendingApproval {
		return proto.LocalForwardStatus{}, errors.New("该设备正在等待机主审批放行，暂不可建立端口转发")
	}

	m.mu.Lock()
	var started *managedLocalForward
	defer func() {
		m.mu.Unlock()
		if started != nil {
			m.notifyStatusChange(true)
			go m.acceptLoop(started)
		}
	}()
	if err := m.daemon.ctx.Err(); err != nil {
		return proto.LocalForwardStatus{}, err
	}
	if err := ctx.Err(); err != nil {
		return proto.LocalForwardStatus{}, err
	}
	if standalone {
		for _, existing := range m.forwards {
			if !existing.draining && existing.standalone && existing.peerNodeID == peerNodeID && existing.remotePort == remotePort && (localPort == 0 || existing.localPort == localPort) {
				return existing.status(m.daemon), nil
			}
		}
	}

	addr := net.JoinHostPort("127.0.0.1", strconv.Itoa(localPort))
	var listen net.ListenConfig
	ln, err := listen.Listen(ctx, "tcp4", addr)
	if err != nil {
		return proto.LocalForwardStatus{}, fmt.Errorf("listen %s: %w", addr, err)
	}
	boundAddr := ln.Addr().(*net.TCPAddr)
	fCtx, fCancel := context.WithCancel(m.daemon.ctx)

	fid := fmt.Sprintf("fwd-%d-%d", boundAddr.Port, meshForwardSequence.Add(1))
	fwd := &managedLocalForward{
		id:         fid,
		peerNodeID: peerNodeID,
		localPort:  boundAddr.Port,
		remotePort: remotePort,
		bindAddr:   boundAddr.String(),
		createdAt:  time.Now().UTC(),
		ln:         ln.(*net.TCPListener),
		ctx:        fCtx,
		cancel:     fCancel,
		standalone: standalone,
		conns:      make(map[uint64]io.Closer),
	}
	m.forwards[fid] = fwd
	started = fwd
	return fwd.status(m.daemon), nil
}

// Drain closes the listener synchronously so its port can be rebound. Keep
// active streams reachable by explicit stop, peer revocation and logout.
func (m *MeshForwardManager) Drain(id string) error {
	if m == nil {
		return nil
	}
	m.mu.Lock()
	f := m.forwards[id]
	if f == nil {
		m.mu.Unlock()
		return nil
	}
	changed := !f.draining
	f.draining = true
	empty := len(f.conns) == 0
	if empty {
		delete(m.forwards, id)
	}
	m.mu.Unlock()
	_ = f.ln.Close()
	if empty {
		f.cancel()
	}
	m.notifyStatusChange(changed)
	return nil
}

func (m *MeshForwardManager) Stop(id string, localPort int) error {
	if m == nil {
		return nil
	}
	id = strings.TrimSpace(id)
	var target *managedLocalForward

	m.mu.Lock()
	if id != "" {
		if f, ok := m.forwards[id]; ok {
			target = f
			delete(m.forwards, id)
		}
	}
	if target == nil && localPort > 0 {
		for fid, f := range m.forwards {
			if !f.draining && f.localPort == localPort {
				target = f
				delete(m.forwards, fid)
				break
			}
		}
	}
	m.mu.Unlock()

	if target == nil {
		return errors.New("local forward not found")
	}
	target.stop()
	m.notifyStatusChange(true)
	return nil
}

func (m *MeshForwardManager) acceptLoop(fwd *managedLocalForward) {
	for {
		localConn, err := fwd.ln.AcceptTCP()
		if err != nil {
			if errors.Is(err, net.ErrClosed) || fwd.ctx.Err() != nil {
				return
			}
			continue
		}
		go m.bridgeAcceptedConn(fwd, localConn)
	}
}

func (m *MeshForwardManager) bridgeAcceptedConn(fwd *managedLocalForward, localConn *net.TCPConn) {
	m.mu.Lock()
	if m.forwards[fwd.id] != fwd || fwd.draining || fwd.ctx.Err() != nil {
		m.mu.Unlock()
		_ = localConn.Close()
		return
	}
	fwd.connSeq++
	cid := fwd.connSeq
	fwd.conns[cid] = localConn
	fwd.activeConns.Add(1)
	m.mu.Unlock()
	m.notifyStatusChange(true)
	defer func() {
		_ = localConn.Close()
		m.mu.Lock()
		if m.forwards[fwd.id] != fwd {
			m.mu.Unlock()
			return
		}
		delete(fwd.conns, cid)
		fwd.activeConns.Add(-1)
		draining := fwd.draining
		done := draining && len(fwd.conns) == 0
		if done {
			delete(m.forwards, fwd.id)
		}
		m.mu.Unlock()
		if done {
			fwd.cancel()
		}
		m.notifyStatusChange(!draining)
	}()

	qstream, _, err := m.daemon.OpenPeerStream(fwd.ctx, fwd.peerNodeID, proto.StreamOpenRequest{
		Kind:       proto.StreamLocalPort,
		RemotePort: uint16(fwd.remotePort),
	})
	if err != nil {
		m.setForwardError(fwd, err)
		return
	}
	defer qstream.Close()
	stopStream := context.AfterFunc(fwd.ctx, func() {
		qstream.CancelRead(0)
		qstream.CancelWrite(0)
	})
	defer stopStream()

	m.setForwardError(fwd, nil)

	done := make(chan struct{}, 2)
	go func() {
		buf := make([]byte, 64*1024)
		for {
			n, rerr := localConn.Read(buf)
			if n > 0 {
				if werr := frame.WriteAll(qstream, buf[:n]); werr != nil {
					qstream.CancelRead(0)
					_ = qstream.Close()
					_ = localConn.Close()
					done <- struct{}{}
					return
				}
				m.updateForward(fwd, func() bool {
					fwd.bytesTX.Add(int64(n))
					return true
				})
			}
			if rerr != nil {
				_ = qstream.CloseWrite()
				done <- struct{}{}
				return
			}
		}
	}()

	go func() {
		buf := make([]byte, 64*1024)
		for {
			n, rerr := qstream.Read(buf)
			if n > 0 {
				if werr := frame.WriteAll(localConn, buf[:n]); werr != nil {
					_ = localConn.Close()
					_ = qstream.Close()
					done <- struct{}{}
					return
				}
				m.updateForward(fwd, func() bool {
					fwd.bytesRX.Add(int64(n))
					return true
				})
			}
			if rerr != nil {
				_ = localConn.CloseWrite()
				done <- struct{}{}
				return
			}
		}
	}()

	<-done
	<-done
}

func (m *MeshForwardManager) setForwardError(fwd *managedLocalForward, err error) {
	m.updateForward(fwd, func() bool {
		fwd.metaMu.Lock()
		defer fwd.metaMu.Unlock()
		var lastError string
		if err != nil {
			lastError = err.Error()
		}
		changed := fwd.lastError != lastError
		fwd.lastError = lastError
		return changed
	})
}

func (d *Daemon) StartLocalForward(peerNodeID string, remotePort, localPort int) (proto.LocalForwardStatus, error) {
	return d.startLocalForward(d.ctx, peerNodeID, remotePort, localPort, true)
}

func (d *Daemon) startLocalForward(ctx context.Context, peerNodeID string, remotePort, localPort int, standalone bool) (proto.LocalForwardStatus, error) {
	if err := ctx.Err(); err != nil {
		return proto.LocalForwardStatus{}, err
	}
	if d.IsHibernated() {
		d.WakeOnDemand(ctx)
	}
	return d.forwardManager.start(ctx, peerNodeID, remotePort, localPort, standalone)
}

func (d *Daemon) StopLocalForward(id string, localPort int) error {
	if d.forwardManager == nil {
		return errors.New("local forward not found")
	}
	return d.forwardManager.Stop(id, localPort)
}

func (d *Daemon) ListLocalForwards(peerNodeID string) []proto.LocalForwardStatus {
	if d.forwardManager == nil {
		return []proto.LocalForwardStatus{}
	}
	return d.forwardManager.List(peerNodeID)
}
