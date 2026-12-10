package mobile

import (
	"context"
	"errors"
	"log"
	"net"
	"net/http"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"sshmon/mesh/connsvc"
	"sshmon/mesh/netd"
	"sshmon/mesh/ptyhost"
)

var errRuntimeClosed = errors.New("mobile runtime is closed")

// Runtime owns the connection service independently of the Mesh daemon.
type Runtime struct {
	engine   *MeshMobileEngine
	service  *connsvc.Service
	ptyHost  *ptyhost.Host
	listener *connListener
	server   *http.Server
	cancel   context.CancelFunc
	served   chan struct{}
	closing  atomic.Bool
	closed   chan struct{}
}

func newRuntime(stateDir string) (*Runtime, error) {
	engine, err := newMeshMobileEngine(stateDir)
	if err != nil {
		return nil, err
	}
	base := platformHooks()
	base.StateDir = stateDir
	base.RefreshMeshNetwork = func() {
		if d := engine.currentDaemon(); d != nil {
			d.RefreshMeshNetwork()
		}
	}
	service, err := connsvc.New(netd.ConnServiceHooks(engine.getDaemonForPeer, base))
	if err != nil {
		_ = engine.Close()
		return nil, err
	}
	engine.service = service

	ctx, cancel := context.WithCancel(context.Background())
	r := &Runtime{
		engine: engine, service: service, ptyHost: base.PTYHost, cancel: cancel,
		listener: newConnListener(), served: make(chan struct{}), closed: make(chan struct{}),
		server: &http.Server{
			Handler:           service.Handler(),
			ReadHeaderTimeout: 10 * time.Second, // Match the netd control socket.
			BaseContext:       func(net.Listener) context.Context { return ctx },
		},
	}
	go r.serve()
	return r, nil
}

func (r *Runtime) serve() {
	defer close(r.served)
	if err := r.server.Serve(r.listener); !errors.Is(err, http.ErrServerClosed) && !errors.Is(err, net.ErrClosed) {
		log.Printf("mobile: connection HTTP server: %v", err)
	}
}

// Close stops the HTTP listener, active requests and streams, and owned resources.
func (r *Runtime) Close() {
	if !r.closing.CompareAndSwap(false, true) {
		<-r.closed
		return
	}
	defer close(r.closed)
	_ = r.listener.Close()
	r.cancel()
	_ = r.server.Close()
	<-r.served
	r.service.Close()
	if r.ptyHost != nil {
		r.ptyHost.CloseAll()
	}
	if err := r.engine.Close(); err != nil {
		log.Printf("mobile: close Mesh engine: %v", err)
	}
}

// runtimeSlot serializes state directory changes without holding a mutex during
// startup or shutdown. A Runtime is published only after it is fully initialized.
type runtimeSlot struct {
	mu         sync.Mutex
	stateDir   string
	runtime    *Runtime
	transition chan struct{}
}

var GlobalBridge runtimeSlot

func (s *runtimeSlot) Init(stateDir string) error {
	stateDir = strings.TrimSpace(stateDir)
	if stateDir == "" {
		return errors.New("stateDir is required")
	}
	stateDir = filepath.Clean(stateDir)
	for {
		s.mu.Lock()
		if pending := s.transition; pending != nil {
			s.mu.Unlock()
			<-pending
			continue
		}
		if s.runtime != nil && s.stateDir == stateDir && !s.runtime.closing.Load() {
			s.mu.Unlock()
			return nil
		}
		old := s.runtime
		pending := make(chan struct{})
		s.runtime, s.transition = nil, pending
		s.mu.Unlock()
		if old != nil {
			old.Close()
		}
		next, err := newRuntime(stateDir)
		s.mu.Lock()
		s.stateDir, s.runtime, s.transition = stateDir, next, nil
		close(pending)
		s.mu.Unlock()
		return err
	}
}

func (s *runtimeSlot) current() (*Runtime, error) {
	s.mu.Lock()
	r := s.runtime
	s.mu.Unlock()
	if r == nil {
		return nil, errors.New("mobile runtime is not initialized")
	}
	return r, nil
}

func (s *runtimeSlot) Connect() (int, error) {
	r, err := s.current()
	if err != nil {
		return -1, err
	}
	return r.Connect()
}

func (s *runtimeSlot) MeshCall(reqJSON string) string {
	r, err := s.current()
	if err != nil {
		return jsonErrorString(err)
	}
	return r.MeshCall(reqJSON)
}
