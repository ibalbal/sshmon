package connsvc

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

const (
	legacyNetPreferencesFile  = "net_prefs.json"
	legacyHostPreferencesFile = "conn_prefs.json"
	legacyNetBypassKey        = "bypassTun"
)

type persistedPreferences struct {
	BypassTUN bool                            `json:"bypassTUN"`
	PerHost   map[string]proto.BypassOverride `json:"perHost"`
}

var errPreferenceObject = errors.New("expected a JSON object")

func loadConnectionPreferences(path string, prefs *conn.Preferences) error {
	stored := persistedPreferences{BypassTUN: prefs.BypassTUN}
	exists, err := readPreferenceJSON(path, &stored)
	if err != nil {
		return err
	}

	dir := filepath.Dir(path)
	netPath := filepath.Join(dir, legacyNetPreferencesFile)
	hostPath := filepath.Join(dir, legacyHostPreferencesFile)
	legacyNet, err := readLegacyPreferenceObject(netPath)
	if err != nil {
		return err
	}
	legacyHosts, err := readLegacyPreferenceObject(hostPath)
	if err != nil {
		return err
	}
	if !exists {
		importLegacyPreferenceValues(legacyNet[legacyNetBypassKey], legacyHosts["perHost"], &stored)
	} else if err := os.Chmod(path, 0o600); err != nil {
		return fmt.Errorf("secure connection preferences: %w", err)
	}
	prefs.BypassTUN = stored.BypassTUN
	prefs.PerHost, err = normalizePreferenceHosts(stored.PerHost)
	if err != nil {
		return fmt.Errorf("load connection preferences: %w", err)
	}
	if !exists {
		if err := writeConnectionPreferences(path, *prefs); err != nil {
			return err
		}
	}

	// Commit the new file first. On restart it remains authoritative, and any
	// interrupted cleanup can be retried without reimporting the old values.
	if _, hasLegacyBypass := legacyNet[legacyNetBypassKey]; hasLegacyBypass {
		delete(legacyNet, legacyNetBypassKey)
		if err := replacePreferenceJSON(netPath, legacyNet); err != nil {
			return err
		}
	}
	if legacyHosts != nil {
		if err := os.Remove(hostPath); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("remove legacy host preferences: %w", err)
		}
	}
	return nil
}

func importLegacyPreferenceValues(bypass, perHost json.RawMessage, prefs *persistedPreferences) {
	// The old reader used defaults for malformed settings. Keep that fallback
	// while preserving usable per-host entries alongside invalid ones.
	_ = json.Unmarshal(bypass, &prefs.BypassTUN)
	var hosts map[string]json.RawMessage
	_ = json.Unmarshal(perHost, &hosts)
	prefs.PerHost = make(map[string]proto.BypassOverride)
	for id, raw := range hosts {
		var override proto.BypassOverride
		if json.Unmarshal(raw, &override) != nil || override == proto.BypassInherit {
			continue
		}
		if id = strings.TrimSpace(id); id != "" {
			prefs.PerHost[id] = override
		}
	}
}

func readLegacyPreferenceObject(path string) (map[string]json.RawMessage, error) {
	var value map[string]json.RawMessage
	_, err := readPreferenceJSON(path, &value)
	var syntaxErr *json.SyntaxError
	if errors.Is(err, errPreferenceObject) || errors.As(err, &syntaxErr) {
		// An unparseable legacy file contains no usable object to migrate or clean up.
		return nil, nil
	}
	return value, err
}

func readPreferenceJSON(path string, dst any) (exists bool, err error) {
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if !info.Mode().IsRegular() {
		return false, fmt.Errorf("%s is not a regular preference file", path)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return false, err
	}
	if !bytes.HasPrefix(bytes.TrimSpace(raw), []byte("{")) {
		return false, fmt.Errorf("decode %s: %w", path, errPreferenceObject)
	}
	if err := json.Unmarshal(raw, dst); err != nil {
		return false, fmt.Errorf("decode %s: %w", path, err)
	}
	return true, nil
}

func writeConnectionPreferences(path string, prefs conn.Preferences) error {
	return replacePreferenceJSON(path, persistedPreferences{BypassTUN: prefs.BypassTUN, PerHost: prefs.PerHost})
}

func replacePreferenceJSON(path string, value any) error {
	raw, err := json.MarshalIndent(value, "", "  ")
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
