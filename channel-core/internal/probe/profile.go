package probe

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"strings"
	"syscall"
)

type Profile struct {
	Gateway  string `json:"gateway"`
	Group    string `json:"group"`
	Username string `json:"username"`
	GroupPSK string `json:"group_psk"`
	Password string `json:"password"`
	IKEPort  int    `json:"ike_port,omitempty"`
	NATTPort int    `json:"natt_port,omitempty"`
}

func (p Profile) String() string { return "Cisco IPsec profile [credentials redacted]" }

func ReadProfile(path string, stdin io.Reader) (Profile, error) {
	var reader io.Reader = stdin
	if path != "-" {
		fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
		if err != nil {
			return Profile{}, errors.New("cannot open private configuration file")
		}
		file := os.NewFile(uintptr(fd), "channel-profile")
		defer file.Close()
		stat, err := file.Stat()
		if err != nil || !stat.Mode().IsRegular() || stat.Mode().Perm()&0077 != 0 {
			return Profile{}, errors.New("configuration must be a regular private file (chmod 600)")
		}
		if system, ok := stat.Sys().(*syscall.Stat_t); !ok || system.Uid != uint32(os.Getuid()) {
			return Profile{}, errors.New("configuration must be owned by the current user")
		}
		reader = file
	}
	data, err := io.ReadAll(io.LimitReader(reader, 16385))
	if err != nil || len(data) > 16384 {
		return Profile{}, errors.New("cannot read configuration or configuration exceeds 16 KiB")
	}
	defer clear(data)
	var p Profile
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&p); err != nil {
		return Profile{}, errors.New("invalid configuration JSON (contents omitted)")
	}
	if decoder.Decode(new(any)) != io.EOF {
		return Profile{}, errors.New("configuration must contain one JSON object")
	}
	if strings.TrimSpace(p.Gateway) == "" || p.Group == "" || p.Username == "" || p.GroupPSK == "" || p.Password == "" {
		return Profile{}, errors.New("gateway, group, username, group_psk and password are required")
	}
	if p.IKEPort < 0 || p.IKEPort > 65535 || p.NATTPort < 0 || p.NATTPort > 65535 {
		return Profile{}, errors.New("invalid IKE or NAT-T port")
	}
	return p, nil
}

func (p Profile) Redact(err error) string {
	text := err.Error()
	for _, secret := range []string{p.Password, p.GroupPSK} {
		if secret != "" {
			text = strings.ReplaceAll(text, secret, "[redacted]")
		}
	}
	return text
}
