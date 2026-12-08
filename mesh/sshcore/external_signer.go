package sshcore

import (
	"bytes"
	"context"
	"encoding/asn1"
	"encoding/base64"
	"encoding/binary"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	"os"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

type externalSSHSigner struct {
	ctx    context.Context
	pub    ssh.PublicKey
	keyRef string
	signFn ExternalSignFunc
}

// NewExternalSSHSigner creates an ssh.AlgorithmSigner backed by an external hardware signer
// (such as Apple Secure Enclave P-256 or a FIDO2 sk-* hardware token).
func NewExternalSSHSigner(ctx context.Context, pub ssh.PublicKey, keyRef string, signFn ExternalSignFunc) ssh.Signer {
	if ctx == nil {
		ctx = context.Background()
	}
	return &externalSSHSigner{
		ctx:    ctx,
		pub:    pub,
		keyRef: strings.TrimSpace(keyRef),
		signFn: signFn,
	}
}

func (s *externalSSHSigner) PublicKey() ssh.PublicKey {
	return s.pub
}

func (s *externalSSHSigner) Sign(rand io.Reader, data []byte) (*ssh.Signature, error) {
	return s.SignWithAlgorithm(rand, data, "")
}

func (s *externalSSHSigner) SignWithAlgorithm(_ io.Reader, data []byte, algorithm string) (*ssh.Signature, error) {
	if s.signFn == nil {
		return nil, errors.New("external SSH signer callback is not configured")
	}
	algo := strings.TrimSpace(algorithm)
	if algo == "" {
		algo = s.pub.Type()
	}
	sig, err := s.signFn(s.ctx, s.keyRef, s.pub, data, algo)
	if err != nil {
		return nil, err
	}
	if sig == nil {
		return nil, errors.New("external SSH signer returned nil signature")
	}
	if err := s.pub.Verify(data, sig); err != nil {
		return nil, fmt.Errorf("external signature verification failed for %s: %w", s.keyRef, err)
	}
	return sig, nil
}

// BrokerExternalSignFunc routes hardware signing challenges over PromptAsker (`kind: "externalSign"`)
// so Swift CryptoKit.SecureEnclave (macOS & iOS) can sign challenges in-memory with TouchID/FaceID
// without any private key material ever leaving the Secure Enclave.
func BrokerExternalSignFunc(
	broker PromptAsker,
	sessionID string,
	host string,
	port int,
	username string,
) ExternalSignFunc {
	return brokerExternalSignFuncWithMeta(broker, sessionID, "", nil, host, port, username)
}

func brokerExternalSignFuncWithMeta(
	broker PromptAsker,
	sessionID string,
	serverID string,
	jumpHop *int,
	host string,
	port int,
	username string,
) ExternalSignFunc {
	if broker == nil {
		return nil
	}
	sid := strings.TrimSpace(serverID)
	hopCopy := cloneIntPtr(jumpHop)
	return func(ctx context.Context, keyRef string, pub ssh.PublicKey, data []byte, algorithm string) (*ssh.Signature, error) {
		algo := strings.TrimSpace(algorithm)
		if algo == "" {
			algo = pub.Type()
		}
		resp, err := broker.Ask(ctx, PromptItem{
			SessionID:   sessionID,
			ServerID:    sid,
			JumpHop:     cloneIntPtr(hopCopy),
			Kind:        PromptExternalSign,
			Host:        host,
			Port:        port,
			Username:    username,
			KeyRef:      keyRef,
			Algorithm:   algo,
			Fingerprint: ssh.FingerprintSHA256(pub),
			Title:       "使用硬件安全密钥签名",
			Instruction: keyRef,
			PromptText:  base64.StdEncoding.EncodeToString(data),
			Echo:        false,
		})
		if err != nil {
			return nil, err
		}
		if !resp.Accepted {
			return nil, ErrPromptCancelled
		}
		rawBytes, err := base64.StdEncoding.DecodeString(strings.TrimSpace(resp.Secret))
		if err != nil || len(rawBytes) == 0 {
			return nil, fmt.Errorf("decode external signature payload: %w", err)
		}
		return DecodeExternalSSHSignature(pub, algo, rawBytes)
	}
}

// DecodeExternalSSHSignature decodes either a full OpenSSH wire signature (`string format || string blob`),
// a 64-byte raw IEEE P1363 P-256 `(r || s)` signature, or an ASN.1 DER ECDSA signature into *ssh.Signature.
func DecodeExternalSSHSignature(pub ssh.PublicKey, algorithm string, raw []byte) (*ssh.Signature, error) {
	var wireSig ssh.Signature
	if err := ssh.Unmarshal(raw, &wireSig); err == nil && wireSig.Format != "" && len(wireSig.Blob) > 0 {
		return &wireSig, nil
	}

	keyType := pub.Type()
	algo := strings.TrimSpace(algorithm)
	if algo == "" {
		algo = keyType
	}

	if keyType == ssh.KeyAlgoECDSA256 || algo == ssh.KeyAlgoECDSA256 {
		type ecdsaBlob struct {
			R *big.Int
			S *big.Int
		}
		// 64-byte raw P1363 (CryptoKit P256.Signing.ECDSASignature.rawRepresentation)
		if len(raw) == 64 {
			r := new(big.Int).SetBytes(raw[:32])
			s := new(big.Int).SetBytes(raw[32:])
			return &ssh.Signature{
				Format: ssh.KeyAlgoECDSA256,
				Blob:   ssh.Marshal(ecdsaBlob{R: r, S: s}),
			}, nil
		}
		// ASN.1 DER ECDSA signature (CryptoKit derRepresentation / Security.framework)
		var der ecdsaBlob
		if rest, err := asn1.Unmarshal(raw, &der); err == nil && len(rest) == 0 && der.R != nil && der.S != nil {
			return &ssh.Signature{
				Format: ssh.KeyAlgoECDSA256,
				Blob:   ssh.Marshal(ecdsaBlob{R: der.R, S: der.S}),
			}, nil
		}
	}

	if keyType == ssh.KeyAlgoED25519 && len(raw) == 64 {
		return &ssh.Signature{
			Format: ssh.KeyAlgoED25519,
			Blob:   append([]byte(nil), raw...),
		}, nil
	}

	return nil, errors.New("unsupported external SSH signature encoding")
}

func buildExternalKeySigners(
	ctx context.Context,
	specs []ExternalKeySpec,
	signFn ExternalSignFunc,
) ([]ssh.Signer, error) {
	if len(specs) == 0 || signFn == nil {
		return nil, nil
	}
	var out []ssh.Signer
	for _, item := range specs {
		pubLine := strings.TrimSpace(item.PublicKey)
		if pubLine == "" {
			continue
		}
		parsed, _, _, _, err := ssh.ParseAuthorizedKey([]byte(pubLine))
		if err != nil {
			return nil, fmt.Errorf("parse external public key %q: %w", item.KeyRef, err)
		}
		basePub := parsed
		var inlineCert *ssh.Certificate
		if cert, ok := parsed.(*ssh.Certificate); ok {
			if cert.CertType != ssh.UserCert {
				return nil, fmt.Errorf("external certificate %q is not an SSH user certificate", item.KeyRef)
			}
			inlineCert = cert
			basePub = cert.Key
		}
		signer := NewExternalSSHSigner(ctx, basePub, item.KeyRef, signFn)
		if inlineCert != nil {
			certSigner, cerr := ssh.NewCertSigner(inlineCert, signer)
			if cerr != nil {
				return nil, fmt.Errorf("wrap inline external certificate %q: %w", item.KeyRef, cerr)
			}
			out = append(out, certSigner)
			continue
		}
		if certText := strings.TrimSpace(item.Certificate); certText != "" {
			cert, cerr := parseUserCertificateAuthorizedKey([]byte(certText))
			if cerr != nil {
				return nil, fmt.Errorf("parse external certificate %q: %w", item.KeyRef, cerr)
			}
			certSigner, cerr := ssh.NewCertSigner(cert, signer)
			if cerr != nil {
				return nil, fmt.Errorf("wrap external certificate %q: %w", item.KeyRef, cerr)
			}
			out = append(out, certSigner)
			continue
		}
		out = append(out, signer)
	}
	return out, nil
}

func parseUserCertificateAuthorizedKey(raw []byte) (*ssh.Certificate, error) {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return nil, errors.New("SSH certificate is empty")
	}
	pub, _, _, _, err := ssh.ParseAuthorizedKey(trimmed)
	if err != nil {
		return nil, fmt.Errorf("parse SSH certificate: %w", err)
	}
	cert, ok := pub.(*ssh.Certificate)
	if !ok {
		return nil, errors.New("public key is not an OpenSSH certificate")
	}
	if cert.CertType != ssh.UserCert {
		return nil, fmt.Errorf("unexpected SSH certificate type %d (expected user certificate)", cert.CertType)
	}
	now := uint64(time.Now().Unix())
	if cert.ValidAfter != 0 && now < cert.ValidAfter {
		return nil, errors.New("SSH user certificate is not yet valid")
	}
	if cert.ValidBefore != ssh.CertTimeInfinity && cert.ValidBefore != 0 && now >= cert.ValidBefore {
		return nil, errors.New("SSH user certificate has expired")
	}
	return cert, nil
}

func resolveExplicitCertificate(certPEM, certPath string) (*ssh.Certificate, error) {
	if strings.TrimSpace(certPEM) != "" {
		return parseUserCertificateAuthorizedKey([]byte(certPEM))
	}
	if strings.TrimSpace(certPath) != "" {
		expanded := ExpandPath(certPath)
		raw, err := os.ReadFile(expanded)
		if err != nil {
			return nil, fmt.Errorf("read SSH certificate %s: %w", expanded, err)
		}
		return parseUserCertificateAuthorizedKey(raw)
	}
	return nil, nil
}

func discoverCompanionUserCert(privateKeyPath string, basePub ssh.PublicKey) *ssh.Certificate {
	expanded := ExpandPath(privateKeyPath)
	if expanded == "" || strings.HasPrefix(strings.ToLower(expanded), "keychain://") || strings.HasPrefix(strings.ToLower(expanded), "se://") {
		return nil
	}
	certFile := strings.TrimSuffix(expanded, ".pub") + "-cert.pub"
	raw, err := os.ReadFile(certFile)
	if err != nil {
		return nil
	}
	cert, err := parseUserCertificateAuthorizedKey(raw)
	if err != nil {
		return nil
	}
	if basePub != nil && !bytes.Equal(cert.Key.Marshal(), basePub.Marshal()) {
		return nil
	}
	return cert
}

// attachCertificatesToSigners wraps matching signers in ssh.NewCertSigner when an explicit
// user certificate is configured, keeping unmatched signers intact (or failing closed if
// an explicit certificate matches none of the configured signers).
func attachExplicitCertificateToSigners(signers []ssh.Signer, cert *ssh.Certificate) ([]ssh.Signer, error) {
	if cert == nil {
		return signers, nil
	}
	wantBlob := cert.Key.Marshal()
	var out []ssh.Signer
	matched := false
	for _, s := range signers {
		if s == nil {
			continue
		}
		sPub := s.PublicKey()
		if existingCert, ok := sPub.(*ssh.Certificate); ok {
			if bytes.Equal(existingCert.Marshal(), cert.Marshal()) {
				matched = true
			}
			out = append(out, s)
			continue
		}
		if bytes.Equal(sPub.Marshal(), wantBlob) {
			cs, err := ssh.NewCertSigner(cert, s)
			if err != nil {
				return nil, fmt.Errorf("bind SSH user certificate: %w", err)
			}
			out = append(out, cs)
			out = append(out, s)
			matched = true
		} else {
			out = append(out, s)
		}
	}
	if !matched {
		return nil, fmt.Errorf("%w: SSH user certificate public key (%s) does not match any configured private/hardware key", ErrAuthFailed, ssh.FingerprintSHA256(cert.Key))
	}
	return out, nil
}

// extractFIDO2SKPublicKeyFromOpenSSHPrivateKey extracts the unencrypted public key embedded
// in an `OPENSSH PRIVATE KEY` (`openssh-key-v1`) stub (or companion `.pub` file) when the key
// uses `sk-ssh-ed25519@openssh.com` or `sk-ecdsa-sha2-nistp256@openssh.com`.
func extractFIDO2SKPublicKeyFromPrivateKeyStub(pemBytes []byte, privateKeyPath string) (ssh.PublicKey, bool) {
	if len(pemBytes) > 0 {
		if block, _ := pem.Decode(pemBytes); block != nil && block.Type == "OPENSSH PRIVATE KEY" {
			if pub, ok := parseOpenSSHKeyV1FirstPublicKey(block.Bytes); ok && isFIDO2SecurityKeyType(pub.Type()) {
				return pub, true
			}
		}
	}
	expanded := ExpandPath(privateKeyPath)
	if expanded != "" {
		pubPath := expanded
		if !strings.HasSuffix(pubPath, ".pub") {
			pubPath += ".pub"
		}
		if rawPub, err := os.ReadFile(pubPath); err == nil {
			if pub, _, _, _, perr := ssh.ParseAuthorizedKey(bytes.TrimSpace(rawPub)); perr == nil {
				if cert, ok := pub.(*ssh.Certificate); ok {
					pub = cert.Key
				}
				if isFIDO2SecurityKeyType(pub.Type()) {
					return pub, true
				}
			}
		}
	}
	return nil, false
}

func isFIDO2SecurityKeyType(keyType string) bool {
	return keyType == ssh.KeyAlgoSKED25519 || keyType == ssh.KeyAlgoSKECDSA256
}

func parseOpenSSHKeyV1FirstPublicKey(raw []byte) (ssh.PublicKey, bool) {
	const magic = "openssh-key-v1\x00"
	if !bytes.HasPrefix(raw, []byte(magic)) {
		return nil, false
	}
	r := raw[len(magic):]
	// ciphername (string), kdfname (string), kdfoptions (string), numKeys (uint32), pubKey0 (string)
	for i := 0; i < 3; i++ {
		var ok bool
		_, r, ok = readSSHWireBytes(r)
		if !ok {
			return nil, false
		}
	}
	if len(r) < 4 {
		return nil, false
	}
	numKeys := binary.BigEndian.Uint32(r[:4])
	r = r[4:]
	if numKeys < 1 {
		return nil, false
	}
	pubBlob, _, ok := readSSHWireBytes(r)
	if !ok || len(pubBlob) == 0 {
		return nil, false
	}
	pub, err := ssh.ParsePublicKey(pubBlob)
	if err != nil {
		return nil, false
	}
	return pub, true
}

func readSSHWireBytes(b []byte) ([]byte, []byte, bool) {
	if len(b) < 4 {
		return nil, nil, false
	}
	n := binary.BigEndian.Uint32(b[:4])
	b = b[4:]
	if uint64(len(b)) < uint64(n) {
		return nil, nil, false
	}
	return b[:n], b[n:], true
}
