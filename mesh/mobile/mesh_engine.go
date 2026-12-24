package mobile

import (
	"context"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"time"

	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/connsvc"
	"sshmon/mesh/netd"
	"sshmon/mesh/proto"
)

// MeshMobileEngine owns the embedded Mesh daemon. The Runtime owns its shared
// connection service, which remains live when the daemon is replaced.
type MeshMobileEngine struct {
	stateDir   string
	httpClient *http.Client
	service    *connsvc.Service

	mu       sync.Mutex
	state    meshDaemonState
	changing chan struct{}
	closed   bool
}

type meshDaemonState struct {
	daemon *netd.Daemon
	bundle *AuthSessionBundle
}

var errMeshEngineClosed = errors.New("Mesh engine is closed")

func newMeshMobileEngine(stateDir string) (*MeshMobileEngine, error) {
	if err := netd.EnsureSecureDir(stateDir); err != nil {
		return nil, err
	}
	bypass.SetInProcessSandboxMode(true)
	return &MeshMobileEngine{
		stateDir:   stateDir,
		httpClient: &http.Client{Timeout: 12 * time.Second},
	}, nil
}

func (e *MeshMobileEngine) daemonState() (*netd.Daemon, *AuthSessionBundle) {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.state.daemon, e.state.bundle
}

func (e *MeshMobileEngine) currentDaemon() *netd.Daemon {
	d, _ := e.daemonState()
	return d
}

// beginDaemonChange unpublishes the old daemon while it is replaced. Other
// writers can wait for that transition. Peer hooks use wait=false so they
// cannot block daemon teardown. All daemon calls and disk operations run
// outside mu.
func (e *MeshMobileEngine) beginDaemonChange(ctx context.Context, wait bool) (*meshDaemonState, error) {
	for {
		e.mu.Lock()
		done := e.changing
		if done == nil && !e.closed && ctx.Err() == nil {
			state := e.state
			e.state = meshDaemonState{}
			e.changing = make(chan struct{})
			e.mu.Unlock()
			return &state, nil
		}
		closed := e.closed
		e.mu.Unlock()
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		if done == nil && closed {
			return nil, errMeshEngineClosed
		}
		if !wait {
			return nil, nil
		}
		select {
		case <-done:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
}

func (e *MeshMobileEngine) finishDaemonChange(state *meshDaemonState) {
	e.mu.Lock()
	e.state = *state
	close(e.changing)
	e.changing = nil
	e.mu.Unlock()
}

func (e *MeshMobileEngine) startDaemon(ctx context.Context) (*netd.Daemon, error) {
	if e.service == nil {
		return nil, errors.New("Mesh engine has no connection service")
	}
	d, err := netd.NewDaemon(ctx, netd.Config{
		StateDir:         e.stateDir,
		SandboxInProcess: true,
		ConnService:      e.service,
	})
	if err != nil {
		return nil, err
	}
	// Embedded clients use relay only on demand, and netd enforces their
	// platform-specific inbound policy before starting.
	d.SetLazyRelayDial(true)
	if err := d.Start(); err != nil {
		_ = d.Close()
		return nil, err
	}
	return d, nil
}

// EnsureDaemon lazily starts the embedded Mesh daemon, even without an account.
func (e *MeshMobileEngine) EnsureDaemon() (*netd.Daemon, error) {
	return e.ensureDaemon(context.Background(), false)
}

func (e *MeshMobileEngine) ensureDaemon(ctx context.Context, peerOnly bool) (*netd.Daemon, error) {
	if d := e.currentDaemon(); d != nil {
		return d, nil
	}
	state, err := e.beginDaemonChange(ctx, !peerOnly)
	if state == nil {
		return nil, err
	}
	defer e.finishDaemonChange(state)
	if state.daemon == nil {
		if peerOnly && state.bundle == nil {
			// MAS can lazily resume persisted credentials. On iOS Swift must
			// first restore its account bundle.
			if runtime.GOOS == "ios" {
				return nil, nil
			}
			if _, err := os.Stat(filepath.Join(e.stateDir, "session.json")); errors.Is(err, os.ErrNotExist) {
				return nil, nil
			} else if err != nil {
				return nil, err
			}
		}
		state.daemon, err = e.startDaemon(ctx)
	}
	return state.daemon, err
}

func (e *MeshMobileEngine) getDaemonForPeer() (*netd.Daemon, error) {
	ctx := context.Background()
	d, err := e.ensureDaemon(ctx, true)
	if d != nil && d.IsHibernated() {
		d.WakeOnDemand(ctx)
	}
	return d, err
}

// restartDaemon consumes a new account bundle. A background token refresh may
// replace only the session whose credentials it used.
func (e *MeshMobileEngine) restartDaemon(ctx context.Context, bundle AuthSessionBundle, expected *AuthSessionBundle) (*AuthSessionBundle, error) {
	state, err := e.beginDaemonChange(ctx, true)
	if err != nil {
		return nil, err
	}
	defer e.finishDaemonChange(state)
	if expected != nil && expected != state.bundle {
		return nil, errors.New("Mesh account changed during token refresh")
	}
	if state.daemon != nil {
		_ = state.daemon.Close()
		state.daemon = nil
	}
	if err := e.writeSessionFile(&bundle); err != nil {
		return nil, err
	}
	state.bundle = &bundle
	// The commit phase is not affected by request cancellation.
	d, err := e.startDaemon(context.WithoutCancel(ctx))
	if err != nil {
		return nil, err
	}
	state.daemon = d

	// Populate the peer directory before publishing the new daemon.
	if hasMeshCredentials(&bundle) {
		_ = e.syncPeerDirectory(ctx, d, &bundle)
	}
	bundle.Status = d.BuildStatus()
	out := bundle
	return &out, nil
}

func (e *MeshMobileEngine) Logout() (proto.DaemonStatus, error) {
	state, err := e.beginDaemonChange(context.Background(), true)
	if err != nil {
		return proto.DaemonStatus{}, err
	}
	defer e.finishDaemonChange(state)

	var status proto.DaemonStatus
	if d := state.daemon; d != nil {
		status, err = d.Logout()
		_ = d.Close()
	} else if bundle := state.bundle; bundle != nil && bundle.RefreshToken != "" {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		_ = e.doJSON(ctx, bundle.ServerURL, "", http.MethodPost, "/api/v1/auth/logout", map[string]string{
			"refreshToken": bundle.RefreshToken,
		}, nil)
		cancel()
	}
	*state = meshDaemonState{}
	return status, errors.Join(err, e.writeSessionFile(nil))
}

func (e *MeshMobileEngine) Status() proto.DaemonStatus {
	if d := e.currentDaemon(); d != nil {
		return d.BuildStatus()
	}
	return proto.DaemonStatus{}
}

func (e *MeshMobileEngine) Hibernate() proto.DaemonStatus {
	if d := e.currentDaemon(); d != nil {
		return d.Hibernate()
	}
	return proto.DaemonStatus{Hibernated: true}
}

func (e *MeshMobileEngine) WakeOnDemand(ctx context.Context) (proto.DaemonStatus, error) {
	d, bundle := e.daemonState()
	if d == nil && bundle != nil {
		var err error
		d, err = e.ensureDaemon(ctx, true)
		if err != nil {
			return proto.DaemonStatus{}, err
		}
	}
	if d == nil {
		return proto.DaemonStatus{}, nil
	}
	return d.WakeOnDemand(ctx), nil
}

func (e *MeshMobileEngine) NotifyNetworkChanged(ctx context.Context) proto.DaemonStatus {
	d := e.currentDaemon()
	if d == nil {
		return proto.DaemonStatus{}
	}
	if !d.IsHibernated() {
		d.HandleNetworkChanged(ctx)
	}
	return d.BuildStatus()
}

// SetDeviceMachineID persists the stable device identifier for netd to hash on startup.
func (e *MeshMobileEngine) SetDeviceMachineID(rawID string) (string, string, error) {
	state, err := e.beginDaemonChange(context.Background(), true)
	if err != nil {
		return "", "", err
	}
	defer e.finishDaemonChange(state)
	if err := netd.WriteDeviceMachineIDFile(e.stateDir, rawID); err != nil {
		return "", "", err
	}
	hash := proto.HashMachineID(runtime.GOOS, rawID)
	return hash, proto.DeterministicNodeIDFromMachineID(hash), nil
}

func (e *MeshMobileEngine) Close() error {
	state, err := e.beginDaemonChange(context.Background(), true)
	if errors.Is(err, errMeshEngineClosed) {
		return nil
	}
	if err != nil {
		return err
	}
	defer e.finishDaemonChange(state)

	e.mu.Lock()
	e.closed = true
	e.mu.Unlock()
	if state.daemon != nil {
		err = state.daemon.Close()
	}
	*state = meshDaemonState{}
	return err
}
