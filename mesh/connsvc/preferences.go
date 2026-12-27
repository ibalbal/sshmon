package connsvc

import (
	"context"
	"fmt"
	"maps"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"

	"sshmon/mesh/conn"
	"sshmon/mesh/conn/bypass"
	"sshmon/mesh/proto"
)

const preferencesFile = "conn_preferences.json"

type preferenceStore struct {
	path           string
	caps           conn.PlatformCaps
	current        atomic.Pointer[conn.Preferences]      // Immutable snapshots; readers never wait on disk.
	egressSnap     atomic.Pointer[bypass.PolicySnapshot] // Immutable egress snapshot for zero-copy hot-path reads.
	readOnlyFuture bool
	futureVersion  int

	// Independent of Service.mu, Lifecycle, and the event hub. This lock serializes
	// file replacement, snapshot publication, and observer delivery in commit order.
	writeMu   sync.Mutex
	observers map[uint64]func(conn.Preferences)
	nextID    uint64
}

type preferencesPatch struct {
	BypassTUN              bool
	PerHost                map[string]proto.BypassOverride
	MeshBypassTUN          *bool
	StrictEgress           *bool
	AllowPublicDNSFallback *bool
}

func newPreferenceStore(stateDir string, caps conn.PlatformCaps) (*preferenceStore, error) {
	s := &preferenceStore{
		caps:      caps,
		observers: make(map[uint64]func(conn.Preferences)),
	}
	// HARD-P0-5: Desktop default BypassTUN is false (directOS); all opt-in bypass/DNS
	// flags default to false and require explicit user opt-in.
	prefs := conn.Preferences{
		BypassTUN:              false,
		BypassTUNSupported:     caps.BypassTUN,
		PerHost:                make(map[string]proto.BypassOverride),
		MeshBypassTUN:          false,
		StrictEgress:           false,
		AllowPublicDNSFallback: false,
	}
	if stateDir != "" {
		s.path = filepath.Join(stateDir, preferencesFile)
		readOnly, futureVer, err := loadConnectionPreferences(s.path, &prefs)
		if err != nil {
			return nil, err
		}
		s.readOnlyFuture = readOnly
		s.futureVersion = futureVer
	}
	s.publishLocked(prefs)
	return s, nil
}

func (s *preferenceStore) publishLocked(prefs conn.Preferences) {
	stored := clonePreferences(prefs)
	snap := conn.EgressPolicySnapshot(s.caps, stored)
	s.egressSnap.Store(&snap)
	s.current.Store(&stored)
}

func (s *preferenceStore) egressSnapshot() bypass.PolicySnapshot {
	if snap := s.egressSnap.Load(); snap != nil {
		return *snap
	}
	return bypass.PolicySnapshot{}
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
	meshBypass := prefs.MeshBypassTUN
	strict := prefs.StrictEgress
	pubDNS := prefs.AllowPublicDNSFallback
	return s.applyPatch(ctx, preferencesPatch{
		BypassTUN:              prefs.BypassTUN,
		PerHost:                prefs.PerHost,
		MeshBypassTUN:          &meshBypass,
		StrictEgress:           &strict,
		AllowPublicDNSFallback: &pubDNS,
	})
}

func (s *preferenceStore) applyPatch(ctx context.Context, patch preferencesPatch) (conn.Preferences, error) {
	hosts, err := normalizePreferenceHosts(patch.PerHost)
	if err != nil {
		return conn.Preferences{}, err
	}
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	if err := ctx.Err(); err != nil {
		return conn.Preferences{}, err
	}
	if s.readOnlyFuture {
		return conn.Preferences{}, conn.APIError{
			Code:    conn.ErrCodePolicyDenied,
			Message: fmt.Sprintf("connection preferences file uses newer schemaVersion %d (supported: %d); refusing overwrite", s.futureVersion, preferencesSchemaVersion),
		}
	}
	prev := *s.current.Load()
	next := conn.Preferences{
		BypassTUN:              patch.BypassTUN,
		PerHost:                hosts,
		BypassTUNSupported:     prev.BypassTUNSupported,
		MeshBypassTUN:          prev.MeshBypassTUN,
		StrictEgress:           prev.StrictEgress,
		AllowPublicDNSFallback: prev.AllowPublicDNSFallback,
	}
	if patch.MeshBypassTUN != nil {
		next.MeshBypassTUN = *patch.MeshBypassTUN
	}
	if patch.StrictEgress != nil {
		next.StrictEgress = *patch.StrictEgress
	}
	if patch.AllowPublicDNSFallback != nil {
		next.AllowPublicDNSFallback = *patch.AllowPublicDNSFallback
	}
	if s.path != "" {
		if err := writeConnectionPreferences(s.path, next); err != nil {
			return conn.Preferences{}, err
		}
	}
	s.publishLocked(next)
	if preferencesChanged(prev, next) {
		for _, fn := range s.observers {
			fn(clonePreferences(next))
		}
	}
	return clonePreferences(next), nil
}

func preferencesChanged(a, b conn.Preferences) bool {
	return a.BypassTUN != b.BypassTUN ||
		a.MeshBypassTUN != b.MeshBypassTUN ||
		a.StrictEgress != b.StrictEgress ||
		a.AllowPublicDNSFallback != b.AllowPublicDNSFallback ||
		!maps.Equal(a.PerHost, b.PerHost)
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
