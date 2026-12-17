package connsvc

import (
	"context"
	"errors"
	"strings"

	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
	"sshmon/mesh/sshcore"
)

type runningForward interface {
	Status() sshcore.PortForwardStatus
	Stop(context.Context) error
}

type managedForward struct {
	rule sshcore.PortForwardRule
	runningForward
	failed sshcore.PortForwardStatus
}

func (f managedForward) status() sshcore.PortForwardStatus {
	if f.runningForward == nil {
		return f.failed
	}
	return f.Status()
}

func (f managedForward) stop(ctx context.Context) error {
	if f.runningForward == nil {
		return nil
	}
	return f.Stop(ctx)
}

type managedForwardSet struct {
	master         *openssh.Master
	declarationKey string
	rules          map[string]managedForward
}

func listManagedForwards(state *forwardServerState) []sshcore.PortForwardStatus {
	if state.managed == nil {
		return nil
	}
	out := make([]sshcore.PortForwardStatus, 0, len(state.managed.rules))
	for _, forward := range state.managed.rules {
		out = append(out, forward.status())
	}
	return out
}

func (set *managedForwardSet) end(ctx context.Context, drain bool) error {
	var failures []error
	for id, forward := range set.rules {
		stop := forward.stop
		if d, ok := forward.runningForward.(interface{ Drain(context.Context) error }); drain && ok {
			stop = d.Drain
		}
		if err := stop(ctx); err != nil {
			failures = append(failures, err)
		} else {
			delete(set.rules, id)
		}
	}
	return errors.Join(failures...)
}

func syncManagedForwards(
	ctx context.Context, state *forwardServerState, declarationKey string, rules []sshcore.PortForwardRule,
	start func(context.Context, sshcore.PortForwardRule) (runningForward, error),
) ([]sshcore.PortForwardStatus, error) {
	set := state.managed
	if set != nil && set.declarationKey != declarationKey {
		if err := set.end(context.WithoutCancel(ctx), true); err != nil {
			return nil, err
		}
		set = nil
	}
	if set == nil {
		set = &managedForwardSet{declarationKey: declarationKey, rules: make(map[string]managedForward)}
		state.managed, state.close = set, set.end
	}

	desired := make(map[string]sshcore.PortForwardRule, len(rules))
	invalid := make(map[string]error)
	for _, rule := range rules {
		id := strings.TrimSpace(rule.ID)
		normalized, err := sshcore.NormalizeForwardRule(rule)
		desired[id] = normalized
		if err != nil && rule.Enabled {
			invalid[id] = err
		}
	}

	var failures []error
	for id, active := range set.rules {
		wanted, exists := desired[id]
		if exists && wanted.Enabled && invalid[id] == nil && active.status().State == sshcore.ForwardStateActive &&
			sshcore.ForwardRulesEquivalent(active.rule, wanted) {
			continue
		}
		if err := active.stop(ctx); err != nil {
			failures = append(failures, err)
		} else {
			delete(set.rules, id)
		}
	}
	if err := errors.Join(failures...); err != nil {
		return listManagedForwards(state), err
	}
	statuses := stoppedForwardStatuses(rules)
	for i, status := range statuses {
		rule := desired[status.RuleID]
		if !rule.Enabled {
			continue
		}
		if err := ctx.Err(); err != nil {
			return statuses, err
		}
		forward, exists := set.rules[rule.ID]
		if !exists {
			forward.rule = rule
			err := invalid[rule.ID]
			if err == nil {
				forward.runningForward, err = start(ctx, rule)
			}
			if err != nil {
				forward.failed = sshcore.PortForwardStatus{
					RuleID: rule.ID, State: sshcore.ForwardStateError, Error: conn.SanitizeErrorMessage(err.Error()),
				}
			}
			set.rules[rule.ID] = forward
		}
		statuses[i] = forward.status()
	}
	return statuses, ctx.Err()
}

func (st *forwardServerState) releaseManaged(drain bool) {
	if st.business == nil {
		return
	}
	if !drain || st.managed == nil || st.managed.master == nil || !st.managed.master.HoldDrainingOwner(st.business.Close) {
		st.business.Close()
	}
	st.business = nil
}

func (s *Service) openSSHForwardRoute(_ string, plan conn.RoutePlan, business *sshBusiness) forwardRoute {
	return forwardRoute{
		sync: func(ctx context.Context, sid string, interactive bool, state *forwardServerState, rules []sshcore.PortForwardRule) ([]sshcore.PortForwardStatus, error) {
			declarationKey, err := s.openSSHForwardDeclarationKey(plan)
			if err != nil {
				return nil, err
			}
			if state.business != nil && (state.business.owner.Context().Err() != nil ||
				state.business.owner.Key() != business.owner.Key() || state.managed.declarationKey != declarationKey) {
				if err := state.managed.end(context.WithoutCancel(ctx), true); err != nil {
					return nil, err
				}
				state.releaseManaged(true)
				state.managed = nil
			}
			if state.business == nil {
				state.business = business
			}
			var master *openssh.Master
			var acquireErr error
			statuses, err := syncManagedForwards(ctx, state, declarationKey, rules,
				func(ctx context.Context, rule sshcore.PortForwardRule) (runningForward, error) {
					if master == nil && acquireErr == nil {
						master, acquireErr = s.openSSHForwardMaster(ctx, sid, plan, business, interactive)
					}
					if acquireErr != nil {
						return nil, acquireErr
					}
					forward, err := master.StartForward(ctx, state.business.owner, rule)
					if err != nil {
						return nil, err
					}
					state.managed.master = master
					return forward, nil
				})
			return statuses, errors.Join(err, acquireErr)
		},
		list: listManagedForwards,
	}
}
