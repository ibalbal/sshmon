package proto

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"net/url"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Strong ACC identity types (ACC-00-interface.md §1.1).
// Every type enforces its frozen prefix and canonical lowercase format on JSON decode.

// LocalHostID uniquely identifies one local host data root (lh-<lowercase RFC 4122 UUIDv4>).
type LocalHostID string

// SHA256Fingerprint encodes a canonical lowercase SHA-256 digest (sha256:<64 lowercase hex>).
type SHA256Fingerprint string

// NodeID uniquely identifies one DeviceIdentity per MeshPrincipal (nd-<32 lowercase hex>).
type NodeID string

// OnlineSessionID uniquely identifies one volatile online session (os-<32 lowercase hex>).
type OnlineSessionID string

// AccessID uniquely identifies one logical peer remote-access session (ax-<32 lowercase hex>).
type AccessID string

// RequestID uniquely identifies one ACCESS_REQUEST confirmation lifecycle (ar-<uuidv4|hex32>).
type RequestID string

// BackendID uniquely identifies one resumable peer backend handle (bk-<uuidv4|hex32>).
type BackendID string

// ShareID uniquely identifies one share code record (sh-<uuidv4|hex32>).
type ShareID string

// GrantID uniquely identifies one grantee authorization grant (gr-<uuidv4|hex32>).
type GrantID string

// OperationID uniquely identifies one idempotent membership operation (op-<uuidv4|hex32>).
type OperationID string

// CredRef references a credential entry in platform secure storage (cred-<uuidv4|hex32>).
type CredRef string

// RefreshFamilyID identifies one refresh token family for targeted revocation (rf-<uuidv4|hex32>).
type RefreshFamilyID string

// DeliveryID identifies one P3-04 remote approval delivery (dlv-<uuidv4|hex32>).
type DeliveryID string

func (id LocalHostID) Valid() bool {
	s := string(id)
	return strings.HasPrefix(s, "lh-") && isLowerUUIDv4(s[3:])
}

func (id *LocalHostID) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictJSONString(data, "localHostId")
	if err != nil {
		return err
	}
	v := LocalHostID(s)
	if !v.Valid() {
		return fmt.Errorf("invalid localHostId %q", s)
	}
	*id = v
	return nil
}

func (fp SHA256Fingerprint) Valid() bool {
	s := string(fp)
	return strings.HasPrefix(s, "sha256:") && isLowerHexN(s[7:], 64)
}

func (fp *SHA256Fingerprint) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictJSONString(data, "sha256 fingerprint")
	if err != nil {
		return err
	}
	v := SHA256Fingerprint(s)
	if !v.Valid() {
		return fmt.Errorf("invalid sha256 fingerprint %q", s)
	}
	*fp = v
	return nil
}

func (id NodeID) Valid() bool {
	s := string(id)
	return strings.HasPrefix(s, "nd-") && isLowerHexN(s[3:], 32)
}

func (id *NodeID) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictJSONString(data, "nodeId")
	if err != nil {
		return err
	}
	v := NodeID(s)
	if !v.Valid() {
		return fmt.Errorf("invalid nodeId %q", s)
	}
	*id = v
	return nil
}

func (id OnlineSessionID) Valid() bool {
	s := string(id)
	return strings.HasPrefix(s, "os-") && isLowerHexN(s[3:], 32)
}

func (id *OnlineSessionID) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictJSONString(data, "onlineSessionId")
	if err != nil {
		return err
	}
	v := OnlineSessionID(s)
	if !v.Valid() {
		return fmt.Errorf("invalid onlineSessionId %q", s)
	}
	*id = v
	return nil
}

func (id AccessID) Valid() bool {
	s := string(id)
	return strings.HasPrefix(s, "ax-") && isLowerHexN(s[3:], 32)
}

func (id *AccessID) UnmarshalJSON(data []byte) error {
	s, err := unmarshalStrictJSONString(data, "accessId")
	if err != nil {
		return err
	}
	v := AccessID(s)
	if !v.Valid() {
		return fmt.Errorf("invalid accessId %q", s)
	}
	*id = v
	return nil
}

func (id RequestID) Valid() bool { return isPrefixedUUIDv4OrHex32(string(id), "ar-") }

func (id *RequestID) UnmarshalJSON(data []byte) error {
	return unmarshalPrefixedID(data, "requestId", "ar-", (*string)(id))
}

func (id BackendID) Valid() bool { return isPrefixedUUIDv4OrHex32(string(id), "bk-") }

func (id *BackendID) UnmarshalJSON(data []byte) error {
	return unmarshalPrefixedID(data, "backendId", "bk-", (*string)(id))
}

func (id ShareID) Valid() bool { return isPrefixedUUIDv4OrHex32(string(id), "sh-") }

func (id *ShareID) UnmarshalJSON(data []byte) error {
	return unmarshalPrefixedID(data, "shareId", "sh-", (*string)(id))
}

func (id GrantID) Valid() bool { return isPrefixedUUIDv4OrHex32(string(id), "gr-") }

func (id *GrantID) UnmarshalJSON(data []byte) error {
	return unmarshalPrefixedID(data, "grantId", "gr-", (*string)(id))
}

func (id OperationID) Valid() bool { return isPrefixedUUIDv4OrHex32(string(id), "op-") }

func (id *OperationID) UnmarshalJSON(data []byte) error {
	return unmarshalPrefixedID(data, "operationId", "op-", (*string)(id))
}

func (id CredRef) Valid() bool { return isPrefixedUUIDv4OrHex32(string(id), "cred-") }

func (id *CredRef) UnmarshalJSON(data []byte) error {
	return unmarshalPrefixedID(data, "credRef", "cred-", (*string)(id))
}

func (id RefreshFamilyID) Valid() bool { return isPrefixedUUIDv4OrHex32(string(id), "rf-") }

func (id *RefreshFamilyID) UnmarshalJSON(data []byte) error {
	return unmarshalPrefixedID(data, "refreshFamilyId", "rf-", (*string)(id))
}

func (id DeliveryID) Valid() bool { return isPrefixedUUIDv4OrHex32(string(id), "dlv-") }

func (id *DeliveryID) UnmarshalJSON(data []byte) error {
	return unmarshalPrefixedID(data, "deliveryId", "dlv-", (*string)(id))
}

// Ed25519PublicKeySHA256 returns the canonical sha256:<hex64> fingerprint of a 32-byte Ed25519 public key.
func Ed25519PublicKeySHA256(pub ed25519.PublicKey) (SHA256Fingerprint, error) {
	if len(pub) != ed25519.PublicKeySize {
		return "", fmt.Errorf("invalid ed25519 public key length %d", len(pub))
	}
	sum := sha256.Sum256(pub)
	return SHA256Fingerprint("sha256:" + hex.EncodeToString(sum[:])), nil
}

// ValidImmutableUserID reports whether id is a non-empty opaque user identifier without whitespace or control runes.
func ValidImmutableUserID(id string) bool {
	if len(id) == 0 || len(id) > 128 || !utf8.ValidString(id) {
		return false
	}
	for _, r := range id {
		if unicode.IsSpace(r) || unicode.IsControl(r) {
			return false
		}
	}
	return true
}

// NormalizeUsername canonicalizes a login username for case-insensitive lookup and recovery proofs.
func NormalizeUsername(raw string) string {
	return strings.ToLower(strings.TrimSpace(raw))
}

// NormalizeServerURL canonicalizes a coordination server locator URL:
// lowercase scheme/host, strip default ports (80/443), normalize path without trailing slash,
// and reject userinfo, query strings, fragments, or non-http(s) schemes.
func NormalizeServerURL(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", errors.New("serverUrl is required")
	}
	for _, r := range s {
		if unicode.IsSpace(r) || unicode.IsControl(r) {
			return "", errors.New("serverUrl contains invalid whitespace or control characters")
		}
	}
	u, err := url.Parse(s)
	if err != nil {
		return "", fmt.Errorf("invalid serverUrl: %w", err)
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "http" && scheme != "https" {
		return "", fmt.Errorf("serverUrl scheme must be http or https, got %q", u.Scheme)
	}
	if u.Opaque != "" || u.User != nil || u.RawQuery != "" || u.ForceQuery || u.Fragment != "" {
		return "", errors.New("serverUrl must not include userinfo, query, or fragment")
	}
	host := strings.ToLower(u.Hostname())
	if host == "" || strings.HasSuffix(u.Host, ":") {
		return "", errors.New("serverUrl host is required")
	}
	port := u.Port()
	if port != "" {
		n, err := strconv.Atoi(port)
		if err != nil || n < 1 || n > 65535 {
			return "", fmt.Errorf("invalid serverUrl port %q", port)
		}
		if (scheme == "http" && n == 80) || (scheme == "https" && n == 443) {
			port = ""
		} else {
			port = strconv.Itoa(n)
		}
	}
	hostPort := host
	if port != "" {
		hostPort = net.JoinHostPort(host, port)
	} else if strings.Contains(host, ":") {
		hostPort = "[" + host + "]"
	}
	if !strings.HasPrefix(strings.ToLower(s), scheme+"://") {
		return "", errors.New("serverUrl must use scheme://authority form")
	}
	rawPath := ""
	afterScheme := s[len(scheme)+3:]
	if slashIdx := strings.IndexByte(afterScheme, '/'); slashIdx >= 0 {
		rawPath = afterScheme[slashIdx:]
	}
	normalizedPath, err := normalizeServerURLPath(rawPath)
	if err != nil {
		return "", err
	}
	return scheme + "://" + hostPort + normalizedPath, nil
}

// normalizeServerURLPath operates directly on the undecoded raw URL path so percent-encoded
// literals (%252F, %25b), encoded slashes (%2F), and raw Unicode undergo exactly one decode
// and canonical per-segment re-encode without collapsing segment boundaries.
func normalizeServerURLPath(rawPath string) (string, error) {
	if rawPath == "" || rawPath == "/" {
		return "", nil
	}
	rawParts := strings.Split(rawPath, "/")
	cleaned := make([]string, 0, len(rawParts))
	for _, seg := range rawParts {
		switch seg {
		case "", ".":
			continue
		case "..":
			if len(cleaned) > 0 {
				cleaned = cleaned[:len(cleaned)-1]
			}
			continue
		}
		decoded, err := url.PathUnescape(seg)
		if err != nil {
			return "", fmt.Errorf("invalid serverUrl path escape: %w", err)
		}
		if strings.ContainsRune(decoded, 0) {
			return "", errors.New("serverUrl path must not contain NUL byte")
		}
		if decoded == "." || decoded == ".." {
			return "", fmt.Errorf("serverUrl path must not encode dot segment %q", seg)
		}
		cleaned = append(cleaned, url.PathEscape(decoded))
	}
	if len(cleaned) == 0 {
		return "", nil
	}
	return "/" + strings.Join(cleaned, "/"), nil
}

// ServerIdentity pins a coordination server by its public-key trust root; ServerURL is only a locator.
type ServerIdentity struct {
	PinnedTrustRoot SHA256Fingerprint `json:"pinnedTrustRoot"`
	ServerURL       string            `json:"serverUrl,omitempty"`
}

// Validate checks that PinnedTrustRoot is valid and ServerURL (when present) is a valid http(s) URL.
func (s ServerIdentity) Validate() error {
	if !s.PinnedTrustRoot.Valid() {
		return fmt.Errorf("invalid server pinnedTrustRoot %q", s.PinnedTrustRoot)
	}
	if s.ServerURL != "" {
		if _, err := NormalizeServerURL(s.ServerURL); err != nil {
			return err
		}
	}
	return nil
}

// SameTrustRoot reports whether two ServerIdentity values share the same valid cryptographic trust root.
func (s ServerIdentity) SameTrustRoot(other ServerIdentity) bool {
	return s.PinnedTrustRoot.Valid() && s.PinnedTrustRoot == other.PinnedTrustRoot
}

// MeshPrincipal uniquely identifies an account across coordination servers without colliding on UserID.
type MeshPrincipal struct {
	ServerFingerprint SHA256Fingerprint `json:"serverFingerprint"`
	UserID            string            `json:"userId"`
}

// Validate checks that both ServerFingerprint and UserID are well-formed.
func (p MeshPrincipal) Validate() error {
	if !p.ServerFingerprint.Valid() {
		return fmt.Errorf("invalid principal serverFingerprint %q", p.ServerFingerprint)
	}
	if !ValidImmutableUserID(p.UserID) {
		return fmt.Errorf("invalid principal userId %q", p.UserID)
	}
	return nil
}

func isLowerHex(b byte) bool {
	return (b >= '0' && b <= '9') || (b >= 'a' && b <= 'f')
}

func isLowerHexN(s string, n int) bool {
	if len(s) != n {
		return false
	}
	for i := 0; i < len(s); i++ {
		if !isLowerHex(s[i]) {
			return false
		}
	}
	return true
}

func isLowerUUIDv4(s string) bool {
	if len(s) != 36 {
		return false
	}
	for i := 0; i < 36; i++ {
		switch i {
		case 8, 13, 18, 23:
			if s[i] != '-' {
				return false
			}
		case 14:
			if s[i] != '4' {
				return false
			}
		case 19:
			if s[i] != '8' && s[i] != '9' && s[i] != 'a' && s[i] != 'b' {
				return false
			}
		default:
			if !isLowerHex(s[i]) {
				return false
			}
		}
	}
	return true
}

func isPrefixedUUIDv4OrHex32(s, prefix string) bool {
	if !strings.HasPrefix(s, prefix) {
		return false
	}
	body := s[len(prefix):]
	return isLowerUUIDv4(body) || isLowerHexN(body, 32)
}

func unmarshalPrefixedID(data []byte, field, prefix string, dst *string) error {
	s, err := unmarshalStrictJSONString(data, field)
	if err != nil {
		return err
	}
	if !isPrefixedUUIDv4OrHex32(s, prefix) {
		return fmt.Errorf("invalid %s %q", field, s)
	}
	*dst = s
	return nil
}
