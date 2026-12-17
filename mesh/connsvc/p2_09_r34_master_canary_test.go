//go:build darwin

package connsvc

import (
	"bytes"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"

	"golang.org/x/crypto/ssh"
	"sshmon/mesh/conn"
	"sshmon/mesh/connsvc/openssh"
)

func TestP209R34MasterCanaries(t *testing.T) {
	requireR34OpenSSH(t)
	const pass = "R34_MASTER_PASSPHRASE_f528903d"
	const certID = "R34_MASTER_CERT_5bc6c812"
	_, pub, pem := generateP209Key(t, "r34-master", pass)
	ca, _, _ := generateP209Key(t, "r34-ca", "")
	cert := signP209UserCert(t, ca, pub, "fixture", certID)
	probes := []p209Canary{
		{label: "passphrase", tokens: []string{pass}},
		{label: "private key", tokens: []string{pemBodyCanaryToken(pem)}},
		{label: "certificate", tokens: []string{certBodyCanaryToken(cert), certID}, rawBytes: certBinaryCanarySlices(t, cert, certID)},
	}
	const addr = "127.0.0.1:2249"
	s, _ := newOpenSSHIntegration(t, addr, Hooks{})
	target := sshFixtureTarget(addr)
	target.AuthMethod = "privateKey"
	target.Engine = conn.EnginePreferOpenSSH
	target.InlineIdentity = &conn.InlineIdentity{Kind: conn.InlineIdentityPrivateKey, KeyType: ssh.KeyAlgoED25519, PublicKey: strings.TrimSpace(string(ssh.MarshalAuthorizedKey(pub))), HasCertificate: true, CertificateFingerprint: p209CertificateFingerprint(t, cert)}
	installPullProvider(t, s, &providerFixture{Target: &conn.EndpointCredentials{PrivateKeyPEM: pem, CertificatePEM: cert, Passphrase: pass}})
	ticket := issuePullTicket(t, s, conn.TicketRequest{Target: target, Kind: conn.StreamKindExec, Exec: &conn.ExecTicketOptions{Command: "true"}})
	active, err := s.consume(ticket.Ticket, conn.StreamKindExec)
	if err != nil {
		t.Fatal(err)
	}
	defer s.closeSession(active.session.id)
	inv, grant, err := s.prepareOpenSSH(t.Context(), active.session, "", openssh.Command, "true")
	if err != nil {
		t.Fatal(err)
	}
	defer inv.Cleanup()
	if inv.ControlSocket == "" || inv.StagedInlineKeys[-1] == "" || inv.Reused {
		t.Fatal("missing fresh master or staged identity")
	}
	check := func(surface, value string) {
		t.Helper()
		if hits := scanP209Text(surface, value, probes); len(hits) != 0 {
			t.Fatalf("%s: %v", surface, hits)
		}
	}
	for i, raw := range []string{pass, pem, cert} {
		if len(scanP209Text("positive", raw, probes[i:i+1])) == 0 {
			t.Fatalf("missing %s probe", probes[i].label)
		}
	}
	token := inv.Env["AIRTTY_HELPER_TOKEN"]
	if token == "" {
		t.Fatal("helper token missing")
	}
	check("helper environment", strings.Join(inv.Environment("xterm"), "\n"))
	probes = append(probes, p209Canary{label: "helper token", tokens: []string{token}})
	check("ControlPath", inv.ControlSocket)
	check("master arguments", strings.Join(inv.Args, "\n"))
	req := openssh.AskpassRequest{Prompt: "Enter passphrase for key '" + inv.StagedInlineKeys[-1] + "': "}
	r := httptest.NewRequest(http.MethodPost, openssh.InternalAskpassPath, bytes.NewReader(marshalHTTPFixture(t, req)))
	r.Header.Set(openssh.HelperTokenHeader, token)
	r.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	s.Handler().ServeHTTP(rec, r)
	if rec.Code != http.StatusOK || decodeHTTPContract[openssh.AskpassReply](t, rec.Body.Bytes()).Value != pass {
		t.Fatalf("askpass reply status %d", rec.Code)
	}
	// Feed the actual reply and helper token back through the master auth pipe.
	rd, wr, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	consumer := inv.StderrConsumer(rd, grant.auth.secretsSnapshot)
	defer consumer.FinishOnExit()
	_, err = io.WriteString(wr, "r34 diagnostic "+pass+" "+token+"\n"+pem)
	wr.Close()
	if err != nil {
		t.Fatal(err)
	}
	consumer.FinishOnExit()
	data, err := io.ReadAll(consumer.Reader())
	if err != nil || len(data) == 0 || !strings.Contains(consumer.Diagnostics(), "r34 diagnostic") {
		t.Fatal("missing auth diagnostics")
	}
	check("stderr", string(data))
	check("diagnostics", consumer.Diagnostics())
}
