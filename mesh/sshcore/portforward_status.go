package sshcore

import (
	"sort"
	"strings"
)

func (f *activeForward) setState(state, errMsg string) {
	f.mu.Lock()
	f.state = state
	f.lastErr = errMsg
	f.mu.Unlock()
}

func (f *activeForward) markActiveIfListening() {
	f.mu.Lock()
	if !f.isStopped() && f.listener != nil {
		f.state = ForwardStateActive
		f.lastErr = ""
	}
	f.mu.Unlock()
}

func (f *activeForward) status() PortForwardStatus {
	f.mu.Lock()
	state := f.state
	bound := f.boundAddr
	lastErr := f.lastErr
	f.mu.Unlock()
	return PortForwardStatus{
		RuleID:            f.rule.ID,
		State:             state,
		BoundAddress:      bound,
		ActiveConnections: int(f.activeConns.Load()),
		Error:             lastErr,
	}
}

func forwardErrorStatuses(rules []PortForwardRule, err error) []PortForwardStatus {
	statuses := make([]PortForwardStatus, 0, len(rules))
	for _, rule := range rules {
		status := PortForwardStatus{RuleID: rule.ID, State: ForwardStateStopped}
		if err != nil && rule.Enabled {
			status.State = ForwardStateError
			status.Error = err.Error()
		}
		statuses = append(statuses, status)
	}
	return statuses
}

// ListForwards returns current statuses for serverID (or all servers when serverID is empty).
func (m *ForwardManager) ListForwards(serverID string) []PortForwardStatus {
	sid := strings.TrimSpace(serverID)
	m.mu.Lock()
	defer m.mu.Unlock()

	out := make([]PortForwardStatus, 0)
	if sid != "" {
		if server := m.servers[sid]; server != nil && server.route != nil {
			for _, af := range server.route.entries {
				out = append(out, af.status())
			}
		}
	} else {
		for _, server := range m.servers {
			if server.route != nil {
				for _, af := range server.route.entries {
					out = append(out, af.status())
				}
			}
		}
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].RuleID < out[j].RuleID
	})
	return out
}
