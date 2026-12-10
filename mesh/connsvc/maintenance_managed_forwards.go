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
	identity string
	rules    map[string]managedForward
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

func (set *managedForwardSet) clear(ctx context.Context) error {
	var failures []error
	for id, forward := range set.rules {
		if err := forward.stop(ctx); err != nil {
			failures = append(failures, err)
		} else {
			delete(set.rules, id)
		}
	}
	return errors.Join(failures...)
}

func syncManagedForwards(
	ctx context.Context, state *forwardServerState, identity string, rules []sshcore.PortForwardRule,
	secrets []string, start func(context.Context, sshcore.PortForwardRule) (runningForward, error),
) ([]sshcore.PortForwardStatus, error) {
	set := state.managed
	if set != nil && set.identity != identity {
		if err := set.clear(ctx); err != nil {
			return nil, err
		}
		set = nil
	}
	if set == nil {
		set = &managedForwardSet{identity: identity, rules: make(map[string]managedForward)}
		state.managed, state.close = set, set.clear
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
					RuleID: rule.ID, State: sshcore.ForwardStateError, Error: conn.SanitizeErrorMessage(err.Error(), secrets...),
				}
			}
			set.rules[rule.ID] = forward
		}
		statuses[i] = forward.status()
	}
	return statuses, ctx.Err()
}

func (s *Service) openSSHForwardRoute(_ string, plan conn.RoutePlan) forwardRoute {
	return forwardRoute{
		sync: func(ctx context.Context, sid string, interactive bool, state *forwardServerState, rules []sshcore.PortForwardRule) ([]sshcore.PortForwardStatus, error) {
			identity, err := s.openSSHForwardIdentity(plan)
			if err != nil {
				return nil, err
			}
			var master *openssh.Master
			var acquireErr error
			statuses, err := syncManagedForwards(ctx, state, identity, rules, targetSecrets(plan.Target),
				func(ctx context.Context, rule sshcore.PortForwardRule) (runningForward, error) {
					if master == nil && acquireErr == nil {
						master, acquireErr = s.openSSHForwardMaster(ctx, sid, plan, interactive)
					}
					if acquireErr != nil {
						return nil, acquireErr
					}
					forward, err := master.StartForward(ctx, rule)
					if err != nil {
						return nil, err
					}
					return forward, nil
				})
			return statuses, errors.Join(err, acquireErr)
		},
		list: listManagedForwards,
	}
}
