package netd

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"errors"
	"fmt"
	"math/big"
	"net/url"
	"time"

	"sshmon/mesh/proto"
)

const MeshALPN = proto.MeshALPN

// BuildNodeTLSCertificate creates a self-signed X.509 v3 certificate bound to the node's Ed25519 keypair.
func BuildNodeTLSCertificate(priv ed25519.PrivateKey, nodeID string) (tls.Certificate, error) {
	if len(priv) != ed25519.PrivateKeySize {
		return tls.Certificate{}, errors.New("invalid ed25519 private key length")
	}
	pub := priv.Public().(ed25519.PublicKey)

	serialLimit := new(big.Int).Lsh(big.NewInt(1), 128)
	serial, err := rand.Int(rand.Reader, serialLimit)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("generate cert serial: %w", err)
	}

	now := time.Now()
	spiffeURI, _ := url.Parse("spiffe://" + proto.CertSPIFFEDomain + "/node/" + nodeID)
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject: pkix.Name{
			CommonName:   nodeID,
			Organization: []string{proto.CertOrganization},
		},
		NotBefore:             now.Add(-1 * time.Hour),
		NotAfter:              now.Add(10 * 365 * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth, x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
	}
	if spiffeURI != nil {
		tmpl.URIs = []*url.URL{spiffeURI}
	}

	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, pub, priv)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("create self-signed ed25519 cert: %w", err)
	}
	leaf, err := x509.ParseCertificate(der)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("parse leaf cert: %w", err)
	}
	return tls.Certificate{
		Certificate: [][]byte{der},
		PrivateKey:  priv,
		Leaf:        leaf,
	}, nil
}

// ParseAndVerifyPeerLeaf parses the peer's raw leaf certificate, verifies its self-signature and time validity,
// and returns the verified Ed25519 public key.
func ParseAndVerifyPeerLeaf(rawCerts [][]byte) (ed25519.PublicKey, *x509.Certificate, error) {
	if len(rawCerts) == 0 {
		return nil, nil, errors.New("peer presented no TLS certificate")
	}
	cert, err := x509.ParseCertificate(rawCerts[0])
	if err != nil {
		return nil, nil, fmt.Errorf("parse peer certificate: %w", err)
	}
	now := time.Now()
	if now.Before(cert.NotBefore.Add(-5*time.Minute)) || now.After(cert.NotAfter.Add(5*time.Minute)) {
		return nil, nil, errors.New("peer certificate outside validity window")
	}
	pub, ok := cert.PublicKey.(ed25519.PublicKey)
	if !ok || len(pub) != ed25519.PublicKeySize {
		return nil, nil, errors.New("peer certificate does not contain a 32-byte Ed25519 public key")
	}
	if err := cert.CheckSignature(cert.SignatureAlgorithm, cert.RawTBSCertificate, cert.Signature); err != nil {
		return nil, nil, fmt.Errorf("peer self-signed certificate signature invalid: %w", err)
	}
	out := make([]byte, ed25519.PublicKeySize)
	copy(out, pub)
	return ed25519.PublicKey(out), cert, nil
}

// BuildClientTLSConfig builds a TLS 1.3 mTLS config that strictly pins the remote peer's Ed25519 public key.
func BuildClientTLSConfig(selfCert tls.Certificate, peerNodeID string, expectedPeerPub ed25519.PublicKey) (*tls.Config, error) {
	return BuildClientTLSConfigWithCache(selfCert, peerNodeID, expectedPeerPub, nil)
}

// BuildClientTLSConfigWithCache builds a TLS 1.3 mTLS config with optional ClientSessionCache for faster resumption.
func BuildClientTLSConfigWithCache(selfCert tls.Certificate, peerNodeID string, expectedPeerPub ed25519.PublicKey, cache tls.ClientSessionCache) (*tls.Config, error) {
	if len(expectedPeerPub) != ed25519.PublicKeySize {
		return nil, errors.New("invalid expected peer Ed25519 public key")
	}
	pinned := make([]byte, ed25519.PublicKeySize)
	copy(pinned, expectedPeerPub)

	serverName := peerNodeID
	if serverName == "" {
		serverName = proto.DefaultPeerSNI
	}

	return &tls.Config{
		Certificates:       []tls.Certificate{selfCert},
		MinVersion:         tls.VersionTLS13,
		MaxVersion:         tls.VersionTLS13,
		NextProtos:         []string{MeshALPN},
		ServerName:         serverName,
		ClientSessionCache: cache,
		InsecureSkipVerify: true, // Verified cryptographically in VerifyPeerCertificate below.
		VerifyPeerCertificate: func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
			gotPub, _, err := ParseAndVerifyPeerLeaf(rawCerts)
			if err != nil {
				return err
			}
			if subtle.ConstantTimeCompare(gotPub, pinned) != 1 {
				return errors.New("peer Ed25519 public key mismatch")
			}
			return nil
		},
	}, nil
}

// BuildServerTLSConfig builds a TLS 1.3 mTLS server config requiring a valid Ed25519 client certificate
// and optionally invoking verifyCaller during handshake.
func BuildServerTLSConfig(selfCert tls.Certificate, verifyCaller func(pub ed25519.PublicKey, cert *x509.Certificate) error) *tls.Config {
	return &tls.Config{
		Certificates: []tls.Certificate{selfCert},
		ClientAuth:   tls.RequireAnyClientCert,
		MinVersion:   tls.VersionTLS13,
		MaxVersion:   tls.VersionTLS13,
		NextProtos:   []string{MeshALPN},
		VerifyPeerCertificate: func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
			gotPub, cert, err := ParseAndVerifyPeerLeaf(rawCerts)
			if err != nil {
				return err
			}
			if verifyCaller != nil {
				return verifyCaller(gotPub, cert)
			}
			return nil
		},
	}
}

// ExtractConnPeerPublicKey extracts the verified Ed25519 public key from an established TLS ConnectionState.
func ExtractConnPeerPublicKey(cs tls.ConnectionState) (ed25519.PublicKey, error) {
	if len(cs.PeerCertificates) == 0 {
		return nil, errors.New("missing peer TLS certificate")
	}
	pub, ok := cs.PeerCertificates[0].PublicKey.(ed25519.PublicKey)
	if !ok || len(pub) != ed25519.PublicKeySize {
		return nil, errors.New("peer TLS certificate is not Ed25519")
	}
	out := make([]byte, ed25519.PublicKeySize)
	copy(out, pub)
	return ed25519.PublicKey(out), nil
}
