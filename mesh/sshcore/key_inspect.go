package sshcore

import (
	"bytes"
	"encoding/binary"
	"encoding/pem"
	"errors"
	"fmt"
	"os"
	"strings"

	"golang.org/x/crypto/ssh"
)

func extractFIDO2SKPublicKeyFromPrivateKeyStub(pemBytes []byte, privateKeyPath string) (ssh.PublicKey, bool) {
	if pub, ok := ParseFIDO2PublicKey(pemBytes); ok {
		return pub, true
	}
	expanded := ExpandPath(privateKeyPath)
	if expanded != "" {
		pubPath := expanded
		if !strings.HasSuffix(pubPath, ".pub") {
			pubPath += ".pub"
		}
		if rawPub, err := os.ReadFile(pubPath); err == nil {
			return ParseFIDO2PublicKey(rawPub)
		}
	}
	return nil, false
}

// ParseFIDO2PublicKey extracts a security-key public identity from an OpenSSH
// private key stub, certificate, or public key file.
func ParseFIDO2PublicKey(raw []byte) (ssh.PublicKey, bool) {
	if block, _ := pem.Decode(raw); block != nil && block.Type == "OPENSSH PRIVATE KEY" {
		pub, ok := parseOpenSSHKeyV1FirstPublicKey(block.Bytes)
		return pub, ok && isFIDO2SecurityKeyType(pub.Type())
	}
	if pub, _, _, _, err := ssh.ParseAuthorizedKey(bytes.TrimSpace(raw)); err == nil {
		if cert, ok := pub.(*ssh.Certificate); ok {
			pub = cert.Key
		}
		if isFIDO2SecurityKeyType(pub.Type()) {
			return pub, true
		}
	}
	return nil, false
}

func isFIDO2SecurityKeyType(keyType string) bool {
	return keyType == ssh.KeyAlgoSKED25519 || keyType == ssh.KeyAlgoSKECDSA256
}

// IsFIDO2KeyType reports whether keyType names a FIDO2 security-key algorithm.
func IsFIDO2KeyType(keyType string) bool {
	trimmed := strings.TrimSpace(keyType)
	return isFIDO2SecurityKeyType(trimmed) ||
		trimmed == ssh.CertAlgoSKED25519v01 ||
		trimmed == ssh.CertAlgoSKECDSA256v01
}

// InspectPrivateKey extracts the SSH public key and algorithm from a private key PEM
// without returning secret material. For OpenSSH v1 keys it reads the unencrypted public
// header even when encrypted with a passphrase.
func InspectPrivateKey(pemBytes []byte, passphrase string) (pub ssh.PublicKey, keyType string, passphraseMissing bool, err error) {
	trimmed := bytes.TrimSpace(pemBytes)
	if len(trimmed) == 0 {
		return nil, "", false, errors.New("empty private key PEM")
	}
	if block, _ := pem.Decode(trimmed); block != nil && block.Type == "OPENSSH PRIVATE KEY" {
		if p, ok := parseOpenSSHKeyV1FirstPublicKey(block.Bytes); ok && p != nil {
			return p, p.Type(), false, nil
		}
	}
	var signer ssh.Signer
	if passphrase != "" {
		ppBuf := []byte(passphrase)
		signer, err = ssh.ParsePrivateKeyWithPassphrase(trimmed, ppBuf)
		clear(ppBuf)
	} else {
		signer, err = ssh.ParsePrivateKey(trimmed)
	}
	if err == nil && signer != nil {
		return signer.PublicKey(), signer.PublicKey().Type(), false, nil
	}
	var missing *ssh.PassphraseMissingError
	if errors.As(err, &missing) {
		return nil, "", true, nil
	}
	return nil, "", false, err
}

// InspectPrivateKeyType extracts the SSH public key algorithm from a private key PEM.
func InspectPrivateKeyType(pemBytes []byte, passphrase string) (string, bool, error) {
	_, keyType, missing, err := InspectPrivateKey(pemBytes, passphrase)
	return keyType, missing, err
}

// InspectCertificatePublicKey extracts the underlying SSH public key from
// an OpenSSH user certificate line (authorized_keys format).
func InspectCertificatePublicKey(certPEM []byte) (ssh.PublicKey, error) {
	pub, _, _, _, err := ssh.ParseAuthorizedKey(bytes.TrimSpace(certPEM))
	if err != nil {
		return nil, err
	}
	cert, ok := pub.(*ssh.Certificate)
	if !ok || cert.Key == nil {
		return nil, errors.New("not an SSH certificate")
	}
	if cert.CertType != ssh.UserCert {
		return nil, fmt.Errorf("unexpected SSH certificate type %d (expected user certificate)", cert.CertType)
	}
	return cert.Key, nil
}

// InspectCertificateKeyType extracts the underlying SSH public key algorithm from
// an OpenSSH user certificate line (authorized_keys format).
func InspectCertificateKeyType(certPEM []byte) (string, error) {
	pub, err := InspectCertificatePublicKey(certPEM)
	if err != nil {
		return "", err
	}
	return pub.Type(), nil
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
