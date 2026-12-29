package netd

import (
	"encoding/json"
	"log"
	"os"
	"path/filepath"
	"strings"

	"sshmon/mesh/proto"
)

const (
	netPrefsFile          = "net_prefs.json"
	netPrefsSchemaVersion = 2
)

// persistedNetPreferences is the on-disk schema for net_prefs.json.
// SchemaVersion 2 separates explicit user opt-in under the new defaults
// (EnablePortMap=false, EnablePublicSTUN=false) from unversioned legacy files
// that persisted the old implicit-true defaults.
type persistedNetPreferences struct {
	SchemaVersion     int      `json:"schemaVersion"`
	EnablePortMap     bool     `json:"enablePortMap"`
	EnablePublicSTUN  bool     `json:"enablePublicStun"`
	DirectOnly        bool     `json:"directOnly"`
	PublicSTUNServers []string `json:"publicStunServers,omitempty"`
}

func defaultNetPreferences() proto.NetPreferences {
	return proto.NetPreferences{
		EnablePortMap:    false,
		EnablePublicSTUN: false,
		DirectOnly:       false,
	}
}

func loadNetPreferences(stateDir string) proto.NetPreferences {
	prefs := defaultNetPreferences()
	if strings.TrimSpace(stateDir) == "" {
		return prefs
	}
	path := filepath.Join(stateDir, netPrefsFile)
	raw, err := os.ReadFile(path)
	if err != nil {
		return prefs
	}
	_ = secureFilePermissions(path)

	var stored persistedNetPreferences
	if err := json.Unmarshal(raw, &stored); err != nil {
		return defaultNetPreferences()
	}

	prefs.DirectOnly = stored.DirectOnly
	if len(stored.PublicSTUNServers) > 0 {
		prefs.PublicSTUNServers = append([]string(nil), stored.PublicSTUNServers...)
	}

	if stored.SchemaVersion < netPrefsSchemaVersion {
		// One-time migration from unversioned legacy preferences: reset implicit-true
		// port mapping and public STUN flags to false while preserving explicit settings
		// such as DirectOnly and custom PublicSTUNServers, then persist at schemaVersion 2.
		prefs.EnablePortMap = false
		prefs.EnablePublicSTUN = false
		if err := saveNetPreferences(stateDir, prefs); err != nil {
			log.Printf("netd: warning: failed to persist migrated %s: %v", path, err)
		}
		return prefs
	}

	if stored.SchemaVersion > netPrefsSchemaVersion {
		// Fail-closed for unknown future schema versions: cannot prove explicit opt-in
		// semantics, so keep EnablePortMap and EnablePublicSTUN disabled in memory while
		// preserving the on-disk file unmodified.
		log.Printf("netd: warning: unsupported %s schema version %d (expected %d); failing closed for portMap/publicStun and preserving file", path, stored.SchemaVersion, netPrefsSchemaVersion)
		prefs.EnablePortMap = false
		prefs.EnablePublicSTUN = false
		return prefs
	}

	prefs.EnablePortMap = stored.EnablePortMap
	prefs.EnablePublicSTUN = stored.EnablePublicSTUN
	return prefs
}

func saveNetPreferences(stateDir string, prefs proto.NetPreferences) error {
	stored := persistedNetPreferences{
		SchemaVersion:    netPrefsSchemaVersion,
		EnablePortMap:    prefs.EnablePortMap,
		EnablePublicSTUN: prefs.EnablePublicSTUN,
		DirectOnly:       prefs.DirectOnly,
	}
	if len(prefs.PublicSTUNServers) > 0 {
		stored.PublicSTUNServers = append([]string(nil), prefs.PublicSTUNServers...)
	}
	raw, err := json.MarshalIndent(stored, "", "  ")
	if err != nil {
		return err
	}
	return WriteSecureFile(filepath.Join(stateDir, netPrefsFile), raw)
}
