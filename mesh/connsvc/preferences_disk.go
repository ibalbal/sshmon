package connsvc

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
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

	if exists {
		if err := os.Chmod(path, 0o600); err != nil {
			return fmt.Errorf("secure connection preferences: %w", err)
		}
	}
	prefs.BypassTUN = stored.BypassTUN
	prefs.PerHost, err = normalizePreferenceHosts(stored.PerHost)
	if err != nil {
		return fmt.Errorf("load connection preferences: %w", err)
	}
	if !exists {
		return writeConnectionPreferences(path, *prefs)
	}
	return nil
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
	stored := persistedPreferences{BypassTUN: prefs.BypassTUN, PerHost: prefs.PerHost}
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
