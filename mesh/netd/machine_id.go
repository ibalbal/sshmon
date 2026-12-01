package netd

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"sshmon/mesh/proto"
)

const (
	deviceMachineIDFile      = "device_machine_id"
	maxDeviceMachineIDLength = 256
)

// ReadHardwareMachineID returns the raw host hardware UUID/GUID on supported platforms
// (IOPlatformUUID via IOKit on macOS, /etc/machine-id on Linux, Registry MachineGuid on Windows).
// Callers must hash this value with proto.HashMachineID before transmitting or storing it.
func ReadHardwareMachineID() string {
	return readHardwareMachineID()
}

// WriteDeviceMachineIDFile atomically persists a raw device machine ID (e.g. from iOS Keychain)
// to <stateDir>/device_machine_id with 0600 permissions so netd derives a stable hashed machineId.
func WriteDeviceMachineIDFile(stateDir, rawID string) error {
	clean := strings.TrimSpace(strings.ReplaceAll(rawID, "\x00", ""))
	if clean == "" {
		return errors.New("device machine ID is empty")
	}
	if len(clean) > maxDeviceMachineIDLength {
		return errors.New("device machine ID exceeds maximum length")
	}
	if proto.HashMachineID(runtime.GOOS, clean) == "" {
		return errors.New("device machine ID is invalid")
	}
	return WriteSecureFile(filepath.Join(stateDir, deviceMachineIDFile), []byte(clean+"\n"))
}

func readDeviceMachineIDFile(stateDir string) string {
	if strings.TrimSpace(stateDir) == "" {
		return ""
	}
	path := filepath.Join(stateDir, deviceMachineIDFile)
	st, err := os.Lstat(path)
	if err != nil || st.Mode()&os.ModeSymlink != 0 || !st.Mode().IsRegular() {
		return ""
	}
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, maxDeviceMachineIDLength+1))
	if err != nil || len(raw) == 0 || len(raw) > maxDeviceMachineIDLength {
		return ""
	}
	return strings.TrimSpace(string(raw))
}

func resolveMachineID(cfg Config) string {
	if raw := strings.TrimSpace(cfg.MachineID); raw != "" {
		return proto.HashMachineID(runtime.GOOS, raw)
	}
	if cfg.DisableHardwareMachineID {
		return ""
	}
	if raw := readDeviceMachineIDFile(cfg.StateDir); raw != "" {
		if h := proto.HashMachineID(runtime.GOOS, raw); h != "" {
			return h
		}
	}
	if testing.Testing() {
		return ""
	}
	if raw := readHardwareMachineID(); raw != "" {
		return proto.HashMachineID(runtime.GOOS, raw)
	}
	return ""
}
