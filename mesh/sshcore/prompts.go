package sshcore

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"strings"
	"sync"
	"time"
)

const defaultPromptWaitTimeout = 2 * time.Minute

type pendingPrompt struct {
	item      PromptItem
	delivered bool
	reply     chan PromptResponse
}

// PromptBroker coordinates interactive SSH prompts (host keys, passphrases, passwords, and 2FA/OTP)
// between background SSH handshakes and UI callers via long-polling or direct callbacks.
type PromptBroker struct {
	mu            sync.Mutex
	cond          *sync.Cond
	pending       map[string]*pendingPrompt
	order         []string
	directHandler func(ctx context.Context, item PromptItem) (PromptResponse, error)
}

// NewPromptBroker creates a thread-safe PromptBroker.
func NewPromptBroker() *PromptBroker {
	b := &PromptBroker{
		pending: make(map[string]*pendingPrompt),
	}
	b.cond = sync.NewCond(&b.mu)
	return b
}

// NewCallbackPromptBroker creates a PromptBroker backed by an in-process synchronous callback.
func NewCallbackPromptBroker(fn func(ctx context.Context, item PromptItem) (PromptResponse, error)) *PromptBroker {
	b := NewPromptBroker()
	b.directHandler = fn
	return b
}

func randomHexToken(nBytes int) string {
	buf := make([]byte, nBytes)
	if _, err := rand.Read(buf); err == nil {
		return hex.EncodeToString(buf)
	}
	return fmt.Sprintf("p-%d", time.Now().UnixNano())
}

// Ask posts a prompt item and blocks until answered via Respond, cancelled via ctx, or timed out.
func (b *PromptBroker) Ask(ctx context.Context, item PromptItem) (PromptResponse, error) {
	if b == nil {
		return PromptResponse{}, ErrPromptCancelled
	}
	if strings.TrimSpace(item.PromptID) == "" {
		item.PromptID = "pr-" + randomHexToken(16)
	}
	if b.directHandler != nil {
		return b.directHandler(ctx, item)
	}

	pp := &pendingPrompt{
		item:  item,
		reply: make(chan PromptResponse, 1),
	}

	b.mu.Lock()
	b.pending[item.PromptID] = pp
	b.order = append(b.order, item.PromptID)
	b.cond.Broadcast()
	b.mu.Unlock()

	defer func() {
		b.mu.Lock()
		delete(b.pending, item.PromptID)
		b.removeOrderLocked(item.PromptID)
		b.cond.Broadcast()
		b.mu.Unlock()
	}()

	timer := time.NewTimer(defaultPromptWaitTimeout)
	defer timer.Stop()

	select {
	case <-ctx.Done():
		return PromptResponse{PromptID: item.PromptID, Accepted: false}, ctx.Err()
	case <-timer.C:
		return PromptResponse{PromptID: item.PromptID, Accepted: false}, ErrPromptTimedOut
	case resp := <-pp.reply:
		return resp, nil
	}
}

// Poll waits up to timeout for undelivered prompts matching sessionID (or all sessions if empty).
func (b *PromptBroker) Poll(ctx context.Context, sessionID string, timeout time.Duration) []PromptItem {
	if b == nil {
		return []PromptItem{}
	}
	sessionID = strings.TrimSpace(sessionID)
	if timeout < 0 {
		timeout = 0
	}
	if timeout > 30*time.Second {
		timeout = 30 * time.Second
	}

	deadline := time.Now().Add(timeout)

	stopWake := make(chan struct{})
	defer close(stopWake)
	if ctx != nil {
		go func() {
			select {
			case <-ctx.Done():
				b.mu.Lock()
				b.cond.Broadcast()
				b.mu.Unlock()
			case <-stopWake:
			}
		}()
	}

	b.mu.Lock()
	defer b.mu.Unlock()

	for {
		out := b.collectUndeliveredLocked(sessionID)
		if len(out) > 0 {
			return out
		}
		if ctx != nil && ctx.Err() != nil {
			return []PromptItem{}
		}
		rem := time.Until(deadline)
		if rem <= 0 {
			return []PromptItem{}
		}
		timer := time.AfterFunc(rem, func() {
			b.mu.Lock()
			b.cond.Broadcast()
			b.mu.Unlock()
		})
		b.cond.Wait()
		timer.Stop()
	}
}

func (b *PromptBroker) collectUndeliveredLocked(sessionID string) []PromptItem {
	var out []PromptItem
	for _, id := range b.order {
		pp, ok := b.pending[id]
		if !ok || pp.delivered {
			continue
		}
		if sessionID != "" && pp.item.SessionID != sessionID {
			continue
		}
		pp.delivered = true
		out = append(out, pp.item)
	}
	if out == nil {
		return []PromptItem{}
	}
	return out
}

// Respond resolves a pending prompt by PromptID. Returns true if the prompt was waiting.
func (b *PromptBroker) Respond(resp PromptResponse) bool {
	if b == nil {
		return false
	}
	pid := strings.TrimSpace(resp.PromptID)
	if pid == "" {
		return false
	}
	b.mu.Lock()
	pp, ok := b.pending[pid]
	if ok {
		delete(b.pending, pid)
		b.removeOrderLocked(pid)
	}
	b.cond.Broadcast()
	b.mu.Unlock()
	if !ok {
		return false
	}
	select {
	case pp.reply <- resp:
		return true
	default:
		return false
	}
}

// CancelSession rejects all pending prompts belonging to sessionID immediately.
func (b *PromptBroker) CancelSession(sessionID string) {
	if b == nil {
		return
	}
	sessionID = strings.TrimSpace(sessionID)
	if sessionID == "" {
		return
	}
	b.mu.Lock()
	var cancelled []*pendingPrompt
	for id, pp := range b.pending {
		if pp.item.SessionID == sessionID {
			cancelled = append(cancelled, pp)
			delete(b.pending, id)
			b.removeOrderLocked(id)
		}
	}
	b.cond.Broadcast()
	b.mu.Unlock()

	for _, pp := range cancelled {
		select {
		case pp.reply <- PromptResponse{PromptID: pp.item.PromptID, Accepted: false}:
		default:
		}
	}
}

func (b *PromptBroker) removeOrderLocked(id string) {
	for i, existing := range b.order {
		if existing == id {
			b.order = append(b.order[:i], b.order[i+1:]...)
			return
		}
	}
}
