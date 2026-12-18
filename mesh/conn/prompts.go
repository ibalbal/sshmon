package conn

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"slices"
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
	answer   PromptAnswer
	material sshcore.CredentialResult
	err      error
}

type pendingPrompt struct {
	ctx      context.Context
	flight   *ProviderFlight
	key      ProviderKey
	requests []string
	data     []byte
	req      sshcore.CredentialRequest
	item     Prompt
	reply    chan promptReply
}

// Broker is the concrete in-process PromptBroker (and sshcore.PromptAsker).
type Broker struct {
	timeout   time.Duration
	closedCap int

	mu              sync.Mutex
	closed          bool
	pending         map[string]*pendingPrompt
	order           []string
	closedIDs       map[string]struct{}
	closedRing      []string
	closedHead      int
	providers       map[ProviderKey]*providerStream
	providerChanged chan struct{}
}

// NewPromptBroker creates a ready-to-use Broker with the supplied options.
func NewPromptBroker(opts ...PromptBrokerOption) *Broker {
	b := &Broker{
		timeout:   DefaultPromptTimeout,
		closedCap: DefaultPromptClosedHistory,
		providers: make(map[ProviderKey]*providerStream), pending: make(map[string]*pendingPrompt),
		closedIDs: make(map[string]struct{}),
	}
	for _, opt := range opts {
		if opt != nil {
			opt(b)
		}
	}
	return b
}

type flightContextKey struct{}

// WithProviderFlight binds callbacks that receive a context but cannot take
// a separate PromptAsker (including trust and notification callbacks).
func WithProviderFlight(ctx context.Context, f *ProviderFlight) context.Context {
	return context.WithValue(ctx, flightContextKey{}, f)
}

func (b *Broker) Ask(ctx context.Context, p Prompt) (PromptAnswer, error) {
	f, _ := ctx.Value(flightContextKey{}).(*ProviderFlight)
	if f == nil || f.b != b {
		return PromptAnswer{}, sshcore.ErrCredentialsRequired
	}
	return f.Ask(ctx, p)
}

func (b *Broker) Notify(ctx context.Context, p Prompt) {
	if f, _ := ctx.Value(flightContextKey{}).(*ProviderFlight); f != nil && f.b == b {
		f.Notify(ctx, p)
	}
}

func (b *Broker) Respond(string, PromptAnswer) error { return ErrWrongProvider }

func (f *ProviderFlight) ask(ctx context.Context, p Prompt, req sshcore.CredentialRequest) promptReply {
	b := f.b
	ctx, cancel := context.WithTimeout(ctx, b.timeout)
	defer cancel()
	p.PromptID = strings.TrimSpace(p.PromptID)
	if p.PromptID == "" {
		p.PromptID = generatePromptID()
	}
	pp := &pendingPrompt{item: clonePrompt(p), reply: make(chan promptReply, 1), ctx: ctx, flight: f, req: req}
	b.mu.Lock()
	switch {
	case b.closed || f.cancelled:
		b.mu.Unlock()
		return promptReply{err: sshcore.ErrPromptCancelled}
	case ctx.Err() != nil:
		b.mu.Unlock()
		return promptReply{err: ctx.Err()}
	case b.pending[p.PromptID] != nil || b.isClosedIDLocked(p.PromptID):
		b.mu.Unlock()
		return promptReply{err: ErrPromptAlreadyAnswered}
	case !f.deliverLocked(pp, true):
		f.undelivered = true
		b.mu.Unlock()
		return promptReply{err: sshcore.ErrCredentialsRequired}
	}
	b.mu.Unlock()
	select {
	case reply := <-pp.reply:
		return reply
	case <-ctx.Done():
		b.mu.Lock()
		defer b.mu.Unlock()
		select {
		case reply := <-pp.reply:
			return reply
		default:
		}
		err, reason := ctx.Err(), PromptClosedCancelled
		if err == context.DeadlineExceeded {
			err, reason = ErrPromptTimedOut, PromptClosedTimedOut
		}
		b.removePendingLocked(pp, reason)
		return promptReply{err: err}
	}
}

func (b *Broker) RespondFrom(key ProviderKey, id string, r PromptRespondRequest) error {
	id = strings.TrimSpace(id)
	b.mu.Lock()
	defer b.mu.Unlock()
	pp := b.pending[id]
	if pp != nil && (key != pp.key || b.providers[key] == nil) {
		return ErrWrongProvider
	}
	answer, err := r.ToPromptAnswer(id)
	if err != nil {
		return err
	}
	if pp == nil {
		if b.isClosedIDLocked(id) {
			return ErrPromptAlreadyAnswered
		}
		return ErrPromptNotFound
	}
	if pp.ctx.Err() != nil || pp.flight.finished || pp.flight.cancelled || (pp.flight.pinned && key != pp.flight.selected) {
		return ErrPromptNotFound
	}
	material, err := r.credential(pp.req.Need)
	if err != nil {
		return err
	}
	material.PromptID = id
	reply := promptReply{material: material, answer: answer}
	reason := PromptClosedAnswered
	if r.Result == sshcore.CredentialCancelled || answer.Reason == "cancelled" {
		reason = PromptClosedCancelled
		if r.Result == sshcore.CredentialCancelled {
			answer.Reason = "cancelled"
			reply.answer = answer
		}
	}
	if pp.req.Need == "" {
		switch r.Result {
		case sshcore.CredentialAvailable:
			reply.answer.Accepted = true
		case sshcore.CredentialStale:
			reply.err = sshcore.ErrConfigChanged
		case sshcore.CredentialUnavailable, sshcore.CredentialMissing:
			reply.err = sshcore.ErrCredentialsRequired
		case sshcore.CredentialCancelled:
			reply.err = sshcore.ErrPromptCancelled
		}
	}
	if reason == PromptClosedCancelled {
		pp.flight.cancelled = true
		for _, otherID := range slices.Clone(b.order) {
			other := b.pending[otherID]
			if other != pp && other.flight == pp.flight {
				b.resolvePendingLocked(other, promptReply{err: sshcore.ErrPromptCancelled}, PromptClosedCancelled)
			}
		}
	} else if (pp.req.Need != "" && r.Result == sshcore.CredentialAvailable) || answer.Secret != "" || len(answer.Answers) > 0 {
		pp.flight.selected = key
		pp.flight.pinned = true
		pp.flight.supplied[id] = key
		// Parallel factor requests cannot continue against another source.
		for _, otherID := range slices.Clone(b.order) {
			other := b.pending[otherID]
			if other.flight == pp.flight && other.key != key {
				b.reassignLocked(other)
			}
		}
	}
	b.resolvePendingLocked(pp, reply, reason)
	return nil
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
			b.resolvePendingLocked(pp, promptReply{err: sshcore.ErrPromptCancelled}, PromptClosedCancelled)
		}
	}
}

// CancelAccountProviders retires one generation, including pending prompts
// waiting for a disconnected provider to reconnect.
func (b *Broker) CancelAccountProviders(epoch, account string, generation uint64) {
	matches := func(key ProviderKey) bool {
		return key.Epoch == epoch && key.Account == account && key.Generation == generation
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	for _, pp := range b.pending {
		if matches(pp.key) {
			b.resolvePendingLocked(pp, promptReply{err: sshcore.ErrPromptCancelled}, PromptClosedCancelled)
		}
	}
	for key := range b.providers {
		if matches(key) {
			delete(b.providers, key)
		}
	}
}

// Close marks the broker closed, cancels all pending prompts (emitting PromptClosedCancelled),
// and unregisters all provider streams. Close is idempotent.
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
			b.resolvePendingLocked(pp, promptReply{err: sshcore.ErrPromptCancelled}, PromptClosedCancelled)
		}
	}
	b.order = nil
	clear(b.providers)
	if b.providerChanged != nil {
		close(b.providerChanged)
	}
}

func (b *Broker) resolvePendingLocked(pp *pendingPrompt, rep promptReply, reason PromptClosedReason) {
	b.removePendingLocked(pp, reason)
	pp.reply <- rep
}

func (b *Broker) removePendingLocked(pp *pendingPrompt, reason PromptClosedReason) {
	id := pp.item.PromptID
	delete(b.pending, id)
	b.removeOrderLocked(id)
	b.recordClosedLocked(id)
	data, _ := json.Marshal(PromptClosedEvent{PromptID: id, SessionID: pp.item.SessionID, Reason: reason})
	b.sendLocked(pp.key, SSEEventPromptClosed, data)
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
	if p.SignRequest != nil {
		sr := *p.SignRequest
		p.SignRequest = &sr
	}
	return p
}

func generatePromptID() string {
	var buf [16]byte
	if _, err := rand.Read(buf[:]); err == nil {
		return "pr-" + hex.EncodeToString(buf[:])
	}
	return fmt.Sprintf("pr-%016x%016x", uint64(time.Now().UnixNano()), promptFallbackSeq.Add(1))
}
