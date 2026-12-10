package conn

import "context"

type promptEventObserver struct {
	prompt func(Prompt, bool)
	closed func(PromptClosedEvent)
}

// ObservePromptEvents replays pending prompts and observes subsequent prompt
// opens and closures in order. Callbacks run under the broker lock and must
// return promptly without calling back into the broker. The return value stops
// observation. Either callback may be nil.
func (b *Broker) ObservePromptEvents(onPrompt func(Prompt, bool), onClosed func(PromptClosedEvent)) func() {
	if b == nil || (onPrompt == nil && onClosed == nil) {
		return func() {}
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed {
		return func() {}
	}
	if b.observers == nil {
		b.observers = make(map[uint64]promptEventObserver)
	}
	b.nextSubID++
	id := b.nextSubID
	b.observers[id] = promptEventObserver{prompt: onPrompt, closed: onClosed}
	if onPrompt != nil {
		for _, promptID := range b.order {
			onPrompt(clonePrompt(b.pending[promptID].item), true)
		}
	}
	return func() {
		b.mu.Lock()
		delete(b.observers, id)
		b.mu.Unlock()
	}
}

// Notify publishes a prompt-shaped notification without registering an answer.
func (b *Broker) Notify(ctx context.Context, p Prompt) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if !b.closed && ctx.Err() == nil {
		p.PromptID = generatePromptID()
		b.broadcastPromptLocked(p, false)
	}
}

func (b *Broker) broadcastPromptLocked(p Prompt, pending bool) {
	for _, observer := range b.observers {
		if observer.prompt != nil {
			observer.prompt(clonePrompt(p), pending)
		}
	}
}

func (b *Broker) broadcastClosedLocked(ev PromptClosedEvent) {
	for _, observer := range b.observers {
		if observer.closed != nil {
			observer.closed(ev)
		}
	}
}
