package conn_test

import (
	"encoding/json"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"unicode/utf8"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func TestPTYSessionContract(t *testing.T) {
	types := map[string]func() any{
		"ticket.pty.labels.request.json":         airttyJSONType[conn.TicketRequest],
		"ticket.pty.resume.observe.request.json": airttyJSONType[conn.TicketRequest],
		"pty-sessions.list.response.json":        airttyJSONType[conn.PTYSessionList],
		"pty-sessions.list.peer.response.json":   airttyJSONType[conn.PTYSessionList],
		"pty-sessions.patch.request.json":        airttyJSONType[conn.PTYSessionRename],
		"pty-sessions.patch.response.json":       airttyJSONType[conn.PTYSessionInfo],
		"pty-sessions.delete.error.json":         airttyJSONType[conn.APIError],
		"pty-resume.terminated.error.json":       airttyJSONType[conn.APIError],
		"events.ptySession.json":                 airttyJSONType[conn.PTYSessionInfo],
		"events.ptySessionRemoved.json":          airttyJSONType[conn.PTYSessionRemoved],
		"pty.control.session.replay.json":        airttyJSONType[conn.PTYSessionControlMessage],
		"pty.control.session.lease.json":         airttyJSONType[conn.PTYSessionControlMessage],
		"pty.control.shellReplaced.json":         airttyJSONType[proto.PTYControlPayload],
		"pty.control.inputDropped.json":          airttyJSONType[proto.PTYControlPayload],
		"pty.control.outputGeneration.json":      airttyJSONType[conn.PTYOutputGenerationControlMessage],
		"pty.control.outputSize.json":            airttyJSONType[conn.PTYOutputSizeControlMessage],
		"pty.control.ackShellGeneration.json":    airttyJSONType[conn.PTYAckShellGenerationControlMessage],
		"pty.control.replayBoundary.json":        airttyJSONType[conn.PTYReplayBoundaryControlMessage],
		"pty.frame.close.request.json":           airttyJSONType[conn.PTYCloseRequestPayload],
		"pty.control.closeDenied.json":           airttyJSONType[conn.PTYCloseDeniedControlMessage],
	}
	if len(types) != 20 {
		t.Fatalf("expected 20 p2 goldens, got %d", len(types))
	}
	files, err := filepath.Glob("testdata/contract/p2/*.json")
	if err != nil || len(files) != len(types) {
		t.Fatalf("p2 files %v: %v", files, err)
	}
	decoded := make(map[string]any, len(types))
	for name, makeType := range types {
		t.Run(name, func(t *testing.T) {
			raw := airttyReadGolden(t, "p2/"+name)
			v := makeType()
			if err := airttyDecodeStrict(raw, v); err != nil {
				t.Fatal(err)
			}
			enc, err := json.Marshal(v)
			if err != nil || !reflect.DeepEqual(airttySemanticJSON(t, raw), airttySemanticJSON(t, enc)) {
				t.Fatalf("roundtrip: %s %v", enc, err)
			}
			decoded[name] = v

			original := airttySemanticJSON(t, raw)
			if obj, ok := original.(map[string]any); ok {
				obj["airttyUnknownField"] = true
				mutated, err := json.Marshal(obj)
				airttyMustf(t, err == nil, "marshal mutated: %v", err)
				airttyExpectUnknownField(t, mutated, makeType())
			}
		})
	}
	start := decoded["pty.control.session.replay.json"].(*conn.PTYSessionControlMessage)
	if start.Type != conn.PTYControlTypeSession || start.ShellGeneration != 1 || start.ReplayFrom != 8192 ||
		start.ReplayUntil != 12288 || start.AccessScope != proto.PTYAccessScopeGuest ||
		start.Control != (proto.PTYControlState{
			Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive, ControllerDeviceName: "Y's MacBook",
		}) {
		t.Fatalf("session: %+v", start)
	}
	if change := decoded["pty.control.shellReplaced.json"].(*proto.PTYControlPayload); change.Type != conn.PTYControlTypeShellReplaced || change.ShellGeneration != 2 {
		t.Fatalf("shellReplaced: %+v", change)
	}
	if drop := decoded["pty.control.inputDropped.json"].(*proto.PTYControlPayload); drop.Type != conn.PTYControlTypeInputDropped || drop.Bytes != 7 {
		t.Fatalf("inputDropped: %+v", drop)
	}
	if gen := decoded["pty.control.outputGeneration.json"].(*conn.PTYOutputGenerationControlMessage); gen.Type != conn.PTYControlTypeOutputGeneration || gen.ShellGeneration != 2 || gen.AtOffset != 0 {
		t.Fatalf("outputGeneration: %+v", gen)
	}
	if sz := decoded["pty.control.outputSize.json"].(*conn.PTYOutputSizeControlMessage); sz.Type != conn.PTYControlTypeOutputSize || sz.Cols != 94 || sz.Rows != 37 || sz.AtOffset != 0 {
		t.Fatalf("outputSize: %+v", sz)
	}
	if ack := decoded["pty.control.ackShellGeneration.json"].(*conn.PTYAckShellGenerationControlMessage); ack.Type != conn.PTYControlTypeAckShellGeneration || ack.ShellGeneration != 2 {
		t.Fatalf("ackShellGeneration: %+v", ack)
	}
	boundary := decoded["pty.control.replayBoundary.json"].(*conn.PTYReplayBoundaryControlMessage)
	if boundary.Type != conn.PTYControlTypeReplayBoundary || boundary.CurrentOffset != 0 || boundary.ShellGeneration != 1 ||
		boundary.Control != (proto.PTYControlState{
			Role: proto.PTYRoleObserver, WriteMode: proto.PTYWriteModeShared, ControllerDeviceName: "Y's MacBook",
		}) {
		t.Fatalf("replayBoundary: %+v", boundary)
	}
	leaseSession := decoded["pty.control.session.lease.json"].(*conn.PTYSessionControlMessage)
	if leaseSession.Control.Role != proto.PTYRoleController || leaseSession.Control.ControlLease != "lease-example-01" {
		t.Fatalf("session lease: %+v", leaseSession)
	}
	obsTicket := decoded["ticket.pty.resume.observe.request.json"].(*conn.TicketRequest)
	if obsTicket.PTY == nil || obsTicket.PTY.Resume == nil ||
		obsTicket.PTY.Resume.AttachIntent != conn.PTYAttachIntentObserve || obsTicket.PTY.Resume.ControlLease != "" {
		t.Fatalf("observe resume ticket: %+v", obsTicket.PTY)
	}
	closeReq := decoded["pty.frame.close.request.json"].(*conn.PTYCloseRequestPayload)
	if closeReq.RequestID != "close-req-example-01" {
		t.Fatalf("close request: %+v", closeReq)
	}
	closeDenied := decoded["pty.control.closeDenied.json"].(*conn.PTYCloseDeniedControlMessage)
	if closeDenied.Type != conn.PTYControlTypeCloseDenied || closeDenied.RequestID != "close-req-example-01" || closeDenied.Reason == "" {
		t.Fatalf("closeDenied: %+v", closeDenied)
	}
}

func TestPTYControlExplicitZeroAndSingleFieldNegatives(t *testing.T) {
	// Explicit 0 encoding for session, replayBoundary, and outputGeneration.
	sessionZero, err := json.Marshal(conn.PTYSessionControlMessage{
		Type: conn.PTYControlTypeSession, PTYSessionID: "pty-1", Resumed: false,
		ReplayFrom: 0, ReplayUntil: 0, ShellGeneration: 1,
		Control: conn.PTYControlState{Role: proto.PTYRoleController, WriteMode: proto.PTYWriteModeExclusive},
	})
	airttyMustf(t, err == nil, "marshal zero session: %v", err)
	sessionObj := airttySemanticJSON(t, sessionZero).(map[string]any)
	airttyMustf(t, sessionObj["replayFrom"] == json.Number("0") && sessionObj["replayUntil"] == json.Number("0"), "explicit 0 offsets missing: %s", sessionZero)
	_, hasScope := sessionObj["accessScope"]
	airttyMustf(t, !hasScope, "empty accessScope must be omitted: %s", sessionZero)

	boundaryZero, err := json.Marshal(conn.PTYReplayBoundaryControlMessage{
		Type: conn.PTYControlTypeReplayBoundary, CurrentOffset: 0, ShellGeneration: 1,
		Control: conn.PTYControlState{Role: proto.PTYRoleObserver, WriteMode: proto.PTYWriteModeShared},
	})
	airttyMustf(t, err == nil, "marshal zero replayBoundary: %v", err)
	boundaryObj := airttySemanticJSON(t, boundaryZero).(map[string]any)
	airttyMustf(t, boundaryObj["currentOffset"] == json.Number("0"), "explicit 0 currentOffset missing: %s", boundaryZero)

	outputGenZero, err := json.Marshal(conn.PTYOutputGenerationControlMessage{
		Type: conn.PTYControlTypeOutputGeneration, ShellGeneration: 1, AtOffset: 0,
	})
	airttyMustf(t, err == nil, "marshal zero outputGeneration: %v", err)
	outputGenObj := airttySemanticJSON(t, outputGenZero).(map[string]any)
	airttyMustf(t, outputGenObj["atOffset"] == json.Number("0"), "explicit 0 atOffset missing: %s", outputGenZero)

	outputSizeZero, err := json.Marshal(conn.PTYOutputSizeControlMessage{
		Type: conn.PTYControlTypeOutputSize, Cols: 94, Rows: 37, AtOffset: 0,
	})
	airttyMustf(t, err == nil, "marshal zero outputSize: %v", err)
	outputSizeObj := airttySemanticJSON(t, outputSizeZero).(map[string]any)
	airttyMustf(t, outputSizeObj["atOffset"] == json.Number("0") && outputSizeObj["cols"] == json.Number("94") && outputSizeObj["rows"] == json.Number("37"), "explicit 0 outputSize missing: %s", outputSizeZero)

	// Nested unknown fields inside control object.
	airttyExpectUnknownField(t,
		[]byte(`{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":0,"replayUntil":0,"shellGeneration":1,"control":{"role":"controller","writeMode":"exclusive","extra":1}}`),
		new(conn.PTYSessionControlMessage),
	)
	airttyExpectUnknownField(t,
		[]byte(`{"type":"replayBoundary","currentOffset":0,"shellGeneration":1,"control":{"role":"observer","writeMode":"shared","extra":1}}`),
		new(conn.PTYReplayBoundaryControlMessage),
	)

	// Single-field corruption negative cases (every other field stays valid).
	for _, bad := range []string{
		`{"type":"session","ptySessionId":"p","resumed":true,"replayUntil":10,"shellGeneration":1,"control":{"role":"controller","writeMode":"exclusive"}}`,
		`{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"shellGeneration":1,"control":{"role":"controller","writeMode":"exclusive"}}`,
		`{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":11,"replayUntil":10,"shellGeneration":1,"control":{"role":"controller","writeMode":"exclusive"}}`,
		`{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"replayUntil":10,"control":{"role":"controller","writeMode":"exclusive"}}`,
		`{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"replayUntil":10,"shellGeneration":0,"control":{"role":"controller","writeMode":"exclusive"}}`,
		`{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"replayUntil":10,"shellGeneration":1}`,
		`{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"replayUntil":10,"shellGeneration":1,"control":{"role":"admin","writeMode":"exclusive"}}`,
		`{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"replayUntil":10,"shellGeneration":1,"control":{"role":"controller","writeMode":"readonly"}}`,
		`{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"replayUntil":10,"shellGeneration":1,"control":{"role":"controller","writeMode":"exclusive"},"accessScope":""}`,
		`{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":10,"replayUntil":10,"shellGeneration":1,"control":{"role":"controller","writeMode":"exclusive"},"accessScope":"other"}`,
	} {
		airttyExpectErr(t, bad, new(conn.PTYSessionControlMessage))
	}
	for _, bad := range []string{
		`{"type":"replayBoundary","shellGeneration":1,"control":{"role":"observer","writeMode":"shared"}}`,
		`{"type":"replayBoundary","currentOffset":0,"control":{"role":"observer","writeMode":"shared"}}`,
		`{"type":"replayBoundary","currentOffset":0,"shellGeneration":0,"control":{"role":"observer","writeMode":"shared"}}`,
		`{"type":"replayBoundary","currentOffset":0,"shellGeneration":1}`,
		`{"type":"replayBoundary","currentOffset":0,"shellGeneration":1,"control":{"role":"observer","writeMode":"invalid"}}`,
	} {
		airttyExpectErr(t, bad, new(conn.PTYReplayBoundaryControlMessage))
	}
	for _, bad := range []string{
		`{"type":"outputGeneration","shellGeneration":1}`,
		`{"type":"outputGeneration","atOffset":0}`,
		`{"type":"outputGeneration","shellGeneration":0,"atOffset":0}`,
	} {
		airttyExpectErr(t, bad, new(conn.PTYOutputGenerationControlMessage))
	}
	for _, bad := range []string{
		`{"type":"outputSize","cols":80,"rows":24}`,
		`{"type":"outputSize","rows":24,"atOffset":0}`,
		`{"type":"outputSize","cols":80,"atOffset":0}`,
		`{"type":"outputSize","cols":1,"rows":24,"atOffset":0}`,
		`{"type":"outputSize","cols":80,"rows":0,"atOffset":0}`,
		`{"type":"outputSize","cols":65536,"rows":24,"atOffset":0}`,
		`{"type":"outputSize","cols":80,"rows":65536,"atOffset":0}`,
		`{"type":"outputSize","cols":80,"rows":24,"atOffset":-1}`,
	} {
		airttyExpectErr(t, bad, new(conn.PTYOutputSizeControlMessage))
	}
	for _, bad := range []string{
		`{"type":"ackShellGeneration"}`,
		`{"type":"ackShellGeneration","shellGeneration":0}`,
	} {
		airttyExpectErr(t, bad, new(conn.PTYAckShellGenerationControlMessage))
	}

	// Resume intent & controlLease strict negatives (Clauses 5 & 10).
	for _, bad := range []string{
		`{"ptySessionId":"p","resumeOffset":0}`,
		`{"ptySessionId":"p","resumeOffset":0,"attachIntent":""}`,
		`{"ptySessionId":"p","resumeOffset":0,"attachIntent":"takeover"}`,
		`{"ptySessionId":"p","resumeOffset":0,"attachIntent":"auto","controlLease":""}`,
		`{"ptySessionId":"p","resumeOffset":0,"attachIntent":"observe","controlLease":"lease-1"}`,
		`{"ptySessionId":"p","attachIntent":"observe"}`,
		`{"resumeOffset":0,"attachIntent":"observe"}`,
	} {
		airttyExpectErr(t, bad, new(conn.PTYResumeOptions))
	}
	for _, bad := range []string{
		`{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":0,"replayUntil":0,"shellGeneration":1,"control":{"role":"controller","writeMode":"exclusive","controlLease":""}}`,
		`{"type":"session","ptySessionId":"p","resumed":true,"replayFrom":0,"replayUntil":0,"shellGeneration":1,"control":{"role":"observer","writeMode":"exclusive","controlLease":"lease-1"}}`,
	} {
		airttyExpectErr(t, bad, new(conn.PTYSessionControlMessage))
	}

	// Close request & closeDenied strict negatives (Clauses 6 & 10).
	tooLongID := strings.Repeat("a", proto.MaxPTYCloseRequestIDBytes+1)
	exactID := strings.Repeat("b", proto.MaxPTYCloseRequestIDBytes)
	var validExact conn.PTYCloseRequestPayload
	airttyMustf(t, airttyDecodeStrict([]byte(`{"requestID":"`+exactID+`"}`), &validExact) == nil && validExact.RequestID == exactID, "64-byte requestID must decode")
	for _, bad := range []string{
		`{}`,
		`{"requestID":""}`,
		`{"requestID":"` + tooLongID + `"}`,
		`{"requestId":"wrong-case"}`,
	} {
		airttyExpectErr(t, bad, new(conn.PTYCloseRequestPayload))
	}
	for _, bad := range []string{
		`{"type":"closeDenied","reason":"no"}`,
		`{"type":"closeDenied","requestID":"","reason":"no"}`,
		`{"type":"closeDenied","requestID":"` + tooLongID + `","reason":"no"}`,
		`{"type":"closeDenied","requestID":"req-1"}`,
		`{"type":"control_denied","requestID":"req-1","reason":"no"}`,
	} {
		airttyExpectErr(t, bad, new(conn.PTYCloseDeniedControlMessage))
	}

	// Host reason UTF-8 1 KiB boundary truncation (Clause 7).
	multiByte := strings.Repeat("中", 400) // 1200 UTF-8 bytes
	capped := proto.CapPTYReasonUTF8(multiByte)
	airttyMustf(t, len(capped) <= proto.MaxPTYHostReasonBytes && len(capped) == 1023 && utf8.ValidString(capped),
		"CapPTYReasonUTF8 len=%d valid=%v", len(capped), utf8.ValidString(capped))
	emojiBoundary := strings.Repeat("a", 1021) + "😀tail" // 4-byte emoji straddling 1024
	cappedEmoji := proto.CapPTYReasonUTF8(emojiBoundary)
	airttyMustf(t, len(cappedEmoji) == 1021 && utf8.ValidString(cappedEmoji),
		"CapPTYReasonUTF8 emoji boundary len=%d valid=%v", len(cappedEmoji), utf8.ValidString(cappedEmoji))
}

type airttyCompatRow struct {
	Name   string                  `json:"name"`
	Local  proto.ProtocolHandshake `json:"local"`
	Remote proto.ProtocolHandshake `json:"remote"`
	Result proto.CompatResult      `json:"result"`
}

func registerControlGoldens(t *testing.T, types map[string]func() any) {
	t.Helper()
	const dir = "p2-11/"
	files, err := filepath.Glob("testdata/contract/" + dir + "*.json")
	if err != nil || len(files) != 10 {
		t.Fatalf("control goldens %v: %v", files, err)
	}
	types[dir+"peer.hello.request.json"] = airttyJSONType[proto.StreamOpenRequest]
	types[dir+"peer.hello.response.json"] = airttyJSONType[proto.ControlHello]
	types[dir+"peer.open.upgradeRequired.json"] = airttyJSONType[proto.StreamOpenResponse]
	types[dir+"compat-matrix.json"] = airttyJSONType[[]airttyCompatRow]
	types[dir+"hello.response.json"] = airttyJSONType[proto.ControlHello]
	types[dir+"hello.response.degraded.json"] = airttyJSONType[proto.ControlHello]
	for _, name := range []string{"upgradeRequired.app", "upgradeRequired.localNetd", "upgradeRequired.peerNetd", "invalidRequest.malformedProtocolHeader"} {
		types[dir+"error."+name+".json"] = airttyJSONType[conn.APIError]
	}
	for _, file := range files {
		if types[dir+filepath.Base(file)] == nil {
			t.Fatalf("unregistered golden %s", file)
		}
	}
}

func TestAirTTYControlMatrix(t *testing.T) {
	rows := airttyDecodeGolden[[]airttyCompatRow](t, "p2-11/compat-matrix.json")
	if len(rows) != 10 {
		t.Fatalf("matrix rows: %d", len(rows))
	}
	for _, row := range rows {
		if row.Name == "major" && (row.Local.ProtocolVersion != proto.ControlProtocolVersion || row.Local.MinProtocolVersion != proto.ControlMinProtocolVersion || row.Remote.ProtocolVersion != "1.0" || row.Remote.MinProtocolVersion != "1.0") {
			t.Fatal("major case must exercise current local control against the retired 1.0 client")
		}
		got := proto.EvaluateHandshake(row.Local, row.Remote)
		t.Logf("Go %s %s", row.Name, got)
		if got != row.Result {
			t.Errorf("%s: want %s", row.Name, row.Result)
		}
	}
	for _, fixture := range []string{"p2-11/hello.response.json", "p2-11/hello.response.degraded.json", "p2-11/peer.hello.response.json"} {
		hello := airttyDecodeGolden[proto.ControlHello](t, fixture)
		want := proto.ControlCapabilities()
		if fixture == "p2-11/peer.hello.response.json" {
			want = proto.PeerControlCapabilities()
			if hello.Protocol.ProtocolVersion != proto.PeerControlProtocolVersion {
				t.Fatalf("peer protocol changed: %s", hello.Protocol.ProtocolVersion)
			}
		}
		if !slices.Equal(hello.Protocol.Capabilities, want) {
			t.Fatalf("%s capabilities = %v, want %v", fixture, hello.Protocol.Capabilities, want)
		}
	}
	airttyExpectErr(t, `{"code":"policyDenied","upgrade":{"target":"app","requiredVersion":"1.0"}}`, new(conn.APIError))
	airttyExpectErr(t, `{"code":"upgradeRequired","stage":"channel","retryable":true,"upgrade":{"target":"app","requiredVersion":"1.0"}}`, new(conn.APIError))
	if !conn.ErrCodeUpgradeRequired.Valid() || conn.ErrCodeUpgradeRequired.Retryable() {
		t.Fatal("invalid upgrade classification")
	}
}
