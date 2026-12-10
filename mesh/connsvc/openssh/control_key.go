package openssh

import (
	"crypto/rand"
	"errors"
	"io"
	"os"
	"path/filepath"
)

const (
	controlKeyFile = ".control-key"
	controlKeySize = 32
)

// loadControlKey runs while the manager owns the directory lock. A newly
// generated key is published by rename only after the complete file is written.
func loadControlKey(dir string) ([controlKeySize]byte, error) {
	path := filepath.Join(dir, controlKeyFile)
	key, err := readControlKey(path)
	if !errors.Is(err, os.ErrNotExist) {
		return key, err
	}
	if _, err := rand.Read(key[:]); err != nil {
		return key, err
	}
	return key, writeControlKey(path, key)
}

func readControlKey(path string) (key [controlKeySize]byte, err error) {
	file, err := openControlKey(path)
	if err != nil {
		return key, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return key, err
	}
	if info.Mode() != 0o600 || info.Size() != controlKeySize || !ownedByCurrentUser(info) {
		return key, errors.New("expected a 32-byte private file owned by the current user")
	}
	_, err = io.ReadFull(file, key[:])
	return key, err
}

func writeControlKey(path string, key [controlKeySize]byte) error {
	file, err := os.CreateTemp(filepath.Dir(path), controlKeyFile+"-*")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	defer file.Close()
	if err := file.Chmod(0o600); err != nil {
		return err
	}
	if _, err := file.Write(key[:]); err != nil {
		return err
	}
	if err := file.Sync(); err != nil {
		return err
	}
	if err := file.Close(); err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}
