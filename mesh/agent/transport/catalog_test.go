package transport

import (
	"context"
	"fmt"
	"testing"
	"time"
)

type slowMockRunner struct {
	delays map[string]time.Duration
}

func (s slowMockRunner) LookPath(file string) (string, error) {
	return "/fake/bin/" + file, nil
}

func (s slowMockRunner) Run(ctx context.Context, name string, _ ...string) ([]byte, []byte, error) {
	deadline, hasDeadline := ctx.Deadline()
	if !hasDeadline {
		return nil, nil, fmt.Errorf("missing per-spec timeout deadline for %s", name)
	}
	if remaining := time.Until(deadline); remaining > DefaultTransportProbeTimeout+250*time.Millisecond {
		return nil, nil, fmt.Errorf("per-spec deadline too large (%v) for %s", remaining, name)
	}
	delay := s.delays[name]
	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return nil, nil, ctx.Err()
	case <-timer.C:
		return []byte(name + " 1.2.3\n"), nil, nil
	}
}

func TestCatalogTransportsParallelAndDeterministicOrder(t *testing.T) {
	// Staggered ~150ms delays (sum = 770ms serially); parallel execution finishes well under 500ms.
	runner := slowMockRunner{
		delays: map[string]time.Duration{
			"/fake/bin/agy":      170 * time.Millisecond,
			"/fake/bin/gemini":   140 * time.Millisecond,
			"/fake/bin/opencode": 160 * time.Millisecond,
			"/fake/bin/codex":    150 * time.Millisecond,
			"/fake/bin/claude":   150 * time.Millisecond,
		},
	}

	start := time.Now()
	caps := CatalogTransports(context.Background(), runner)
	elapsed := time.Since(start)

	if elapsed >= 500*time.Millisecond {
		t.Fatalf("expected parallel probing (< 500ms for 5x~150ms), took %v", elapsed)
	}

	wantOrder := []string{"agy", "gemini", "opencode", "codex", "claude"}
	if len(caps) != len(wantOrder) {
		t.Fatalf("got %d capabilities, want %d", len(caps), len(wantOrder))
	}
	for i, wantID := range wantOrder {
		if caps[i].AdapterID != wantID {
			t.Fatalf("caps[%d].AdapterID = %q, want %q", i, caps[i].AdapterID, wantID)
		}
		if !caps[i].Available {
			t.Fatalf("expected caps[%d] (%s) available, notes=%q", i, wantID, caps[i].Notes)
		}
	}
}
