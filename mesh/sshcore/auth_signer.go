package sshcore

import (
	"errors"
	"fmt"
	"io"
	"sync"

	"golang.org/x/crypto/ssh"
)

// attemptSigner routes every signature of an AuthAttempt through one gate:
// check the attempt, sign, then verify the signature against the original
// data, the signer's underlying public key and the requested algorithm. Any
// refusal, empty, malformed or mismatching signature aborts the whole attempt
// before x/crypto can continue with another method (P2-11 B.14).
type attemptSigner struct {
	mu       sync.Mutex
	inner    ssh.Signer
	pub      ssh.PublicKey
	owner    *endpointAuth
	onSigned func() // marks the owning candidate as sent (K7-2)
}

// Wrapper variants keep the exact capability level of the inner signer so
// x/crypto's pickSignatureAlgorithm negotiates the same algorithms (RSA SHA-2,
// certificates, FIDO2) it would have negotiated without the wrapper.
type attemptAlgorithmSigner struct{ *attemptSigner }
type attemptMultiAlgorithmSigner struct {
	*attemptSigner
	algorithms []string
}

func (s attemptAlgorithmSigner) SignWithAlgorithm(r io.Reader, data []byte, algorithm string) (*ssh.Signature, error) {
	return s.sign(r, data, algorithm)
}

func (s attemptMultiAlgorithmSigner) SignWithAlgorithm(r io.Reader, data []byte, algorithm string) (*ssh.Signature, error) {
	return s.sign(r, data, algorithm)
}

func (s attemptMultiAlgorithmSigner) Algorithms() []string {
	return append([]string(nil), s.algorithms...)
}

func wrapAttemptSigner(owner *endpointAuth, inner ssh.Signer, onSigned func()) ssh.Signer {
	base := &attemptSigner{inner: inner, pub: inner.PublicKey(), owner: owner, onSigned: onSigned}
	switch s := inner.(type) {
	case ssh.MultiAlgorithmSigner:
		return attemptMultiAlgorithmSigner{attemptSigner: base, algorithms: s.Algorithms()}
	case ssh.AlgorithmSigner:
		return attemptAlgorithmSigner{attemptSigner: base}
	default:
		return base
	}
}

func (s *attemptSigner) PublicKey() ssh.PublicKey { return s.pub }

func (s *attemptSigner) Sign(r io.Reader, data []byte) (*ssh.Signature, error) {
	return s.sign(r, data, "")
}

// revoke drops the inner signer (and with it any private key or agent handle).
func (s *attemptSigner) revoke() {
	s.mu.Lock()
	inner := s.inner
	s.inner = nil
	s.onSigned = nil
	s.mu.Unlock()
	revokeSigner(inner)
}

func (s *attemptSigner) sign(r io.Reader, data []byte, algorithm string) (*ssh.Signature, error) {
	attempt := s.owner.attempt
	if err := attempt.check(); err != nil {
		return nil, err
	}
	s.mu.Lock()
	inner, onSigned := s.inner, s.onSigned
	s.mu.Unlock()
	if inner == nil {
		err := fmt.Errorf("%w: signer released", ErrAuthFailed)
		attempt.abort(err)
		return nil, err
	}
	var sig *ssh.Signature
	var err error
	if algorithm != "" {
		as, ok := inner.(ssh.AlgorithmSigner)
		if !ok {
			err = fmt.Errorf("%w: signer cannot sign with %s", ErrAuthFailed, algorithm)
		} else {
			sig, err = as.SignWithAlgorithm(r, data, algorithm)
		}
	} else {
		sig, err = inner.Sign(r, data)
	}
	if aerr := attempt.check(); aerr != nil {
		return nil, aerr
	}
	if err == nil {
		err = verifyAttemptSignature(s.pub, data, algorithm, sig)
	}
	if err != nil {
		if !errors.Is(err, ErrAuthFailed) && !isTerminalAuthError(err) {
			err = fmt.Errorf("%w: signer refused: %v", ErrAuthFailed, err)
		}
		attempt.abort(err)
		return nil, err
	}
	if onSigned != nil {
		onSigned()
	}
	return sig, nil
}

// verifyAttemptSignature checks a signature before it may leave the process.
func verifyAttemptSignature(pub ssh.PublicKey, data []byte, algorithm string, sig *ssh.Signature) error {
	if sig == nil || len(sig.Blob) == 0 || sig.Format == "" {
		return fmt.Errorf("%w: empty signature", ErrAuthFailed)
	}
	verifyKey := pub
	if cert, ok := pub.(*ssh.Certificate); ok {
		verifyKey = cert.Key
	}
	if algorithm != "" && sig.Format != algorithm {
		return fmt.Errorf("%w: signature format %q does not match requested %q", ErrAuthFailed, sig.Format, algorithm)
	}
	if err := verifyKey.Verify(data, sig); err != nil {
		return fmt.Errorf("%w: signature verification failed: %v", ErrAuthFailed, err)
	}
	return nil
}
