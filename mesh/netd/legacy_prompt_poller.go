package netd

import (
	"cmp"
	"context"
	"maps"
	"strings"
	"sync"
	"time"

	"sshmon/mesh/conn"
)

// LegacyPromptPoller adapts conn.Broker.Subscribe() for legacy long-poll prompt endpoints.
// Delete together with /v1/ssh/prompts/poll (P1-03) and cbridge pollSSHPrompts (P1-05).
type LegacyPromptPoller struct {
	broker      *conn.Broker
	mu          sync.Mutex
	closed      bool
	delivered   map[string]bool
	closedCh    <-chan conn.PromptClosedEvent
	unsubClosed func()
}

// NewLegacyPromptPoller returns a poller subscribed to broker closed events.
func NewLegacyPromptPoller(broker *conn.Broker) *LegacyPromptPoller {
	p := &LegacyPromptPoller{broker: broker, delivered: make(map[string]bool)}
	if broker != nil {
		p.closedCh, p.unsubClosed = broker.SubscribeClosed()
	}
	return p
}

// Poll returns newly unclaimed prompts matching sessionID (empty matches all).
func (p *LegacyPromptPoller) Poll(ctx context.Context, sessionID string, timeout time.Duration) []conn.Prompt {
	out := []conn.Prompt{}
	if p == nil || p.broker == nil || !p.tryClaim("") {
		return out
	}
	ctx, sid := cmp.Or(ctx, context.Background()), strings.TrimSpace(sessionID)
	promptCh, unsub := p.broker.Subscribe()
	defer unsub()
	var timer *time.Timer
	for {
		var item conn.Prompt
		var ok bool
		select {
		case item, ok = <-promptCh:
		default:
			if len(out) > 0 || timeout <= 0 {
				return out
			}
			if timer == nil {
				timer = time.NewTimer(timeout)
				defer timer.Stop()
			}
			select {
			case <-ctx.Done():
				return out
			case <-timer.C:
				return out
			case item, ok = <-promptCh:
			}
		}
		if !ok {
			return out
		}
		if (sid == "" || item.SessionID == sid) && p.tryClaim(item.PromptID) {
			out = append(out, item)
		}
	}
}

// Close releases the closed-prompt subscription and clears delivered state.
func (p *LegacyPromptPoller) Close() {
	if p == nil {
		return
	}
	p.mu.Lock()
	unsub := p.unsubClosed
	p.closed, p.closedCh, p.unsubClosed = true, nil, nil
	clear(p.delivered)
	p.mu.Unlock()
	if unsub != nil {
		unsub()
	}
}

func (p *LegacyPromptPoller) tryClaim(id string) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return false
	}
	p.drainClosedLocked()
	if id == "" {
		return true
	}
	if p.delivered[id] || !p.livePromptIDsLocked()[id] {
		return false
	}
	p.delivered[id] = true
	return true
}
func (p *LegacyPromptPoller) drainClosedLocked() {
	for p.closedCh != nil {
		select {
		case ev, ok := <-p.closedCh:
			if ok {
				delete(p.delivered, ev.PromptID)
				continue
			}
			if p.unsubClosed != nil {
				p.unsubClosed()
			}
			p.closedCh, p.unsubClosed = p.broker.SubscribeClosed()
			live := p.livePromptIDsLocked()
			maps.DeleteFunc(p.delivered, func(id string, _ bool) bool { return !live[id] })
			return
		default:
			return
		}
	}
}
func (p *LegacyPromptPoller) livePromptIDsLocked() map[string]bool {
	snapCh, unsub := p.broker.Subscribe()
	defer unsub()
	live := make(map[string]bool)
	for {
		select {
		case item, ok := <-snapCh:
			if !ok {
				return live
			}
			live[item.PromptID] = true
		default:
			return live
		}
	}
}
