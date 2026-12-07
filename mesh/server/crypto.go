package server

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/golang-jwt/jwt/v5"
	"golang.org/x/crypto/argon2"

	"sshmon/mesh/proto"
)

const (
	argonTime    uint32 = 1
	argonMemory  uint32 = 32 * 1024 // 32 MiB
	argonThreads uint8  = 4
	argonKeyLen  uint32 = 32
	argonSaltLen        = 16

	accessTokenTTL  = 2 * time.Hour
	refreshTokenTTL = 30 * 24 * time.Hour

	shareCodeAlphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
)

// HashPassword hashes a plaintext password with Argon2id and encodes it in standard PHC format.
func HashPassword(password string) (string, error) {
	salt := make([]byte, argonSaltLen)
	if _, err := rand.Read(salt); err != nil {
		return "", fmt.Errorf("generate salt: %w", err)
	}
	key := argon2.IDKey([]byte(password), salt, argonTime, argonMemory, argonThreads, argonKeyLen)
	b64Salt := base64.RawStdEncoding.EncodeToString(salt)
	b64Key := base64.RawStdEncoding.EncodeToString(key)
	return fmt.Sprintf("$argon2id$v=%d$m=%d,t=%d,p=%d$%s$%s",
		argon2.Version, argonMemory, argonTime, argonThreads, b64Salt, b64Key), nil
}

// VerifyPassword checks a plaintext password against a PHC-formatted Argon2id hash in constant time.
func VerifyPassword(password, encodedHash string) (bool, error) {
	parts := strings.Split(encodedHash, "$")
	if len(parts) != 6 || parts[1] != "argon2id" {
		return false, errors.New("invalid argon2id hash format")
	}
	var version int
	if _, err := fmt.Sscanf(parts[2], "v=%d", &version); err != nil {
		return false, fmt.Errorf("parse argon2 version: %w", err)
	}
	var memory, iterations uint32
	var parallelism uint8
	if _, err := fmt.Sscanf(parts[3], "m=%d,t=%d,p=%d", &memory, &iterations, &parallelism); err != nil {
		return false, fmt.Errorf("parse argon2 params: %w", err)
	}
	salt, err := base64.RawStdEncoding.DecodeString(parts[4])
	if err != nil {
		return false, fmt.Errorf("decode salt: %w", err)
	}
	expectedKey, err := base64.RawStdEncoding.DecodeString(parts[5])
	if err != nil {
		return false, fmt.Errorf("decode hash: %w", err)
	}
	if len(expectedKey) == 0 {
		return false, errors.New("empty hash key")
	}
	computed := argon2.IDKey([]byte(password), salt, iterations, memory, parallelism, uint32(len(expectedKey)))
	return subtle.ConstantTimeCompare(computed, expectedKey) == 1, nil
}

type accessClaims struct {
	Username     string `json:"usr"`
	Role         string `json:"role"`
	TokenVersion int    `json:"ver,omitempty"`
	jwt.RegisteredClaims
}

func effectiveTokenVersion(v int) int {
	if v <= 0 {
		return 1
	}
	return v
}

func issueAccessToken(user *UserModel, priv ed25519.PrivateKey, now time.Time) (string, time.Time, error) {
	exp := now.Add(accessTokenTTL)
	claims := accessClaims{
		Username:     user.Username,
		Role:         user.Role,
		TokenVersion: effectiveTokenVersion(user.TokenVersion),
		RegisteredClaims: jwt.RegisteredClaims{
			Subject:   user.ID,
			IssuedAt:  jwt.NewNumericDate(now),
			ExpiresAt: jwt.NewNumericDate(exp),
			Issuer:    proto.ServerIssuerName,
		},
	}
	tok := jwt.NewWithClaims(jwt.SigningMethodEdDSA, claims)
	signed, err := tok.SignedString(priv)
	if err != nil {
		return "", time.Time{}, err
	}
	return signed, exp, nil
}

func verifyAccessToken(tokenStr string, pub ed25519.PublicKey) (*accessClaims, error) {
	var claims accessClaims
	tok, err := jwt.ParseWithClaims(tokenStr, &claims, func(t *jwt.Token) (any, error) {
		if _, ok := t.Method.(*jwt.SigningMethodEd25519); !ok {
			return nil, fmt.Errorf("unexpected jwt signing method: %v", t.Header["alg"])
		}
		return pub, nil
	})
	if err != nil || !tok.Valid {
		if err != nil {
			return nil, err
		}
		return nil, errors.New("invalid access token")
	}
	if claims.Subject == "" {
		return nil, errors.New("missing token subject")
	}
	return &claims, nil
}

func generateRefreshToken() (rawToken string, tokenHash string, err error) {
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return "", "", err
	}
	rawToken = base64.RawURLEncoding.EncodeToString(buf)
	return rawToken, hashRefreshToken(rawToken), nil
}

func hashRefreshToken(rawToken string) string {
	sum := sha256.Sum256([]byte(rawToken))
	return hex.EncodeToString(sum[:])
}

// GenerateShareCode creates an unambiguous code shaped <ShareCodePrefix>XXXX-XXXX (e.g. AT-XXXX-XXXX).
func GenerateShareCode() (string, error) {
	var b [8]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	prefix := proto.ShareCodePrefix
	out := make([]byte, len(prefix)+9)
	copy(out, prefix)
	offset := len(prefix)
	for i := 0; i < 4; i++ {
		out[offset+i] = shareCodeAlphabet[int(b[i])%len(shareCodeAlphabet)]
	}
	out[offset+4] = '-'
	for i := 0; i < 4; i++ {
		out[offset+5+i] = shareCodeAlphabet[int(b[4+i])%len(shareCodeAlphabet)]
	}
	return string(out), nil
}
