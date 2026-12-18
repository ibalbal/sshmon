package sshcore

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"strings"
	"sync/atomic"
	"testing"

	"golang.org/x/crypto/ssh"
)

func TestP209R1PromptItemExternalSignJSONContract(t *testing.T) {
	req := &ExternalSignRequest{
		SessionIdentifier: base64.StdEncoding.EncodeToString([]byte("0123456789abcdef")),
		User:              "ops",
		Service:           "ssh-connection",
		Algorithm:         ssh.KeyAlgoED25519,
		KeyRef:            "se://key-1",
		Fingerprint:       "SHA256:ZkAslGjFiUHdGf/WUL8rQvkib4PTvQatUV0OUQSncCA",
	}
	item := PromptItem{
		PromptID:    "pr-1",
		SessionID:   "sess-1",
		Kind:        PromptExternalSign,
		Host:        "192.0.2.10",
		Port:        22,
		Username:    "ops",
		KeyRef:      req.KeyRef,
		Algorithm:   req.Algorithm,
		Fingerprint: req.Fingerprint,
		Title:       "Approve hardware signing",
		Instruction: req.KeyRef,
		SignRequest: req,
	}
	raw, err := json.Marshal(item)
	if err != nil {
		t.Fatalf("Marshal externalSign PromptItem: %v", err)
	}
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(raw, &obj); err != nil {
		t.Fatalf("Unmarshal raw map: %v", err)
	}
	if _, hasPromptText := obj["promptText"]; hasPromptText {
		t.Fatalf("externalSign JSON MUST omit promptText, got: %s", raw)
	}
	if _, hasSignReq := obj["signRequest"]; !hasSignReq {
		t.Fatalf("externalSign JSON MUST include signRequest, got: %s", raw)
	}

	// Decode externalSign WITH promptText MUST fail.
	badWithPromptText := `{"promptId":"p1","sessionId":"s1","kind":"externalSign","host":"h","port":22,"username":"u","keyRef":"k","algorithm":"ssh-ed25519","fingerprint":"SHA256:abc","title":"t","instruction":"i","promptText":"legacy","echo":false,"signRequest":{"sessionIdentifier":"YWJj","user":"u","service":"ssh-connection","algorithm":"ssh-ed25519","keyRef":"k","fingerprint":"SHA256:abc"}}`
	var decoded PromptItem
	if err := json.Unmarshal([]byte(badWithPromptText), &decoded); err == nil {
		t.Fatalf("Unmarshal externalSign with promptText unexpectedly succeeded")
	}

	// Decode externalSign WITHOUT signRequest MUST fail.
	badMissingSignReq := `{"promptId":"p1","sessionId":"s1","kind":"externalSign","host":"h","port":22,"username":"u","keyRef":"k","algorithm":"ssh-ed25519","fingerprint":"SHA256:abc","title":"t","instruction":"i","echo":false}`
	if err := json.Unmarshal([]byte(badMissingSignReq), &decoded); err == nil {
		t.Fatalf("Unmarshal externalSign without signRequest unexpectedly succeeded")
	}

	// Decode non-externalSign WITH signRequest MUST fail.
	badNonExtWithSignReq := `{"promptId":"p1","sessionId":"s1","kind":"password","host":"h","port":22,"username":"u","algorithm":"","fingerprint":"","title":"t","instruction":"","promptText":"pw:","echo":false,"signRequest":{"sessionIdentifier":"YWJj","user":"u","service":"ssh-connection","algorithm":"ssh-ed25519","keyRef":"k","fingerprint":"SHA256:abc"}}`
	if err := json.Unmarshal([]byte(badNonExtWithSignReq), &decoded); err == nil {
		t.Fatalf("Unmarshal non-externalSign with signRequest unexpectedly succeeded")
	}

	// Non-externalSign MUST always encode promptText even when empty.
	hkItem := PromptItem{
		PromptID:  "p2",
		SessionID: "s1",
		Kind:      PromptHostKeyChanged,
		Host:      "10.0.0.5",
		Port:      22,
		Username:  "ops",
	}
	hkRaw, err := json.Marshal(hkItem)
	if err != nil {
		t.Fatalf("Marshal hostKeyChanged: %v", err)
	}
	var hkObj map[string]json.RawMessage
	if err := json.Unmarshal(hkRaw, &hkObj); err != nil {
		t.Fatal(err)
	}
	if _, hasPromptText := hkObj["promptText"]; !hasPromptText {
		t.Fatalf("non-externalSign JSON MUST always encode promptText, got: %s", hkRaw)
	}
	if _, hasSignReq := hkObj["signRequest"]; hasSignReq {
		t.Fatalf("non-externalSign JSON MUST omit signRequest, got: %s", hkRaw)
	}
}

func TestP209R1ExternalSignCertStructuredRequestAndBadSig(t *testing.T) {
	req, opts, signUserCert := userCertificateFixture(t)
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	certLine := strings.TrimSpace(signUserCert(signer.PublicKey(), "alice"))
	parsedCertPub, _, _, _, err := ssh.ParseAuthorizedKey([]byte(certLine))
	if err != nil {
		t.Fatal(err)
	}
	certBlob := parsedCertPub.Marshal()
	wantCertFP := ssh.FingerprintSHA256(parsedCertPub)

	var seenItem PromptItem
	var gotBadSig atomic.Bool
	broker := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		if item.Kind != PromptExternalSign {
			return PromptResponse{PromptID: item.PromptID, Accepted: true}, nil
		}
		seenItem = item
		// Return a deliberately bogus 64-byte Ed25519 signature on second subtest.
		if gotBadSig.Load() {
			var bogus [64]byte
			bogus[0] = 0xAA
			return PromptResponse{
				PromptID: item.PromptID,
				Accepted: true,
				Secret:   base64.StdEncoding.EncodeToString(bogus[:]),
			}, nil
		}
		return PromptResponse{PromptID: item.PromptID, Accepted: false, Reason: "cancelled"}, nil
	})

	req.ServerID = "ext-cert-r1"
	req.Username = "alice"
	req.AuthMethod = "privateKey"
	req.ExternalKeys = []ExternalKeySpec{{
		KeyRef:                 "se://cert-key",
		PublicKey:              strings.TrimSpace(string(ssh.MarshalAuthorizedKey(signer.PublicKey()))),
		CertificateFingerprint: ssh.FingerprintSHA256(parsedCertPub),
	}}
	opts.Broker = broker
	opts = fixtureCredentials(opts, CredentialResult{ExternalKeyCertificates: map[string]string{"se://cert-key": certLine}})
	opts.PromptSessionID = "sess-ext-r1"

	pool := NewPool()
	defer pool.Close()

	_, _ = pool.Authenticate(context.Background(), req, opts)

	if seenItem.Kind != PromptExternalSign {
		t.Fatalf("expected externalSign prompt, got %+v", seenItem)
	}
	if seenItem.PromptText != "" {
		t.Fatalf("externalSign PromptText MUST be empty (no raw cert/data), got len=%d", len(seenItem.PromptText))
	}
	if seenItem.SignRequest == nil {
		t.Fatalf("externalSign SignRequest MUST be populated, got nil")
	}
	if seenItem.SignRequest.Fingerprint != wantCertFP || seenItem.SignRequest.User != "alice" ||
		seenItem.SignRequest.Service != "ssh-connection" || seenItem.SignRequest.KeyRef != "se://cert-key" ||
		seenItem.SignRequest.SessionIdentifier == "" || seenItem.SignRequest.Algorithm == "" {
		t.Fatalf("externalSign SignRequest incomplete/mismatch: %+v (want fp=%s)", seenItem.SignRequest, wantCertFP)
	}
	rawJSON, err := json.Marshal(seenItem)
	if err != nil {
		t.Fatalf("marshal seenItem: %v", err)
	}
	if bytes.Contains(rawJSON, certBlob[:24]) || strings.Contains(string(rawJSON), certLine[len(certLine)-32:]) {
		t.Fatalf("certificate bytes leaked into externalSign JSON")
	}

	// Bad signature MUST fail with ErrAuthFailed (wrapped).
	gotBadSig.Store(true)
	_, err = pool.Authenticate(context.Background(), req, opts)
	if !errors.Is(err, ErrAuthFailed) {
		t.Fatalf("bad external signature err = %v, want ErrAuthFailed", err)
	}
}

func TestP209R1ExternalKeyRejectsEmbeddedCertInPublicKey(t *testing.T) {
	_, _, signUserCert := userCertificateFixture(t)
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	certLine := strings.TrimSpace(signUserCert(signer.PublicKey(), "alice"))

	noopSign := func(context.Context, string, ssh.PublicKey, []byte, string) (*ssh.Signature, error) {
		return nil, errors.New("unused")
	}
	_, err = buildExternalKeySigners(context.Background(), []ExternalKeySpec{{
		KeyRef:    "se://embedded-cert",
		PublicKey: certLine,
	}}, noopSign, nil, nil)
	if err == nil {
		t.Fatalf("buildExternalKeySigners accepted *ssh.Certificate embedded in ExternalKeySpec.PublicKey (violates D2)")
	}
}
