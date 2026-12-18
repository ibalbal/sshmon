package connsvc

import (
	"cmp"
	"context"
	"errors"
	"log/slog"
	"net/http"
	"slices"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

type forwardRoute struct {
	sync func(context.Context, string, bool, *forwardServerState, []sshcore.PortForwardRule) ([]sshcore.PortForwardStatus, error)
	list func(*forwardServerState) []sshcore.PortForwardStatus
}

type forwardServerState struct {
	gate     chan struct{}
	users    int  // guarded by forwardRegistry.mu
	owned    bool // guarded by forwardRegistry.mu
	target   *conn.ConnectionTarget
	engine   proto.Engine
	managed  *managedForwardSet
	business *sshBusiness
	close    func(context.Context, bool) error
	failed   []sshcore.PortForwardStatus
	list     func(*forwardServerState) []sshcore.PortForwardStatus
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

func (st *forwardServerState) end(ctx context.Context, drain bool) error {
	if st.close != nil {
		if err := st.close(ctx, drain); err != nil {
			return err
		}
	}
	if st.engine != proto.EngineSSHCore {
		st.releaseManaged(drain)
	}
	st.business = nil
	st.failed = nil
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
		if err := server.end(context.Background(), false); err != nil {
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

func (s *Service) syncForwards(r *http.Request, sid string, request conn.ForwardsSyncRequest, interactive bool) (conn.ForwardsSyncResponse, error) {
	ctx := r.Context()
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
	if !enabled {
		if target != nil {
			resolved := forwardTargetForServer(*target, serverID)
			if _, _, err := s.maintenance(ctx, resolved, nil, "", ""); err != nil && !errors.Is(err, conn.ErrRouteUnavailable) {
				return result, err
			}
		}
		// Failed replacements and engine switches can leave SSH streams
		// draining even after the active route has been cleared.
		if state.engine != proto.EngineSSHCore {
			s.forwards.CloseServer(serverID)
		}
		err = state.end(ctx, false)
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
	if target == nil {
		// Local planning failed. The enabled rules still replace the old
		// configuration, but no new route can be admitted.
		return state.failedReplacement(ctx, conn.ConnectionTarget{ServerID: serverID}, request.Rules,
			invalidRequest("target is required for enabled forwarding rules"))
	}
	resolved := forwardTargetForServer(*target, serverID)
	plan, backend, err := s.maintenance(ctx, resolved, r, request.RequestID, request.QuickConnectActionID)
	if err != nil {
		return state.failedReplacement(ctx, resolved, request.Rules, sshBusinessError(err))
	}
	defer func() {
		if state.business != backend.business {
			backend.business.Close()
		}
	}()
	engine := plan.Candidates[0].Engine
	if state.engine != engine {
		if err := state.end(context.WithoutCancel(ctx), true); err != nil {
			return result, err
		}
	}
	route := backend.forwards(serverID)
	state.failed = nil
	state.engine, state.list = engine, route.list
	storedTarget := resolved
	state.target = &storedTarget
	statuses, cause := route.sync(ctx, sid, interactive, state, request.Rules)
	result.OK = cause == nil
	result.Statuses = sanitizeForwardStatuses(statuses, nil)
	if cause != nil {
		failed, err := state.failedReplacement(ctx, resolved, request.Rules, cause)
		return failed, maintenanceError(err)
	}
	return result, nil
}

// Keep a failed replacement visible without re-planning the old target on
// status reads. Even a cancelled sync must revoke old listener admission.
func (st *forwardServerState) failedReplacement(ctx context.Context, target conn.ConnectionTarget, rules []sshcore.PortForwardRule, cause error) (conn.ForwardsSyncResponse, error) {
	if err := st.end(context.WithoutCancel(ctx), true); err != nil {
		cause = errors.Join(cause, err)
	}
	st.target = &target
	st.failed = stoppedForwardStatuses(rules)
	message := conn.SanitizeErrorMessage(cause.Error())
	for i, rule := range rules {
		if rule.Enabled {
			st.failed[i].State = sshcore.ForwardStateError
			st.failed[i].Error = message
		}
	}
	return conn.ForwardsSyncResponse{ServerID: target.ServerID, Statuses: slices.Clone(st.failed), Error: message}, cause
}

func forwardTargetForServer(target conn.ConnectionTarget, serverID string) conn.ConnectionTarget {
	target.ServerID = serverID
	return target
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
	if state.failed != nil {
		return slices.Clone(state.failed), nil
	}
	if state.target == nil {
		return nil, nil
	}
	plan, backend, err := s.maintenance(ctx, *state.target, nil, "", "")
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

func (s *Service) sshCoreForwardRoute(serverID string, plan conn.RoutePlan, business *sshBusiness) forwardRoute {
	return forwardRoute{
		sync: func(ctx context.Context, sid string, interactive bool, state *forwardServerState, rules []sshcore.PortForwardRule) ([]sshcore.PortForwardStatus, error) {
			return runSSHCoreMaintenance(s, ctx, sid, plan, interactive, func(ctx context.Context, entry *session, promptID string) ([]sshcore.PortForwardStatus, error) {
				state.close = func(_ context.Context, drain bool) error {
					if drain {
						s.forwards.DrainServer(serverID)
					} else {
						s.forwards.CloseServer(serverID)
					}
					return nil
				}
				// Maintenance ends with the sync RPC. Publish subsequent provider
				// waits under its activity ID only for the duration of recovery.
				activityID := entry.id
				waiting := false
				business.recoveryTimeout = 15 * time.Second
				business.recoveryState = func(state conn.SessionState, api *conn.APIError) {
					waiting = true
					s.events.publishState(conn.StateEvent{SessionID: activityID, State: state, Error: api})
				}
				statuses, err := s.forwards.SyncForwards(ctx, serverID, sshcore.ForwardTransport{
					Replaces: true,
					Release:  business.Close,
					Acquire: func(ctx context.Context) (*sshcore.PooledClient, error) {
						return s.dialBusiness(ctx, business, promptID)
					},
					Recover: func(ctx context.Context) (*sshcore.PooledClient, error) {
						pc, err := s.dialBusiness(ctx, business, "")
						if waiting {
							waiting = false
							event := conn.StateEvent{SessionID: activityID, State: conn.SessionStateConnected}
							if err != nil {
								failure := conn.ToAPIError(err, "")
								event.State, event.Error = conn.SessionStateFailed, &failure
							}
							s.events.publishState(event)
							s.events.removeSession(activityID)
						}
						// dialBusiness returns wire errors. Preserve the terminal
						// auth classification for the reconnect state machine.
						var api conn.APIError
						if errors.As(err, &api) && api.Code == conn.ErrCodeAuthRequired {
							return nil, sshcore.ErrAuthRequired
						}
						return pc, err
					},
				}, rules)
				if err == nil {
					state.business = business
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
