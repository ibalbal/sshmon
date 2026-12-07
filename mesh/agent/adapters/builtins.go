// Package adapters wires the built-in official CLI AgentAdapter implementations
// into an agent.Registry without introducing third-party dependencies.
package adapters

import (
	"errors"
	"fmt"

	"sshmon/mesh/agent"
	"sshmon/mesh/agent/adapters/agy"
	"sshmon/mesh/agent/adapters/claude"
	"sshmon/mesh/agent/adapters/codex"
	"sshmon/mesh/agent/adapters/gemini"
	"sshmon/mesh/agent/adapters/opencode"
)

// RegisterBuiltins constructs and registers all five built-in Tier-1 official
// CLI adapters (claude, codex, gemini, agy, opencode) on reg. It validates
// construction and duplicate IDs before inserting so a pre-existing conflict
// does not leave partial registrations.
func RegisterBuiltins(reg *agent.Registry) error {
	if reg == nil {
		return errors.New("registry must not be nil")
	}

	specs := []struct {
		name  string
		build func() (agent.AgentAdapter, error)
	}{
		{name: "claude", build: func() (agent.AgentAdapter, error) { return claude.New() }},
		{name: "codex", build: func() (agent.AgentAdapter, error) { return codex.New() }},
		{name: "gemini", build: func() (agent.AgentAdapter, error) { return gemini.New() }},
		{name: "agy", build: func() (agent.AgentAdapter, error) { return agy.New() }},
		{name: "opencode", build: func() (agent.AgentAdapter, error) { return opencode.New() }},
	}

	built := make([]agent.AgentAdapter, 0, len(specs))
	for _, spec := range specs {
		a, err := spec.build()
		if err != nil {
			return fmt.Errorf("construct built-in adapter %q: %w", spec.name, err)
		}
		id := a.Manifest().ID
		if _, exists := reg.Get(id); exists {
			return fmt.Errorf("built-in adapter %q already registered", id)
		}
		built = append(built, a)
	}

	for _, a := range built {
		if err := reg.Register(a); err != nil {
			return fmt.Errorf("register built-in adapter %q: %w", a.Manifest().ID, err)
		}
	}
	return nil
}

// NewDefaultRegistry returns a new agent.Registry pre-populated with all five
// built-in official CLI adapters (claude, codex, gemini, agy, opencode).
func NewDefaultRegistry() (*agent.Registry, error) {
	reg := agent.NewRegistry()
	if err := RegisterBuiltins(reg); err != nil {
		return nil, err
	}
	return reg, nil
}
