package conn_test

import (
	"encoding/json"
	"strings"
	"testing"

	"sshmon/mesh/conn"
)

// P2-09 rework 1 · R1-W · K1 wire (P2-11 B.21 K1-1, K10-2). The target and
// every declared jump hop carry an opaque credentialRevision; it round-trips
// through the strict decoder and never appears where it was not supplied.
func TestP209RW1K1CredentialRevisionWire(t *testing.T) {
	target := airttyDecodeGolden[conn.ConnectionTarget](t, "p2-09/target.credentialRevision.json")
	raw, err := json.Marshal(target)
	if err != nil {
		t.Fatal(err)
	}
	var fields struct {
		CredentialRevision string `json:"credentialRevision"`
		JumpChain          []struct {
			ID                 string `json:"id"`
			CredentialRevision string `json:"credentialRevision"`
		} `json:"jumpChain"`
	}
	if err := json.Unmarshal(raw, &fields); err != nil {
		t.Fatal(err)
	}
	if fields.CredentialRevision != "3f2c8a51-9d4e-4b7a-8c1f-2e6d5a9b0c13" {
		t.Fatalf("target credentialRevision = %q", fields.CredentialRevision)
	}
	want := map[string]string{
		"bastion-outer": "a7e1c9d2-5b3f-4e8a-9d6c-1f0b2a4c6e85",
		"bastion-inner": "c4b8e2f1-7a9d-4c3e-b5f6-0d1e2f3a4b57",
	}
	if len(fields.JumpChain) != len(want) {
		t.Fatalf("jumpChain = %+v", fields.JumpChain)
	}
	for _, hop := range fields.JumpChain {
		if want[hop.ID] != hop.CredentialRevision {
			t.Errorf("hop %s credentialRevision = %q, want %q", hop.ID, hop.CredentialRevision, want[hop.ID])
		}
	}
	// Omit unspecified revisions from non-dialing requests.
	plain, err := json.Marshal(conn.ConnectionTarget{ServerID: "s", Host: "h", JumpChain: []conn.ConnectionHop{{ID: "j"}}})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(plain), "credentialRevision") {
		t.Fatalf("unset credentialRevision serialized: %s", plain)
	}
}

// The reverse goldens fail the single validator with exactly the error golden;
// the forward goldens pass it.
func TestP209RW1K1CredentialRevisionValidation(t *testing.T) {
	wantErr := airttyDecodeGolden[conn.APIError](t, "p2-09/error.invalidRequest.credentialRevision.json")
	if got := conn.CredentialRevisionInvalidError(); got.Code != wantErr.Code || got.Reason != wantErr.Reason || got.Message != wantErr.Message {
		t.Fatalf("CredentialRevisionInvalidError = %+v, golden %+v", got, wantErr)
	}
	for _, name := range []string{
		"p2-09/ticket.credentialRevision.invalid.request.json",
		"p2-09/ticket.credentialRevision.missingHop.request.json",
	} {
		req := airttyDecodeGolden[conn.TicketRequest](t, name)
		if err := conn.ValidateCredentialRevisions(req.Target); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	for _, name := range []string{"p2-09/ticket.pty.request.json", "p2-09/ticket.sftp.request.json"} {
		req := airttyDecodeGolden[conn.TicketRequest](t, name)
		if err := conn.ValidateCredentialRevisions(req.Target); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
	forward := airttyDecodeGolden[conn.ConnectionTarget](t, "p2-09/target.credentialRevision.json")
	if err := conn.ValidateCredentialRevisions(forward); err != nil {
		t.Errorf("target.credentialRevision.json: %v", err)
	}
	upper := forward
	upper.CredentialRevision = strings.ToUpper(forward.CredentialRevision)
	if err := conn.ValidateCredentialRevisions(upper); err != nil {
		t.Errorf("upper-case revision rejected: %v", err)
	}
}
