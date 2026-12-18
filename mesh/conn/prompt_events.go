package conn

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"time"

	"sshmon/mesh/sshcore"
)

var ErrWrongProvider = errors.New("prompt belongs to another provider")

type ProviderKey struct {
	Epoch, Account, Instance string
	Generation               uint64
}

type providerStream struct {
	send func(SSEEventType, []byte) bool
}

// RegisterProvider replaces only the matching stream. send runs under the
// broker lock and must enqueue without blocking or re-entering the broker.
func (b *Broker) RegisterProvider(key ProviderKey, send func(SSEEventType, []byte) bool) (func(), error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed || key.Epoch == "" || key.Account == "" || strings.TrimSpace(key.Instance) == "" || send == nil {
		return nil, ErrWrongProvider
	}
	stream := &providerStream{send}
	b.providers[key] = stream
	for _, id := range b.order {
		pp := b.pending[id]
		if pp.key == key && pp.ctx.Err() == nil && !b.sendLocked(key, SSEEventPrompt, pp.data) {
			return nil, sshcore.ErrCredentialsRequired
		}
	}
	if b.providerChanged != nil {
		close(b.providerChanged)
		b.providerChanged = nil
	}
	return func() {
		b.mu.Lock()
		defer b.mu.Unlock()
		if b.providers[key] == stream {
			delete(b.providers, key)
			// A disconnected stream cannot answer. Transfer to a live participant
			// when possible. Already delivered prompts otherwise remain replayable
			// only to this key, within their original deadline.
			for _, id := range slices.Clone(b.order) {
				pp := b.pending[id]
				if pp.key == key && !pp.flight.pinned && pp.flight.hasAlternativeLocked(key) {
					b.reassignLocked(pp)
				}
			}
		}
	}, nil
}

func (b *Broker) sendLocked(key ProviderKey, kind SSEEventType, data []byte) bool {
	stream := b.providers[key]
	if stream == nil {
		return false
	}
	if stream.send(kind, slices.Clone(data)) {
		return true
	}
	delete(b.providers, key)
	return false
}

type providerParticipant struct {
	key     ProviderKey
	request string
}

// ProviderFlight is shared by the participants of one authentication attempt.
// Only opaque IDs survive a reply. No secret is retained for authResult.
type ProviderFlight struct {
	b                *Broker
	flight, attempt  string
	participants     []*providerParticipant
	domain, selected ProviderKey
	cancelled        bool
	pinned, finished bool
	undelivered      bool
	supplied         map[string]ProviderKey
}

func (b *Broker) NewProviderFlight(flight, attempt string) *ProviderFlight {
	return &ProviderFlight{b: b, flight: flight, attempt: attempt, supplied: make(map[string]ProviderKey)}
}

// Join in initiation order. Leaving synchronously revokes the departing
// participant's right to answer outstanding prompts.
func (f *ProviderFlight) Join(key ProviderKey, request string) func() {
	b := f.b
	b.mu.Lock()
	defer b.mu.Unlock()
	if f.finished || request == "" || key.Instance == "" {
		return func() {}
	}
	if f.domain == (ProviderKey{}) {
		f.domain = key
	} else {
		first := f.domain
		if first.Account != key.Account || first.Generation != key.Generation || first.Epoch != key.Epoch {
			return func() {}
		}
	}
	p := &providerParticipant{key, request}
	f.participants = append(f.participants, p)
	if !f.pinned && b.providers[key] != nil {
		for _, id := range slices.Clone(b.order) {
			pp := b.pending[id]
			if pp.flight == f && b.providers[pp.key] == nil {
				b.reassignLocked(pp)
			}
		}
	}
	return func() {
		b.mu.Lock()
		defer b.mu.Unlock()
		i := slices.Index(f.participants, p)
		if i < 0 {
			return
		}
		f.participants = slices.Delete(f.participants, i, i+1)
		for _, id := range slices.Clone(b.order) {
			pp := b.pending[id]
			if pp.flight != f || pp.key != key || !slices.Contains(pp.requests, request) {
				continue
			}
			b.reassignLocked(pp)
		}
	}
}

func (f *ProviderFlight) hasAlternativeLocked(key ProviderKey) bool {
	for _, p := range f.participants {
		if p.key != key && f.b.providers[p.key] != nil {
			return true
		}
	}
	return false
}

func (b *Broker) reassignLocked(pp *pendingPrompt) {
	b.removePendingLocked(pp, PromptClosedCancelled)
	pp.item.PromptID = generatePromptID()
	if !pp.flight.deliverLocked(pp, true) {
		pp.reply <- promptReply{err: sshcore.ErrCredentialsRequired}
	}
}

func (f *ProviderFlight) deliverLocked(pp *pendingPrompt, pending bool) bool {
	b := f.b
	if f.finished || f.cancelled || pp.ctx.Err() != nil || f.flight == "" || f.attempt == "" {
		return false
	}
	for _, p := range f.participants {
		if (f.pinned && p.key != f.selected) || b.providers[p.key] == nil {
			continue
		}
		var ids []string
		for _, other := range f.participants {
			if other.key == p.key {
				ids = append(ids, other.request)
			}
		}
		data, err := pp.payload(ids)
		if err != nil {
			return false
		}
		if !b.sendLocked(p.key, SSEEventPrompt, data) {
			continue
		}
		f.selected = p.key
		pp.key, pp.requests, pp.data = p.key, ids, data
		if pending {
			id := pp.item.PromptID
			b.pending[id] = pp
			b.order = append(b.order, id)
		}
		return true
	}
	return false
}

func (pp *pendingPrompt) payload(ids []string) ([]byte, error) {
	fields := map[string]any{}
	if pp.req.Need != "" {
		r := pp.req
		fields["promptId"], fields["kind"], fields["serverId"] = pp.item.PromptID, "credential", r.ServerID
		fields["endpoint"] = ProviderEndpoint{r.Index, r.Role, r.RecordID, r.Host, r.Port, r.Username}
		fields["credentialRevision"], fields["need"] = r.CredentialRevision, []sshcore.CredentialNeed{r.Need}
	} else {
		data, err := json.Marshal(pp.item)
		if err != nil {
			return nil, err
		}
		var raw map[string]json.RawMessage
		if err = json.Unmarshal(data, &raw); err != nil {
			return nil, err
		}
		for k, v := range raw {
			fields[k] = v
		}
	}
	fields["flightId"], fields["attemptId"], fields["requestIds"] = pp.flight.flight, pp.flight.attempt, ids
	return json.Marshal(fields)
}

func (f *ProviderFlight) Credential(ctx context.Context, r sshcore.CredentialRequest) (sshcore.CredentialResult, error) {
	if r.Need == "" {
		return sshcore.CredentialResult{}, sshcore.ErrInvalidRequest
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	reply := f.ask(ctx, Prompt{Kind: "credential"}, r)
	return reply.material, reply.err
}

func (f *ProviderFlight) Ask(ctx context.Context, p Prompt) (PromptAnswer, error) {
	reply := f.ask(ctx, p, sshcore.CredentialRequest{})
	return reply.answer, reply.err
}

func (f *ProviderFlight) Notify(ctx context.Context, p Prompt) {
	f.b.mu.Lock()
	defer f.b.mu.Unlock()
	p.PromptID = generatePromptID()
	f.deliverLocked(&pendingPrompt{flight: f, ctx: ctx, item: p}, false)
}

// Respond is unavailable to the asking side of PromptBroker.
func (f *ProviderFlight) Respond(string, PromptAnswer) error { return ErrWrongProvider }

// Authenticated is called only for a fresh successful handshake.
func (f *ProviderFlight) Authenticated(results []sshcore.EndpointAuthResult) {
	b := f.b
	b.mu.Lock()
	defer b.mu.Unlock()
	if f.finished || f.cancelled {
		return
	}
	f.finished = true
	byProvider := make(map[ProviderKey][]AuthResultEndpoint)
	for _, r := range results {
		if key, ok := f.supplied[r.PromptID]; ok {
			byProvider[key] = append(byProvider[key], AuthResultEndpoint{r.Index, r.PromptID, r.PasswordAccepted})
			delete(f.supplied, r.PromptID)
		}
	}
	f.supplied = nil
	for key, endpoints := range byProvider {
		data, _ := json.Marshal(AuthResult{FlightID: f.flight, AttemptID: f.attempt, Endpoints: endpoints})
		b.sendLocked(key, SSEEventAuthResult, data)
	}
}

// HasProvider distinguishes an app instance from an unregistered local caller.
func (b *Broker) HasProvider(key ProviderKey) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.providers[key] != nil
}

// Undelivered distinguishes an absent provider from an explicit refusal.
func (f *ProviderFlight) Undelivered() bool {
	f.b.mu.Lock()
	defer f.b.mu.Unlock()
	return f.undelivered
}

// ProviderReady checks and subscribes under the registration lock so a
// returning SSE stream cannot be missed while the failed dial unwinds.
func (b *Broker) ProviderReady(key ProviderKey) (bool, <-chan struct{}) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed {
		return false, nil
	}
	if b.providers[key] != nil {
		return true, nil
	}
	if b.providerChanged == nil {
		b.providerChanged = make(chan struct{})
	}
	return false, b.providerChanged
}
