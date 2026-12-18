package sshcore

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/asn1"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"math/big"
	"os"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
)

type externalSSHSigner struct {
	mu     sync.Mutex
	ctx    context.Context
	pub    ssh.PublicKey
	keyRef string
	signFn ExternalSignFunc
	state  *endpointAuth
}

func (s *externalSSHSigner) revoke() {
	if s == nil {
		return
	}
	s.mu.Lock()
	s.signFn = nil
	s.mu.Unlock()
}

// NewExternalSSHSigner creates an ssh.AlgorithmSigner backed by an external hardware signer
// (such as Apple Secure Enclave P-256 or a FIDO2 sk-* hardware token).
func NewExternalSSHSigner(ctx context.Context, pub ssh.PublicKey, keyRef string, signFn ExternalSignFunc) ssh.Signer {
	return newExternalSSHSignerWithState(ctx, pub, keyRef, signFn, nil)
}

func newExternalSSHSignerWithState(ctx context.Context, pub ssh.PublicKey, keyRef string, signFn ExternalSignFunc, state *endpointAuth) ssh.Signer {
	if ctx == nil {
		ctx = context.Background()
	}
	signer := &externalSSHSigner{
		ctx:    ctx,
		pub:    pub,
		keyRef: strings.TrimSpace(keyRef),
		signFn: signFn,
		state:  state,
	}
	state.noteExternal(signer, signer.keyRef)
	return signer
}

func (s *externalSSHSigner) PublicKey() ssh.PublicKey {
	return s.pub
}

func (s *externalSSHSigner) Sign(rand io.Reader, data []byte) (*ssh.Signature, error) {
	return s.SignWithAlgorithm(rand, data, "")
}

func (s *externalSSHSigner) SignWithAlgorithm(_ io.Reader, data []byte, algorithm string) (*ssh.Signature, error) {
	if aerr := s.state.abortedErr(); aerr != nil {
		return nil, aerr
	}
	s.mu.Lock()
	signFn := s.signFn
	s.mu.Unlock()
	if signFn == nil {
		if aerr := s.state.abortedErr(); aerr != nil {
			return nil, aerr
		}
		return nil, fmt.Errorf("%w: external SSH signer callback is not configured", ErrAuthFailed)
	}
	algo := strings.TrimSpace(algorithm)
	if algo == "" {
		algo = s.pub.Type()
	}
	sig, err := signFn(s.ctx, s.keyRef, s.pub, data, algo)
	if err != nil {
		s.state.abort(err)
		return nil, err
	}
	if sig == nil {
		err = fmt.Errorf("%w: external SSH signer returned nil signature", ErrAuthFailed)
		s.state.abort(err)
		return nil, err
	}
	if err := s.pub.Verify(data, sig); err != nil {
		verifyErr := fmt.Errorf("%w: external signature verification failed for %s: %v", ErrAuthFailed, s.keyRef, err)
		s.state.abort(verifyErr)
		return nil, verifyErr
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
		parsedData, err := parseRFC4252PublicKeySignPayload(data)
		if err != nil {
			return nil, fmt.Errorf("%w: %v", ErrAuthFailed, err)
		}
		presentedKey, err := ssh.ParsePublicKey(parsedData.KeyBlob)
		if err != nil {
			return nil, fmt.Errorf("%w: invalid key blob in signing payload: %v", ErrAuthFailed, err)
		}
		if cert, isCert := presentedKey.(*ssh.Certificate); isCert {
			if cert.Key == nil || !bytes.Equal(cert.Key.Marshal(), pub.Marshal()) {
				return nil, fmt.Errorf("%w: certificate in signing payload does not match external key %s", ErrAuthFailed, keyRef)
			}
		} else if !bytes.Equal(parsedData.KeyBlob, pub.Marshal()) {
			return nil, fmt.Errorf("%w: key blob in signing payload does not match external key %s", ErrAuthFailed, keyRef)
		}
		sum := sha256.Sum256(parsedData.KeyBlob)
		fp := "SHA256:" + base64.RawStdEncoding.EncodeToString(sum[:])
		signReq := &ExternalSignRequest{
			SessionIdentifier: base64.StdEncoding.EncodeToString(parsedData.SessionID),
			User:              parsedData.User,
			Service:           parsedData.Service,
			Algorithm:         parsedData.Algorithm,
			KeyRef:            keyRef,
			Fingerprint:       fp,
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
			Algorithm:   parsedData.Algorithm,
			Fingerprint: fp,
			Title:       "使用硬件安全密钥签名",
			Instruction: keyRef,
			SignRequest: signReq,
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
			return nil, fmt.Errorf("%w: decode external signature payload", ErrAuthFailed)
		}
		signAlgo := strings.TrimSpace(algorithm)
		if signAlgo == "" {
			signAlgo = pub.Type()
		}
		sig, err := DecodeExternalSSHSignature(pub, signAlgo, rawBytes)
		if err != nil {
			return nil, fmt.Errorf("%w: %v", ErrAuthFailed, err)
		}
		if err := pub.Verify(data, sig); err != nil {
			return nil, fmt.Errorf("%w: external signature verification failed", ErrAuthFailed)
		}
		return sig, nil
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
	state *endpointAuth,
	certs map[string]string,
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
		if _, isCert := parsed.(*ssh.Certificate); isCert {
			return nil, fmt.Errorf("%w: external key %q publicKey must not contain a certificate", ErrInvalidRequest, item.KeyRef)
		}
		signer := newExternalSSHSignerWithState(ctx, parsed, item.KeyRef, signFn, state)
		if certText := strings.TrimSpace(certs[item.KeyRef]); strings.TrimSpace(item.CertificateFingerprint) != "" {
			cert, cerr := parseUserCertificateAuthorizedKey([]byte(certText))
			if cerr != nil {
				return nil, fmt.Errorf("parse external certificate %q: %w", item.KeyRef, cerr)
			}
			if want := strings.TrimSpace(item.CertificateFingerprint); want != "" && ssh.FingerprintSHA256(cert) != want {
				return nil, fmt.Errorf("%w: external key %q certificate does not match the declared certificateFingerprint", ErrInvalidRequest, item.KeyRef)
			}
			certSigner, cerr := ssh.NewCertSigner(cert, signer)
			if cerr != nil {
				return nil, fmt.Errorf("wrap external certificate %q: %w", item.KeyRef, cerr)
			}
			state.noteExternal(certSigner, item.KeyRef)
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
		return nil, fmt.Errorf("%w: SSH certificate is empty", ErrAuthRequired)
	}
	pub, _, _, _, err := ssh.ParseAuthorizedKey(trimmed)
	if err != nil {
		return nil, fmt.Errorf("%w: parse SSH certificate: %v", ErrAuthRequired, err)
	}
	cert, ok := pub.(*ssh.Certificate)
	if !ok {
		return nil, fmt.Errorf("%w: public key is not an OpenSSH certificate", ErrAuthRequired)
	}
	if cert.CertType != ssh.UserCert {
		return nil, fmt.Errorf("%w: unexpected SSH certificate type %d (expected user certificate)", ErrAuthRequired, cert.CertType)
	}
	now := uint64(time.Now().Unix())
	if cert.ValidAfter != 0 && now < cert.ValidAfter {
		return nil, fmt.Errorf("%w: SSH user certificate is not yet valid", ErrAuthRequired)
	}
	if cert.ValidBefore != ssh.CertTimeInfinity && cert.ValidBefore != 0 && now >= cert.ValidBefore {
		return nil, fmt.Errorf("%w: SSH user certificate has expired", ErrAuthRequired)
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
			if errors.Is(err, os.ErrNotExist) || errors.Is(err, os.ErrPermission) || isDirPath(expanded) {
				return nil, fmt.Errorf("%w: read SSH certificate %s: %v", ErrAuthRequired, expanded, err)
			}
			return nil, fmt.Errorf("read SSH certificate %s: %w", expanded, err)
		}
		defer clear(raw)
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
	defer clear(raw)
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
			// The certificate replaces the bare key: a declared certificate
			// is never downgraded to its key (K1-4).
			out = append(out, cs)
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
