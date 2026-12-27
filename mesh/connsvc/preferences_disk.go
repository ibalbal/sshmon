package connsvc

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

const preferencesSchemaVersion = 2

// persistedPreferences is the on-disk schema for conn_preferences.json.
// SchemaVersion 2 separates explicit user opt-in under the HARD-P0-5 defaults
// (BypassTUN=false, MeshBypassTUN=false, StrictEgress=false, AllowPublicDNSFallback=false)
// from unversioned legacy files that persisted the old implicit-true desktop default.
type persistedPreferences struct {
	SchemaVersion          int                             `json:"schemaVersion"`
	BypassTUN              bool                            `json:"bypassTUN"`
	PerHost                map[string]proto.BypassOverride `json:"perHost"`
	MeshBypassTUN          bool                            `json:"meshBypassTUN,omitempty"`
	StrictEgress           bool                            `json:"strictEgress,omitempty"`
	AllowPublicDNSFallback bool                            `json:"allowPublicDNSFallback,omitempty"`
}

type preferenceSchemaEnvelope struct {
	SchemaVersion int `json:"schemaVersion"`
}

var errPreferenceObject = errors.New("expected a JSON object")

func loadConnectionPreferences(path string, prefs *conn.Preferences) (readOnlyFuture bool, futureVersion int, err error) {
	raw, exists, err := readPreferenceBytes(path)
	if err != nil {
		return false, 0, err
	}
	if !exists {
		return false, 0, writeConnectionPreferences(path, *prefs)
	}
	if err := os.Chmod(path, 0o600); err != nil {
		return false, 0, fmt.Errorf("secure connection preferences: %w", err)
	}

	// Decode only the schemaVersion envelope first so an unknown future schema (which
	// may introduce new perHost enum values or fields) never breaks startup and enters
	// read-only fail-closed mode without overwriting disk bytes.
	var env preferenceSchemaEnvelope
	if err := json.Unmarshal(raw, &env); err != nil {
		return false, 0, fmt.Errorf("decode %s: %w", path, err)
	}
	if env.SchemaVersion > preferencesSchemaVersion {
		log.Printf("connsvc: warning: unsupported %s schema version %d (expected %d); failing closed in read-only mode and preserving file", path, env.SchemaVersion, preferencesSchemaVersion)
		prefs.BypassTUN = false
		prefs.PerHost = make(map[string]proto.BypassOverride)
		prefs.MeshBypassTUN = false
		prefs.StrictEgress = false
		prefs.AllowPublicDNSFallback = false
		return true, env.SchemaVersion, nil
	}

	var stored persistedPreferences
	if err := json.Unmarshal(raw, &stored); err != nil {
		return false, 0, fmt.Errorf("decode %s: %w", path, err)
	}
	perHost, err := normalizePreferenceHosts(stored.PerHost)
	if err != nil {
		return false, 0, fmt.Errorf("load connection preferences: %w", err)
	}
	prefs.PerHost = perHost

	if stored.SchemaVersion < preferencesSchemaVersion {
		// One-time migration from unversioned legacy conn_preferences.json:
		// reset implicit-true global BypassTUN to false while preserving explicit
		// per-host overrides, and keep all new opt-in flags disabled.
		prefs.BypassTUN = false
		prefs.MeshBypassTUN = false
		prefs.StrictEgress = false
		prefs.AllowPublicDNSFallback = false
		if err := writeConnectionPreferences(path, *prefs); err != nil {
			log.Printf("connsvc: warning: failed to persist migrated %s: %v", path, err)
		}
		return false, 0, nil
	}

	prefs.BypassTUN = stored.BypassTUN
	prefs.MeshBypassTUN = stored.MeshBypassTUN
	prefs.StrictEgress = stored.StrictEgress
	prefs.AllowPublicDNSFallback = stored.AllowPublicDNSFallback
	return false, 0, nil
}

func readPreferenceBytes(path string) (raw []byte, exists bool, err error) {
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, err
	}
	if !info.Mode().IsRegular() {
		return nil, false, fmt.Errorf("%s is not a regular preference file", path)
	}
	raw, err = os.ReadFile(path)
	if err != nil {
		return nil, false, err
	}
	if !bytes.HasPrefix(bytes.TrimSpace(raw), []byte("{")) {
		return nil, false, fmt.Errorf("decode %s: %w", path, errPreferenceObject)
	}
	return raw, true, nil
}

func readPreferenceJSON(path string, dst any) (exists bool, err error) {
	raw, exists, err := readPreferenceBytes(path)
	if err != nil || !exists {
		return exists, err
	}
	if err := json.Unmarshal(raw, dst); err != nil {
		return false, fmt.Errorf("decode %s: %w", path, err)
	}
	return true, nil
}

func writeConnectionPreferences(path string, prefs conn.Preferences) error {
	stored := persistedPreferences{
		SchemaVersion:          preferencesSchemaVersion,
		BypassTUN:              prefs.BypassTUN,
		PerHost:                prefs.PerHost,
		MeshBypassTUN:          prefs.MeshBypassTUN,
		StrictEgress:           prefs.StrictEgress,
		AllowPublicDNSFallback: prefs.AllowPublicDNSFallback,
	}
	raw, err := json.MarshalIndent(stored, "", "  ")
	if err != nil {
		return err
	}
	if err := replacePreferenceFile(path, append(raw, '\n')); err != nil {
		return fmt.Errorf("write %s: %w", path, err)
	}
	return nil
}

func replacePreferenceFile(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".conn-preferences-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	defer tmp.Close()
	if err := tmp.Chmod(0o600); err != nil {
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		return err
	}
	if err := tmp.Sync(); err != nil {
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return replacePreferencePath(tmp.Name(), path)
}
