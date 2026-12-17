package sshcore

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"

	"golang.org/x/crypto/ssh"
)

func parsePrivateKeyBytes(
	ctx context.Context,
	pemBytes []byte,
	keyDesc string,
	spec authSpec,
	broker PromptAsker,
	sessionID string,
	state *endpointAuth,
) (ssh.Signer, error) {
	signer, err := ssh.ParsePrivateKey(pemBytes)
	if err == nil {
		return signer, nil
	}
	var pmErr *ssh.PassphraseMissingError
	if !errors.As(err, &pmErr) {
		return nil, fmt.Errorf("parse private key: %w", err)
	}
	if spec.Passphrase == "" && spec.pull != nil {
		r, err := spec.pull.get(ctx, NeedPassphrase)
		if err != nil {
			return nil, err
		}
		spec.Passphrase = r.Passphrase
	}
	if spec.Passphrase != "" {
		pp := []byte(spec.Passphrase)
		defer clear(pp)
		return ssh.ParsePrivateKeyWithPassphrase(pemBytes, pp)
	}
	if broker == nil {
		return nil, ErrPassphraseRequired
	}

	resp, perr := broker.Ask(ctx, PromptItem{
		SessionID:  sessionID,
		ServerID:   spec.ServerID,
		JumpHop:    cloneIntPtr(spec.JumpHop),
		Kind:       PromptPassphrase,
		Host:       spec.Host,
		Port:       spec.Port,
		Username:   spec.Username,
		Title:      "输入私钥口令",
		PromptText: fmt.Sprintf("Enter passphrase for key '%s':", keyDesc),
		Echo:       false,
	})
	if perr != nil {
		abortIfTerminalPromptErr(state, perr)
		return nil, perr
	}
	if !resp.Accepted {
		state.abort(ErrPromptCancelled)
		return nil, ErrPromptCancelled
	}
	ppBuf := []byte(resp.Secret)
	signer, err = ssh.ParsePrivateKeyWithPassphrase(pemBytes, ppBuf)
	clear(ppBuf)
	if err != nil {
		return nil, fmt.Errorf("parse private key with passphrase: %w", err)
	}
	return signer, nil
}

func wrapCompanionCertIfPresent(privateKeyPath string, baseSigner ssh.Signer) []ssh.Signer {
	if baseSigner == nil {
		return nil
	}
	if cert := discoverCompanionUserCert(privateKeyPath, baseSigner.PublicKey()); cert != nil {
		if cs, err := ssh.NewCertSigner(cert, baseSigner); err == nil {
			return []ssh.Signer{cs, baseSigner}
		}
	}
	return []ssh.Signer{baseSigner}
}

func deduplicateSigners(signers []ssh.Signer) []ssh.Signer {
	if len(signers) <= 1 {
		return signers
	}
	out := make([]ssh.Signer, 0, len(signers))
	var seen [][]byte
	for _, s := range signers {
		if s == nil || s.PublicKey() == nil {
			continue
		}
		blob := s.PublicKey().Marshal()
		dup := false
		for _, prev := range seen {
			if bytes.Equal(prev, blob) {
				dup = true
				break
			}
		}
		if !dup {
			seen = append(seen, blob)
			out = append(out, s)
		}
	}
	return out
}

func hasExplicitKeyMaterial(spec authSpec) bool {
	if len(spec.ExternalKeys) > 0 ||
		spec.RequireInlinePrivateKey ||
		spec.RequireInlineCertificate ||
		strings.TrimSpace(spec.PrivateKeyPEM) != "" ||
		strings.TrimSpace(spec.PrivateKeyPath) != "" ||
		strings.TrimSpace(spec.CertificatePEM) != "" ||
		strings.TrimSpace(spec.CertificatePath) != "" {
		return true
	}
	for _, f := range spec.IdentityFiles {
		if strings.TrimSpace(f) != "" {
			return true
		}
	}
	return false
}

// Only declared, fingerprint-bound external certificates may be used.
func externalCertificates(ctx context.Context, spec authSpec) (map[string]string, error) {
	var certs map[string]string
	for _, k := range spec.ExternalKeys {
		if strings.TrimSpace(k.CertificateFingerprint) == "" {
			continue
		}
		if certs == nil {
			r, err := spec.pull.get(ctx, NeedExternalCertificates)
			if err != nil {
				return nil, err
			}
			certs = r.ExternalKeyCertificates
		}
		if strings.TrimSpace(certs[k.KeyRef]) == "" {
			return nil, ErrCredentialsRequired
		}
	}
	return certs, nil
}

func matchAgentSignerByAuthorizedKey(expectedPubLine string, lazyAgent func() []ssh.Signer) ssh.Signer {
	trimmed := strings.TrimSpace(expectedPubLine)
	if trimmed == "" || lazyAgent == nil {
		return nil
	}
	expPub, _, _, _, err := ssh.ParseAuthorizedKey([]byte(trimmed))
	if err != nil || expPub == nil {
		return nil
	}
	wantBlob := expPub.Marshal()
	for _, ag := range lazyAgent() {
		if ag == nil || ag.PublicKey() == nil {
			continue
		}
		pub := ag.PublicKey()
		if cert, ok := pub.(*ssh.Certificate); ok && cert.Key != nil {
			pub = cert.Key
		}
		if bytes.Equal(pub.Marshal(), wantBlob) {
			return ag
		}
	}
	return nil
}

func loadConfiguredKeySigners(
	ctx context.Context,
	spec authSpec,
	broker PromptAsker,
	sessionID string,
	lazyAgent func() []ssh.Signer,
	state *endpointAuth,
) ([]ssh.Signer, error) {
	var signers []ssh.Signer

	// 1. Hardware-bound external keys (Apple Secure Enclave P-256 / FIDO2 sk-*).
	if len(spec.ExternalKeys) > 0 {
		if spec.ExternalSign == nil {
			return nil, fmt.Errorf("%w: hardware external key %q requires an active ExternalSign bridge", ErrAuthRequired, spec.ExternalKeys[0].KeyRef)
		}
		certs, err := externalCertificates(ctx, spec)
		if err != nil {
			return nil, err
		}
		extSigners, err := buildExternalKeySigners(ctx, spec.ExternalKeys, spec.ExternalSign, state, certs)
		if err != nil {
			return nil, err
		}
		signers = append(signers, extSigners...)
	}

	resolvePEMOrSK := func(pemBytes []byte, keyPath string, keyDesc string) ([]ssh.Signer, error) {
		if skPub, ok := extractFIDO2SKPublicKeyFromPrivateKeyStub(pemBytes, keyPath); ok {
			skBlob := skPub.Marshal()
			for _, ag := range lazyAgent() {
				if ag != nil && ag.PublicKey() != nil && bytes.Equal(ag.PublicKey().Marshal(), skBlob) {
					return wrapCompanionCertIfPresent(keyPath, ag), nil
				}
			}
			if spec.ExternalSign != nil {
				ref := strings.TrimSpace(keyPath)
				if ref == "" {
					ref = "fido2:" + ssh.FingerprintSHA256(skPub)
				}
				return wrapCompanionCertIfPresent(keyPath, newExternalSSHSignerWithState(ctx, skPub, ref, spec.ExternalSign, state)), nil
			}
			return nil, fmt.Errorf("%w: FIDO2 security key (%s) requires SSH agent (SSH_AUTH_SOCK / IdentityAgent) or hardware signer", ErrAuthRequired, skPub.Type())
		}
		baseSigner, err := parsePrivateKeyBytes(ctx, pemBytes, keyDesc, spec, broker, sessionID, state)
		if err != nil {
			return nil, err
		}
		return wrapCompanionCertIfPresent(keyPath, baseSigner), nil
	}

	if spec.RequireInlinePrivateKey && spec.PrivateKeyPEM == "" {
		// A matching agent can satisfy an inline declaration without exporting a key.
		if signer := matchAgentSignerByAuthorizedKey(spec.ExpectedPublicKey, lazyAgent); signer != nil {
			signers = append(signers, wrapCompanionCertIfPresent(spec.PrivateKeyPath, signer)...)
		} else {
			r, err := spec.pull.get(ctx, NeedPrivateKey)
			if err != nil {
				return nil, err
			}
			if r.PrivateKeyPEM == "" {
				return nil, ErrCredentialsRequired
			}
			spec.PrivateKeyPEM = r.PrivateKeyPEM
		}
	}
	// 2. Inline PrivateKeyPEM (Keychain / security-scoped bookmark / iOS Keychain).
	if strings.TrimSpace(spec.PrivateKeyPEM) != "" {
		desc := "inline key"
		if strings.TrimSpace(spec.PrivateKeyPath) != "" {
			desc = ExpandPath(spec.PrivateKeyPath)
		}
		pemBytes := []byte(strings.TrimSpace(spec.PrivateKeyPEM))
		loaded, err := resolvePEMOrSK(pemBytes, spec.PrivateKeyPath, desc)
		clear(pemBytes)
		if err != nil {
			return nil, err
		}
		if expected := strings.TrimSpace(spec.ExpectedPublicKey); expected != "" && len(loaded) > 0 {
			expPub, _, _, _, perr := ssh.ParseAuthorizedKey([]byte(expected))
			if perr != nil {
				return nil, fmt.Errorf("%w: invalid declared inlineIdentity.publicKey", ErrInvalidRequest)
			}
			matched := false
			for _, s := range loaded {
				if s == nil || s.PublicKey() == nil {
					continue
				}
				pub := s.PublicKey()
				if cert, ok := pub.(*ssh.Certificate); ok {
					pub = cert.Key
				}
				if pub != nil && bytes.Equal(pub.Marshal(), expPub.Marshal()) {
					matched = true
					break
				}
			}
			if !matched {
				return nil, fmt.Errorf("%w: decrypted inline private key does not match declared inlineIdentity.publicKey", ErrInvalidRequest)
			}
		}
		signers = append(signers, loaded...)
	}
	// 3. File-based PrivateKeyPath + multi-key IdentityFiles.
	var fileCandidates []string
	seenPaths := make(map[string]struct{})
	addCandidate := func(raw string) {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" || isVirtualKeyURI(trimmed) {
			return
		}
		expanded := ExpandPath(trimmed)
		if _, dup := seenPaths[expanded]; dup {
			return
		}
		seenPaths[expanded] = struct{}{}
		fileCandidates = append(fileCandidates, expanded)
	}
	if strings.TrimSpace(spec.PrivateKeyPEM) == "" && !spec.RequireInlinePrivateKey {
		addCandidate(spec.PrivateKeyPath)
	}
	for _, f := range spec.IdentityFiles {
		addCandidate(f)
	}

	var firstFileErr error
	for _, candidate := range fileCandidates {
		raw, rerr := os.ReadFile(candidate)
		if rerr != nil {
			wrappedErr := fmt.Errorf("read private key %s: %w", candidate, rerr)
			if errors.Is(rerr, os.ErrNotExist) || errors.Is(rerr, os.ErrPermission) || isDirPath(candidate) {
				wrappedErr = fmt.Errorf("%w: read private key %s: %v", ErrAuthRequired, candidate, rerr)
			}
			if firstFileErr == nil {
				firstFileErr = wrappedErr
			}
			// When multiple IdentityFiles are configured (e.g. ~/.ssh/config), tolerate non-existent fallback paths.
			if len(fileCandidates) > 1 && errors.Is(rerr, os.ErrNotExist) {
				continue
			}
			if len(signers) == 0 && len(fileCandidates) == 1 {
				return nil, firstFileErr
			}
			continue
		}
		if len(bytes.TrimSpace(raw)) == 0 {
			clear(raw)
			emptyErr := fmt.Errorf("%w: private key file %s is empty", ErrAuthRequired, candidate)
			if firstFileErr == nil {
				firstFileErr = emptyErr
			}
			if len(fileCandidates) == 1 && len(signers) == 0 {
				return nil, emptyErr
			}
			continue
		}
		loaded, perr := resolvePEMOrSK(raw, candidate, candidate)
		clear(raw)
		if perr != nil {
			if errors.Is(perr, ErrPassphraseRequired) || errors.Is(perr, ErrPromptCancelled) || errors.Is(perr, ErrPromptTimedOut) || errors.Is(perr, ErrAuthRequired) {
				return nil, perr
			}
			if firstFileErr == nil {
				firstFileErr = perr
			}
			if len(fileCandidates) == 1 && len(signers) == 0 {
				return nil, perr
			}
			continue
		}
		signers = append(signers, loaded...)
	}

	// 4. Explicit SSH User Certificate (CertificatePEM / CertificatePath).
	if spec.RequireInlineCertificate && spec.CertificatePEM == "" && strings.TrimSpace(spec.CertificatePath) == "" {
		r, err := spec.pull.get(ctx, NeedCertificate)
		if err != nil {
			return nil, err
		}
		if r.CertificatePEM == "" {
			return nil, ErrCredentialsRequired
		}
		spec.CertificatePEM = r.CertificatePEM
	}
	explicitCert, certErr := resolveExplicitCertificate(spec.CertificatePEM, spec.CertificatePath)
	if certErr != nil {
		return nil, certErr
	}
	if explicitCert != nil {
		if want := strings.TrimSpace(spec.ExpectedCertificateFingerprint); want != "" && ssh.FingerprintSHA256(explicitCert) != want {
			return nil, fmt.Errorf("%w: certificate does not match the declared certificateFingerprint", ErrInvalidRequest)
		}
		state.requireCertificate(ssh.FingerprintSHA256(explicitCert))
		withCert, bindErr := attachExplicitCertificateToSigners(signers, explicitCert)
		if bindErr != nil {
			agSigners := lazyAgent()
			if len(agSigners) > 0 {
				combined := append(append([]ssh.Signer(nil), signers...), agSigners...)
				withCert, bindErr = attachExplicitCertificateToSigners(combined, explicitCert)
			}
			if bindErr != nil {
				return nil, bindErr
			}
		}
		signers = withCert
	}

	if len(signers) == 0 {
		if strings.TrimSpace(spec.IdentityAgent) != "" && !strings.EqualFold(strings.TrimSpace(spec.IdentityAgent), "none") {
			if ag := lazyAgent(); len(ag) > 0 {
				return deduplicateSigners(ag), nil
			}
		}
		if firstFileErr != nil {
			return nil, firstFileErr
		}
		if isVirtualKeyURI(spec.PrivateKeyPath) {
			return nil, fmt.Errorf("%w: hardware/keychain key %q was not resolved before handshake", ErrAuthRequired, spec.PrivateKeyPath)
		}
		return nil, fmt.Errorf("%w: missing private key path or PEM", ErrAuthRequired)
	}

	return deduplicateSigners(signers), nil
}

func loadDefaultUserSigners() []ssh.Signer {
	if runtime.GOOS == "ios" {
		return nil
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return nil
	}
	names := []string{"id_ed25519", "id_ecdsa", "id_rsa"}
	var signers []ssh.Signer
	for _, name := range names {
		p := filepath.Join(home, ".ssh", name)
		raw, rerr := os.ReadFile(p)
		if rerr != nil {
			continue
		}
		s, perr := ssh.ParsePrivateKey(raw)
		clear(raw)
		if perr == nil {
			signers = append(signers, wrapCompanionCertIfPresent(p, s)...)
		}
	}
	return deduplicateSigners(signers)
}

func isDirPath(path string) bool {
	st, err := os.Stat(path)
	return err == nil && st.IsDir()
}
