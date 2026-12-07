package server

import (
	"encoding/json"
	"net"
	"os"
	"strconv"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

// Config configures an SSH Mon Mesh Server instance.
type Config struct {
	ListenAddr          string
	TLSCertFile         string
	TLSKeyFile          string
	DBDriver            string // "sqlite" or "mysql"
	DBDSN               string
	STUNPort1           int // 3478 default, 0 for ephemeral port, <0 to disable
	STUNPort2           int // 3479 default, 0 for ephemeral port, <0 to disable
	UDPRelayPort        int // 3480 default, 0 for ephemeral port, <0 to disable
	RelayRegionID       string
	RelayRegionName     string
	RelayRegions        []proto.RelayRegion // Optional multi-region SMUR/WSS relay endpoints
	StaticDir           string
	AdminUser           string
	AdminPass           string
	PublicServerURL     string
	TrustedProxies      []string      // CIDR or IP list from SSHMON_TRUSTED_PROXIES; empty = trust none
	AllowedOrigins      []string      // Extra allowed browser origins (e.g. https://sshmon.com) from SSHMON_ALLOWED_ORIGINS
	MinPasswordLength   int           // Default 8 characters
	RequireNodeApproval bool          // Opt-in quarantine for subsequent new devices (SSHMON_REQUIRE_NODE_APPROVAL=1); default false
	GrantTicketTTL      time.Duration // Finite short TTL for signed offline GrantTickets (default 12h, hard cap 24h)
	LicenseKey          string        // Optional Ed25519-signed offline AirTTY license key (AIRTTY_LICENSE_KEY)
	LicensePublicKey    string        // Optional base64 Ed25519 public key for offline license verification (AIRTTY_LICENSE_PUBKEY)
	GitHubWebhookSecret string        // Optional server-level HMAC-SHA256 secret for POST /api/v1/webhooks/github
	SentryWebhookSecret string        // Optional server-level HMAC-SHA256 secret for POST /api/v1/webhooks/sentry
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
		RelayRegionID:       envOrDefault("SSHMON_RELAY_REGION_ID", "default"),
		RelayRegionName:     envOrDefault("SSHMON_RELAY_REGION_NAME", "Primary"),
		RelayRegions:        parseEnvRelayRegions(os.Getenv("SSHMON_RELAY_REGIONS")),
		StaticDir:           envOrDefault("SSHMON_STATIC_DIR", ""),
		AdminUser:           envOrDefault("SSHMON_ADMIN_USER", ""),
		AdminPass:           envOrDefault("SSHMON_ADMIN_PASS", ""),
		PublicServerURL:     envOrDefault("SSHMON_PUBLIC_URL", ""),
		TrustedProxies:      envCSV("SSHMON_TRUSTED_PROXIES"),
		AllowedOrigins:      envCSV("SSHMON_ALLOWED_ORIGINS"),
		MinPasswordLength:   envIntOrDefault("SSHMON_MIN_PASSWORD_LEN", defaultMinPasswordLength),
		RequireNodeApproval: envBoolOrDefault("SSHMON_REQUIRE_NODE_APPROVAL", false),
		GrantTicketTTL:      proto.DefaultGrantTicketTTL,
		LicenseKey:          envOrDefault("AIRTTY_LICENSE_KEY", envOrDefault("SSHMON_LICENSE_KEY", "")),
		LicensePublicKey:    envOrDefault("AIRTTY_LICENSE_PUBKEY", envOrDefault("SSHMON_LICENSE_PUBKEY", "")),
		GitHubWebhookSecret: envOrDefault("AIRTTY_GITHUB_WEBHOOK_SECRET", ""),
		SentryWebhookSecret: envOrDefault("AIRTTY_SENTRY_WEBHOOK_SECRET", ""),
	}
}

// parseEnvRelayRegions parses either a JSON array of RelayRegion objects or a semicolon-delimited
// spec (`ap-east=hk.relay.example.com:3480;us-west=sfo.relay.example.com:3480`).
func parseEnvRelayRegions(raw string) []proto.RelayRegion {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil
	}
	if strings.HasPrefix(s, "[") {
		var regions []proto.RelayRegion
		if err := json.Unmarshal([]byte(s), &regions); err == nil {
			return sanitizeRelayRegions(regions)
		}
	}
	var out []proto.RelayRegion
	for _, entry := range strings.Split(s, ";") {
		entry = strings.TrimSpace(entry)
		if entry == "" {
			continue
		}
		eq := strings.IndexByte(entry, '=')
		if eq <= 0 || eq >= len(entry)-1 {
			continue
		}
		id := strings.TrimSpace(entry[:eq])
		hostPort := strings.TrimSpace(entry[eq+1:])
		host, portStr, err := net.SplitHostPort(hostPort)
		if err != nil {
			continue
		}
		port, err := strconv.Atoi(portStr)
		if err != nil || port <= 0 || port > 65535 {
			continue
		}
		out = append(out, proto.RelayRegion{
			ID:           id,
			Name:         id,
			Host:         strings.Trim(host, "[]"),
			UDPRelayPort: port,
		})
	}
	return sanitizeRelayRegions(out)
}

func sanitizeRelayRegions(in []proto.RelayRegion) []proto.RelayRegion {
	if len(in) == 0 {
		return nil
	}
	seen := make(map[string]struct{}, len(in))
	out := make([]proto.RelayRegion, 0, len(in))
	for _, r := range in {
		id := strings.TrimSpace(r.ID)
		if id == "" || len(id) > 64 {
			continue
		}
		if _, dup := seen[id]; dup {
			continue
		}
		if r.UDPRelayPort < 0 || r.UDPRelayPort > 65535 {
			continue
		}
		if r.UDPRelayPort == 0 && strings.TrimSpace(r.WSSURL) == "" {
			continue
		}
		seen[id] = struct{}{}
		out = append(out, proto.RelayRegion{
			ID:           id,
			Name:         strings.TrimSpace(r.Name),
			Host:         strings.Trim(strings.TrimSpace(r.Host), "[]"),
			UDPRelayPort: r.UDPRelayPort,
			WSSURL:       strings.TrimSpace(r.WSSURL),
		})
	}
	if len(out) == 0 {
		return nil
	}
	return out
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
