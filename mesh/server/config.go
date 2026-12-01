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
	UDPRelayPort      int // 3480 default, 0 for ephemeral port, <0 to disable
	StaticDir         string
	AdminUser         string
	AdminPass         string
	PublicServerURL   string
	TrustedProxies      []string // CIDR or IP list from SSHMON_TRUSTED_PROXIES; empty = trust none
	AllowedOrigins      []string // Extra allowed browser origins (e.g. https://sshmon.com) from SSHMON_ALLOWED_ORIGINS
	MinPasswordLength   int      // Default 8 characters
	RequireNodeApproval bool     // Opt-in quarantine for subsequent new devices (SSHMON_REQUIRE_NODE_APPROVAL=1); default false
}

// DefaultConfig returns production-ready defaults controllable by environment variables.
func DefaultConfig() Config {
	return Config{
		ListenAddr:          envOrDefault("SSHMON_LISTEN", ":8090"),
		TLSCertFile:         envOrDefault("SSHMON_TLS_CERT", ""),
		TLSKeyFile:          envOrDefault("SSHMON_TLS_KEY", ""),
		DBDriver:            envOrDefault("SSHMON_DB_DRIVER", "sqlite"),
		DBDSN:               envOrDefault("SSHMON_DB_DSN", "./data/sshmon.db"),
		STUNPort1:           envIntOrDefault("SSHMON_STUN_PORT_1", 3478),
		STUNPort2:           envIntOrDefault("SSHMON_STUN_PORT_2", 3479),
		UDPRelayPort:        envIntOrDefault("SSHMON_UDP_RELAY_PORT", 3480),
		StaticDir:           envOrDefault("SSHMON_STATIC_DIR", ""),
		AdminUser:           envOrDefault("SSHMON_ADMIN_USER", ""),
		AdminPass:           envOrDefault("SSHMON_ADMIN_PASS", ""),
		PublicServerURL:     envOrDefault("SSHMON_PUBLIC_URL", ""),
		TrustedProxies:      envCSV("SSHMON_TRUSTED_PROXIES"),
		AllowedOrigins:      envCSV("SSHMON_ALLOWED_ORIGINS"),
		MinPasswordLength:   envIntOrDefault("SSHMON_MIN_PASSWORD_LEN", defaultMinPasswordLength),
		RequireNodeApproval: envBoolOrDefault("SSHMON_REQUIRE_NODE_APPROVAL", false),
	}
}

func envOrDefault(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return fallback
}

func envCSV(key string) []string {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return nil
	}
	parts := strings.Split(raw, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if trimmed := strings.TrimSpace(p); trimmed != "" {
			out = append(out, trimmed)
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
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

func envBoolOrDefault(key string, fallback bool) bool {
	v := strings.ToLower(strings.TrimSpace(os.Getenv(key)))
	switch v {
	case "1", "true", "yes", "on":
		return true
	case "0", "false", "no", "off":
		return false
	default:
		return fallback
	}
}
