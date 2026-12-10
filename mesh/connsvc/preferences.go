package connsvc

import (
	"context"
	"maps"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

const preferencesFile = "conn_preferences.json"

type preferenceStore struct {
	path    string
	current atomic.Pointer[conn.Preferences] // Immutable snapshots; readers never wait on disk.

	// Independent of Service.mu, Lifecycle, and the event hub. This lock serializes
	// file replacement, snapshot publication, and observer delivery in commit order.
	writeMu   sync.Mutex
	observers map[uint64]func(conn.Preferences)
	nextID    uint64
}

func newPreferenceStore(stateDir string, bypassSupported bool) (*preferenceStore, error) {
	s := &preferenceStore{observers: make(map[uint64]func(conn.Preferences))}
	prefs := conn.Preferences{
		BypassTUN: bypassSupported, BypassTUNSupported: bypassSupported,
		PerHost: make(map[string]proto.BypassOverride),
	}
	if stateDir != "" {
		s.path = filepath.Join(stateDir, preferencesFile)
		if err := loadConnectionPreferences(s.path, &prefs); err != nil {
			return nil, err
		}
	}
	s.current.Store(&prefs)
	return s, nil
}

// Preferences returns a detached snapshot of the current connection preferences.
func (s *Service) Preferences() conn.Preferences {
	return clonePreferences(*s.prefs.current.Load())
}

// OnPreferencesChanged reports the current snapshot immediately and reports changes
// in commit order. The returned cancel waits for any in-progress call to fn. fn may
// read Preferences and must return before updating preferences or changing subscriptions.
func (s *Service) OnPreferencesChanged(fn func(conn.Preferences)) (cancel func()) {
	store := s.prefs
	store.writeMu.Lock()
	defer store.writeMu.Unlock()
	store.nextID++
	id := store.nextID
	store.observers[id] = fn
	fn(s.Preferences())
	return func() {
		store.writeMu.Lock()
		delete(store.observers, id)
		store.writeMu.Unlock()
	}
}

func (s *preferenceStore) update(ctx context.Context, prefs conn.Preferences) (conn.Preferences, error) {
	hosts, err := normalizePreferenceHosts(prefs.PerHost)
	if err != nil {
		return conn.Preferences{}, err
	}
	prefs.PerHost = hosts
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	if err := ctx.Err(); err != nil {
		return conn.Preferences{}, err
	}
	prev := s.current.Load()
	prefs.BypassTUNSupported = prev.BypassTUNSupported
	if s.path != "" {
		if err := writeConnectionPreferences(s.path, prefs); err != nil {
			return conn.Preferences{}, err
		}
	}
	s.current.Store(&prefs)
	if prev.BypassTUN != prefs.BypassTUN || !maps.Equal(prev.PerHost, prefs.PerHost) {
		for _, fn := range s.observers {
			fn(clonePreferences(prefs))
		}
	}
	return clonePreferences(prefs), nil
}

func normalizePreferenceHosts(hosts map[string]proto.BypassOverride) (map[string]proto.BypassOverride, error) {
	result := make(map[string]proto.BypassOverride, len(hosts))
	for rawID, override := range hosts {
		id := strings.TrimSpace(rawID)
		if id == "" {
			return nil, invalidRequest("perHost serverId must not be empty")
		}
		if _, exists := result[id]; exists {
			return nil, invalidRequest("perHost serverIds must be distinct")
		}
		if !override.Valid() {
			return nil, invalidRequest("invalid perHost bypass override")
		}
		result[id] = override.Effective()
	}
	return result, nil
}

func clonePreferences(prefs conn.Preferences) conn.Preferences {
	prefs.PerHost = maps.Clone(prefs.PerHost)
	return prefs
}
