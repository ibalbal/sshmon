package connsvc

import (
	"cmp"
	"context"
	"errors"
	"log/slog"
	"slices"
	"strings"
	"sync"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

type forwardRoute struct {
	sync func(context.Context, string, bool, *forwardServerState, []sshcore.PortForwardRule) ([]sshcore.PortForwardStatus, error)
	list func(*forwardServerState) []sshcore.PortForwardStatus
}

type forwardServerState struct {
	gate    chan struct{}
	users   int  // guarded by forwardRegistry.mu
	owned   bool // guarded by forwardRegistry.mu
	target  *conn.Target
	engine  proto.Engine
	managed *managedForwardSet
	close   func(context.Context) error
	list    func(*forwardServerState) []sshcore.PortForwardStatus
}

type forwardRegistry struct {
	mu      sync.Mutex
	servers map[string]*forwardServerState
	closed  bool
}

func (r *forwardRegistry) acquire(ctx context.Context, serverID string) (*forwardServerState, func(), error) {
	r.mu.Lock()
	if r.closed {
		r.mu.Unlock()
		return nil, nil, context.Canceled
	}
	if r.servers == nil {
		r.servers = make(map[string]*forwardServerState)
	}
	state := r.servers[serverID]
	if state == nil {
		state = &forwardServerState{gate: make(chan struct{}, 1)}
		r.servers[serverID] = state
	}
	state.users++
	r.mu.Unlock()
	dropUser := func() {
		state.users--
		if state.users == 0 && !state.owned {
			delete(r.servers, serverID)
		}
	}
	select {
	case state.gate <- struct{}{}:
		release := func() {
			r.mu.Lock()
			state.owned = state.target != nil
			dropUser()
			<-state.gate
			r.mu.Unlock()
		}
		r.mu.Lock()
		closed := r.closed
		r.mu.Unlock()
		if closed || ctx.Err() != nil {
			release()
			if closed {
				return nil, nil, context.Canceled
			}
			return nil, nil, ctx.Err()
		}
		return state, release, nil
	case <-ctx.Done():
		r.mu.Lock()
		dropUser()
		r.mu.Unlock()
		return nil, nil, ctx.Err()
	}
}

func (st *forwardServerState) clear(ctx context.Context) error {
	if st.close != nil {
		if err := st.close(ctx); err != nil {
			return err
		}
	}
	st.target, st.engine, st.managed, st.close, st.list = nil, "", nil, nil, nil
	return nil
}

func (r *forwardRegistry) closeAll() {
	r.mu.Lock()
	r.closed = true
	servers := r.servers
	r.servers = nil
	r.mu.Unlock()
	for id, server := range servers {
		server.gate <- struct{}{}
		if err := server.clear(context.Background()); err != nil {
			slog.Error("close AirTTY forwards", "serverId", id, "error", conn.SanitizeErrorMessage(err.Error()))
		}
		<-server.gate
	}
}

func (r *forwardRegistry) serverIDs() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	ids := make([]string, 0, len(r.servers))
	for id := range r.servers {
		ids = append(ids, id)
	}
	slices.Sort(ids)
	return ids
}

func (s *Service) syncForwards(ctx context.Context, sid string, request conn.ForwardsSyncRequest, interactive bool) (conn.ForwardsSyncResponse, error) {
	serverID := strings.TrimSpace(request.ServerID)
	if serverID == "" {
		return conn.ForwardsSyncResponse{}, invalidRequest("serverId is required")
	}
	state, release, err := s.forwardRules.acquire(ctx, serverID)
	if err != nil {
		return conn.ForwardsSyncResponse{}, err
	}
	defer release()

	result := conn.ForwardsSyncResponse{ServerID: serverID}
	target := request.Target
	enabled := slices.ContainsFunc(request.Rules, func(rule sshcore.PortForwardRule) bool { return rule.Enabled })
	if target == nil && enabled {
		return result, invalidRequest("target is required for enabled forwarding rules")
	}
	// Clearing remains available after the App deletes the target or the peer
	// goes offline. The stored owner knows which listeners to revoke.
	if !enabled {
		if target != nil {
			resolved := forwardTargetForServer(*target, serverID)
			if _, _, err := s.maintenance(ctx, resolved); err != nil && !errors.Is(err, conn.ErrRouteUnavailable) {
				return result, err
			}
		}
		err = state.clear(ctx)
		result.OK, result.Statuses = err == nil, stoppedForwardStatuses(request.Rules)
		if err != nil {
			result.Error = conn.SanitizeErrorMessage(err.Error())
		}
		return result, nil
	}

	ids := make(map[string]struct{}, len(request.Rules))
	for _, rule := range request.Rules {
		id := strings.TrimSpace(rule.ID)
		if _, exists := ids[id]; exists {
			return result, invalidRequest("duplicate port forward rule ID")
		}
		ids[id] = struct{}{}
	}
	resolved := forwardTargetForServer(*target, serverID)
	plan, backend, err := s.maintenance(ctx, resolved)
	if errors.Is(err, conn.ErrRouteUnavailable) {
		result.Statuses = []sshcore.PortForwardStatus{}
		result.Error = conn.SanitizeErrorMessage(err.Error(), targetSecrets(resolved)...)
		return result, nil
	}
	if err != nil {
		return result, err
	}
	engine := plan.Candidates[0].Engine
	if state.engine != engine {
		if err := state.clear(ctx); err != nil {
			return result, err
		}
	}
	route := backend.forwards(serverID)
	state.engine, state.list = engine, route.list
	state.target = forwardStatusTarget(resolved)
	statuses, cause := route.sync(ctx, sid, interactive, state, request.Rules)
	secrets := targetSecrets(plan.Target)
	result.OK = cause == nil
	result.Statuses = sanitizeForwardStatuses(statuses, secrets)
	if cause != nil {
		result.Error = conn.SanitizeErrorMessage(cause.Error(), secrets...)
	}
	return result, interactionError(cause, &plan.Target, interactive)
}

func forwardTargetForServer(target conn.Target, serverID string) conn.Target {
	target.ServerID = serverID
	return target
}

// Retain only planning data for the serverId-only status endpoint. Per-request
// secrets are never used to recover a forward or kept by the registry.
func forwardStatusTarget(target conn.Target) *conn.Target {
	target.Password, target.Passphrase, target.PrivateKeyPEM = "", "", ""
	target.JumpChain = slices.Clone(target.JumpChain)
	for i := range target.JumpChain {
		hop := &target.JumpChain[i]
		hop.Password, hop.Passphrase, hop.PrivateKeyPEM = "", "", ""
	}
	return &target
}

func (s *Service) forwardStatuses(ctx context.Context, serverID string) (conn.ForwardsStatusResponse, error) {
	serverID = strings.TrimSpace(serverID)
	statuses := []sshcore.PortForwardStatus{}
	ids := []string{serverID}
	if serverID == "" {
		ids = s.forwardRules.serverIDs()
	}
	for _, id := range ids {
		current, err := s.serverForwardStatuses(ctx, id)
		if err != nil {
			return conn.ForwardsStatusResponse{}, err
		}
		statuses = append(statuses, current...)
	}
	slices.SortStableFunc(statuses, func(a, b sshcore.PortForwardStatus) int { return cmp.Compare(a.RuleID, b.RuleID) })
	return conn.ForwardsStatusResponse{OK: true, ServerID: serverID, Statuses: sanitizeForwardStatuses(statuses, nil)}, nil
}

func (s *Service) serverForwardStatuses(ctx context.Context, serverID string) ([]sshcore.PortForwardStatus, error) {
	state, release, err := s.forwardRules.acquire(ctx, serverID)
	if err != nil {
		return nil, err
	}
	defer release()
	if state.target == nil {
		return nil, nil
	}
	plan, backend, err := s.maintenance(ctx, *state.target)
	if errors.Is(err, conn.ErrRouteUnavailable) {
		// A native local listener can still be bound when its remote peer is offline.
		return state.list(state), nil
	}
	if err != nil {
		return nil, err
	}
	if plan.Candidates[0].Engine != state.engine {
		// A new configuration takes ownership at the next explicit sync.
		return state.list(state), nil
	}
	return backend.forwards(serverID).list(state), nil
}

func (s *Service) sshCoreForwardRoute(serverID string, plan conn.RoutePlan, req sshcore.ConnectionRequest) forwardRoute {
	return forwardRoute{
		sync: func(ctx context.Context, sid string, interactive bool, state *forwardServerState, rules []sshcore.PortForwardRule) ([]sshcore.PortForwardStatus, error) {
			return runSSHCoreMaintenance(s, ctx, sid, plan, interactive, req,
				func(ctx context.Context, entry *session, opts sshcore.DialOptions) ([]sshcore.PortForwardStatus, error) {
					state.close = func(context.Context) error {
						s.forwards.CloseServer(serverID)
						return nil
					}
					statuses, err := s.forwards.SyncForwards(ctx, serverID, &req, rules, opts)
					// Sync reaches the per-rule results only after obtaining an
					// authenticated client, even if a listener fails to bind.
					if err == nil {
						s.maintenanceConnected(entry, s.maintenancePlannedRoute(plan))
					}
					return statuses, err
				})
		},
		list: func(*forwardServerState) []sshcore.PortForwardStatus {
			return s.forwards.ListForwards(serverID)
		},
	}
}

func stoppedForwardStatuses(rules []sshcore.PortForwardRule) []sshcore.PortForwardStatus {
	statuses := make([]sshcore.PortForwardStatus, 0, len(rules))
	for _, rule := range rules {
		statuses = append(statuses, sshcore.PortForwardStatus{
			RuleID: strings.TrimSpace(rule.ID), State: sshcore.ForwardStateStopped,
		})
	}
	return statuses
}

func sanitizeForwardStatuses(statuses []sshcore.PortForwardStatus, secrets []string) []sshcore.PortForwardStatus {
	if statuses == nil {
		return []sshcore.PortForwardStatus{}
	}
	for i := range statuses {
		statuses[i].Error = conn.SanitizeErrorMessage(statuses[i].Error, secrets...)
	}
	return statuses
}
