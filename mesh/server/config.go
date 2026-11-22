package server

import (
	"os"
	"strconv"
	"strings"
)

// Config configures an SSH Mon Mesh Server instance.
type Config struct {
	ListenAddr        string
	TLSCertFile       string
	TLSKeyFile        string
	DBDriver          string // "sqlite" or "mysql"
	DBDSN             string
	STUNPort1         int // 3478 default, 0 for ephemeral port, <0 to disable
	STUNPort2         int // 3479 default, 0 for ephemeral port, <0 to disable
	StaticDir         string
	AdminUser         string
	AdminPass         string
	PublicServerURL   string
	MinPasswordLength int // Default 8 characters
}

// DefaultConfig returns production-ready defaults controllable by environment variables.
func DefaultConfig() Config {
	return Config{
		ListenAddr:        envOrDefault("SSHMON_LISTEN", ":8090"),
		TLSCertFile:       envOrDefault("SSHMON_TLS_CERT", ""),
		TLSKeyFile:        envOrDefault("SSHMON_TLS_KEY", ""),
		DBDriver:          envOrDefault("SSHMON_DB_DRIVER", "sqlite"),
		DBDSN:             envOrDefault("SSHMON_DB_DSN", "./data/sshmon.db"),
		STUNPort1:         envIntOrDefault("SSHMON_STUN_PORT_1", 3478),
		STUNPort2:         envIntOrDefault("SSHMON_STUN_PORT_2", 3479),
		StaticDir:         envOrDefault("SSHMON_STATIC_DIR", ""),
		AdminUser:         envOrDefault("SSHMON_ADMIN_USER", ""),
		AdminPass:         envOrDefault("SSHMON_ADMIN_PASS", ""),
		PublicServerURL:   envOrDefault("SSHMON_PUBLIC_URL", ""),
		MinPasswordLength: envIntOrDefault("SSHMON_MIN_PASSWORD_LEN", defaultMinPasswordLength),
	}
}

func envOrDefault(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return fallback
}

func envIntOrDefault(key string, fallback int) int {
	v := strings.TrimSpace(os.Getenv(key))
	if v == "" {
		return fallback
	}
	n, err := strconv.Atoi(v)
	if err != nil {
		return fallback
	}
	return n
}
