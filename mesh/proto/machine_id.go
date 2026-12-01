package proto

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
)

const (
	machineIDHashPrefix = "sshmon-machine-v1:"
	nodeIDDerivePrefix  = "sshmon-node-id-v1:"
)

func normalizeRawMachineID(raw string) string {
	s := strings.ReplaceAll(raw, "\x00", "")
	s = strings.ToLower(strings.TrimSpace(s))
	switch s {
	case "",
		"00000000-0000-0000-0000-000000000000",
		"ffffffff-ffff-ffff-ffff-ffffffffffff",
		"00000000000000000000000000000000",
		"ffffffffffffffffffffffffffffffff",
		"unknown",
		"none",
		"default",
		"n/a",
		"null":
		return ""
	default:
		return s
	}
}

// HashMachineID computes the privacy-preserving, domain-separated SHA-256 machine identifier:
// hex(SHA-256("sshmon-machine-v1:" + lower(os) + ":" + normalizedRawID)).
// Raw hardware serials / UUIDs are never transmitted or persisted on the server.
func HashMachineID(osType, rawID string) string {
	osNorm := strings.ToLower(strings.TrimSpace(osType))
	rawNorm := normalizeRawMachineID(rawID)
	if osNorm == "" || rawNorm == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(machineIDHashPrefix + osNorm + ":" + rawNorm))
	return hex.EncodeToString(sum[:])
}

// IsValidMachineIDHash reports whether machineID is a canonical 64-character lowercase SHA-256 hex digest.
func IsValidMachineIDHash(machineID string) bool {
	if len(machineID) != 64 {
		return false
	}
	for i := 0; i < len(machineID); i++ {
		ch := machineID[i]
		isHex := (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f')
		if !isHex {
			return false
		}
	}
	return true
}

// NormalizeMachineIDHash validates an optional machineId field from a wire request.
// Empty input returns ("", nil); non-empty input must be a 64-char SHA-256 hex digest.
func NormalizeMachineIDHash(machineID string) (string, error) {
	norm := strings.ToLower(strings.TrimSpace(machineID))
	if norm == "" {
		return "", nil
	}
	if !IsValidMachineIDHash(norm) {
		return "", errors.New("invalid machineId format (expected 64-char sha256 hex)")
	}
	return norm, nil
}

// DeterministicNodeIDFromMachineID derives a stable RFC-4122 v5-formatted UUID string
// from a canonical 64-char hex machineId using one-way domain-separated SHA-256.
func DeterministicNodeIDFromMachineID(machineID string) string {
	norm := strings.ToLower(strings.TrimSpace(machineID))
	if !IsValidMachineIDHash(norm) {
		return ""
	}
	sum := sha256.Sum256([]byte(nodeIDDerivePrefix + norm))
	var b [16]byte
	copy(b[:], sum[:16])
	b[6] = (b[6] & 0x0f) | 0x50 // RFC-4122 version 5 (deterministic name-based)
	b[8] = (b[8] & 0x3f) | 0x80 // RFC-4122 variant 10xx
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}
