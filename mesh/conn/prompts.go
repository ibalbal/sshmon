package conn

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"sshmon/mesh/sshcore"
)

// DefaultPromptClosedHistory bounds the FIFO ring of recently closed prompt IDs
// so duplicate Respond calls return ErrPromptAlreadyAnswered without unbounded growth.
const DefaultPromptClosedHistory = 1024

var (
	_ PromptBroker        = (*Broker)(nil)
	_ sshcore.PromptAsker = (*Broker)(nil)
)

var promptFallbackSeq atomic.Uint64

// PromptBrokerOption configures a Broker created by NewPromptBroker.
type PromptBrokerOption func(*Broker)

// WithPromptTimeout overrides DefaultPromptTimeout when d > 0.
func WithPromptTimeout(d time.Duration) PromptBrokerOption {
	return func(b *Broker) {
		if d > 0 {
			b.timeout = d
		}
	}
}

// WithClosedHistory overrides DefaultPromptClosedHistory when capacity > 0.
func WithClosedHistory(capacity int) PromptBrokerOption {
	return func(b *Broker) {
		if capacity > 0 {
			b.closedCap = capacity
		}
	}
}

type promptReply struct {
	answer    PromptAnswer
	cancelled bool
}

type pendingPrompt struct {
	item  Prompt
	reply chan promptReply
}

// Broker is the concrete in-process PromptBroker (and sshcore.PromptAsker).
// It broadcasts prompt events in order, replays pending prompts to new
// observers, and emits exactly one PromptClosedEvent per registered Ask.
type Broker struct {
	timeout   time.Duration
	closedCap int

	mu         sync.Mutex
	closed     bool
	pending    map[string]*pendingPrompt
	order      []string
	closedIDs  map[string]struct{}
	closedRing []string
	closedHead int
	observers  map[uint64]promptEventObserver
	nextSubID  uint64
}

// NewPromptBroker creates a ready-to-use Broker with the supplied options.
func NewPromptBroker(opts ...PromptBrokerOption) *Broker {
	b := &Broker{
		timeout:   DefaultPromptTimeout,
		closedCap: DefaultPromptClosedHistory,
		pending:   make(map[string]*pendingPrompt),
		closedIDs: make(map[string]struct{}),
	}
	for _, opt := range opts {
		if opt != nil {
			opt(b)
		}
	}
	return b
}

// Ask registers p, broadcasts a deep clone to every observer, and blocks
// until answered via Respond, cancelled via CancelSession/Close/ctx, or timed out.
func (b *Broker) Ask(ctx context.Context, p Prompt) (PromptAnswer, error) {
	if b == nil {
		return PromptAnswer{}, sshcore.ErrPromptCancelled
	}
	if ctx == nil {
		ctx = context.Background()
	}

	trimmedID := strings.TrimSpace(p.PromptID)
	autoID := trimmedID == ""
	if autoID {
		trimmedID = generatePromptID()
	}
	stored := clonePrompt(p)
	stored.PromptID = trimmedID
	pp := &pendingPrompt{reply: make(chan promptReply, 1)}

	b.mu.Lock()
	if b.closed {
		b.mu.Unlock()
		return PromptAnswer{}, sshcore.ErrPromptCancelled
	}
	if err := ctx.Err(); err != nil {
		b.mu.Unlock()
		return PromptAnswer{}, err
	}
	if autoID {
		for b.pending[stored.PromptID] != nil {
			stored.PromptID = generatePromptID()
		}
	} else if existing, dup := b.pending[stored.PromptID]; dup {
		b.resolvePendingLocked(stored.PromptID, existing, promptReply{cancelled: true}, PromptClosedCancelled)
	}
	id := stored.PromptID
	pp.item = stored
	b.pending[id] = pp
	b.order = append(b.order, id)
	b.broadcastPromptLocked(stored, true)
	b.mu.Unlock()

	timer := time.NewTimer(b.timeout)
	defer timer.Stop()

	select {
	case res := <-pp.reply:
		return unwrapPromptReply(res)
	case <-timer.C:
		if res, resolved := b.expirePending(id, pp, PromptClosedTimedOut); resolved {
			return unwrapPromptReply(res)
		}
		return PromptAnswer{}, ErrPromptTimedOut
	case <-ctx.Done():
		if res, resolved := b.expirePending(id, pp, PromptClosedCancelled); resolved {
			return unwrapPromptReply(res)
		}
		return PromptAnswer{}, ctx.Err()
	}
}

// Respond validates and delivers an answer for the pending prompt identified by id.
func (b *Broker) Respond(id string, a PromptAnswer) error {
	pid := strings.TrimSpace(id)
	if pid == "" {
		return fmt.Errorf("%w: empty prompt id", ErrPromptIDMismatch)
	}
	if bodyID := strings.TrimSpace(a.PromptID); bodyID != "" && bodyID != pid {
		return fmt.Errorf("%w: body %q != path %q", ErrPromptIDMismatch, bodyID, pid)
	}
	reason := strings.TrimSpace(a.Reason)
	if reason != "" && reason != "cancelled" {
		return fmt.Errorf("%w: %q", ErrInvalidPromptReason, a.Reason)
	}
	if b == nil {
		return ErrPromptNotFound
	}

	normalized := clonePromptAnswer(a)
	normalized.PromptID = pid
	normalized.Reason = reason
	closedReason := PromptClosedAnswered
	if !normalized.Accepted && reason == "cancelled" {
		closedReason = PromptClosedCancelled
	}

	b.mu.Lock()
	defer b.mu.Unlock()
	if pp, ok := b.pending[pid]; ok {
		b.resolvePendingLocked(pid, pp, promptReply{answer: normalized}, closedReason)
		return nil
	}
	if b.isClosedIDLocked(pid) {
		return ErrPromptAlreadyAnswered
	}
	return ErrPromptNotFound
}

// CancelSession cancels every pending prompt belonging to sessionID.
// Empty or whitespace-only session IDs are ignored.
func (b *Broker) CancelSession(sessionID string) {
	if b == nil {
		return
	}
	sid := strings.TrimSpace(sessionID)
	if sid == "" {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	var matched []string
	for _, id := range b.order {
		if pp, ok := b.pending[id]; ok && pp.item.SessionID == sid {
			matched = append(matched, id)
		}
	}
	for _, id := range matched {
		if pp, ok := b.pending[id]; ok {
			b.resolvePendingLocked(id, pp, promptReply{cancelled: true}, PromptClosedCancelled)
		}
	}
}

// Close marks the broker closed, cancels all pending prompts (emitting PromptClosedCancelled),
// and closes every observer channel. Close is idempotent.
func (b *Broker) Close() {
	if b == nil {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed {
		return
	}
	b.closed = true
	ids := append([]string(nil), b.order...)
	for _, id := range ids {
		if pp, ok := b.pending[id]; ok {
			b.resolvePendingLocked(id, pp, promptReply{cancelled: true}, PromptClosedCancelled)
		}
	}
	b.order = nil
	clear(b.observers)
}

func (b *Broker) expirePending(id string, pp *pendingPrompt, reason PromptClosedReason) (promptReply, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if cur, ok := b.pending[id]; ok && cur == pp {
		delete(b.pending, id)
		b.removeOrderLocked(id)
		b.recordClosedLocked(id)
		b.broadcastClosedLocked(PromptClosedEvent{
			PromptID:  pp.item.PromptID,
			SessionID: pp.item.SessionID,
			Reason:    reason,
		})
		return promptReply{}, false
	}
	select {
	case res := <-pp.reply:
		return res, true
	default:
		return promptReply{}, false
	}
}

func (b *Broker) resolvePendingLocked(id string, pp *pendingPrompt, rep promptReply, reason PromptClosedReason) {
	delete(b.pending, id)
	b.removeOrderLocked(id)
	b.recordClosedLocked(id)
	b.broadcastClosedLocked(PromptClosedEvent{
		PromptID:  pp.item.PromptID,
		SessionID: pp.item.SessionID,
		Reason:    reason,
	})
	select {
	case pp.reply <- rep:
	default:
	}
}

func (b *Broker) removeOrderLocked(id string) {
	for i, existing := range b.order {
		if existing == id {
			copy(b.order[i:], b.order[i+1:])
			b.order[len(b.order)-1] = ""
			b.order = b.order[:len(b.order)-1]
			return
		}
	}
}

func (b *Broker) recordClosedLocked(id string) {
	if b.closedCap <= 0 || id == "" {
		return
	}
	if _, exists := b.closedIDs[id]; exists {
		return
	}
	if len(b.closedRing) < b.closedCap {
		b.closedRing = append(b.closedRing, id)
	} else {
		evicted := b.closedRing[b.closedHead]
		delete(b.closedIDs, evicted)
		b.closedRing[b.closedHead] = id
		b.closedHead = (b.closedHead + 1) % b.closedCap
	}
	b.closedIDs[id] = struct{}{}
}

func (b *Broker) isClosedIDLocked(id string) bool {
	_, ok := b.closedIDs[id]
	return ok
}

func unwrapPromptReply(res promptReply) (PromptAnswer, error) {
	if res.cancelled {
		return PromptAnswer{}, sshcore.ErrPromptCancelled
	}
	return clonePromptAnswer(res.answer), nil
}

func clonePrompt(p Prompt) Prompt {
	if p.JumpHop != nil {
		hop := *p.JumpHop
		p.JumpHop = &hop
	}
	if p.Questions != nil {
		qs := make([]sshcore.PromptQuestion, len(p.Questions))
		copy(qs, p.Questions)
		p.Questions = qs
	}
	return p
}

func clonePromptAnswer(a PromptAnswer) PromptAnswer {
	if a.Answers != nil {
		ans := make([]string, len(a.Answers))
		copy(ans, a.Answers)
		a.Answers = ans
	}
	return a
}

func generatePromptID() string {
	var buf [16]byte
	if _, err := rand.Read(buf[:]); err == nil {
		return "pr-" + hex.EncodeToString(buf[:])
	}
	return fmt.Sprintf("pr-%016x%016x", uint64(time.Now().UnixNano()), promptFallbackSeq.Add(1))
}
