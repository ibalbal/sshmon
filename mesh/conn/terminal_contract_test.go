package conn_test

import (
	"encoding/json"
	"reflect"
	"testing"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func TestQ41TerminalGoldens(t *testing.T) {
	for _, fixture := range []struct {
		name  string
		value any
	}{
		{"pty.error", new(conn.PTYErrorControlMessage)},
		{"exec.exit", new(conn.ExecExitPayload)},
		{"exec.timeout", new(conn.ExecExitPayload)},
		{"exec.output-limit", new(conn.ExecExitPayload)},
		{"exec.error", new(conn.ExecExitPayload)},
		{"monitor.error", new(conn.MonitorErrorMessage)},
	} {
		t.Run(fixture.name, func(t *testing.T) {
			raw := airttyReadGolden(t, "q41/"+fixture.name+".json")
			if err := airttyDecodeStrict(raw, fixture.value); err != nil {
				t.Fatal(err)
			}
			roundTrip, err := json.Marshal(fixture.value)
			if err != nil || !reflect.DeepEqual(airttySemanticJSON(t, raw), airttySemanticJSON(t, roundTrip)) {
				t.Fatalf("round trip: %s (%v)", roundTrip, err)
			}
			switch payload := fixture.value.(type) {
			case *conn.PTYErrorControlMessage:
				if payload.Type != conn.PTYControlTypeError || payload.Error.Code != conn.ErrCodePolicyDenied ||
					payload.Error.Reason != proto.DenyRevoked || payload.Error.Detail == nil || payload.Error.Detail.RevokedAt == nil {
					t.Fatalf("unexpected PTY denial: %+v", payload)
				}
			case *conn.MonitorErrorMessage:
				if payload.Kind != conn.MonitorKindError || payload.Error.Code != conn.ErrCodePolicyDenied ||
					payload.Error.Reason != proto.DenyExpired || payload.Error.Detail == nil || payload.Error.Detail.ExpiresAt == nil {
					t.Fatalf("unexpected monitor denial: %+v", payload)
				}
			case *conn.ExecExitPayload:
				checkExecTerminalGolden(t, fixture.name, payload)
			}
		})
	}
}

func checkExecTerminalGolden(t *testing.T, name string, payload *conn.ExecExitPayload) {
	t.Helper()
	var code *int
	var wantError conn.ErrorCode
	switch name {
	case "exec.exit":
		n := 0
		code = &n
	case "exec.timeout":
		n := 124
		code, wantError = &n, conn.ErrCodeTimedOut
	case "exec.output-limit":
		n := 1
		code, wantError = &n, conn.ErrCodeOutputLimitExceeded
	case "exec.error":
		wantError = conn.ErrCodeAuthFailed
	}
	if !reflect.DeepEqual(payload.ExitCode, code) {
		t.Fatalf("unexpected exec exit code: %+v", payload)
	}
	if (wantError == "" && payload.Error != nil) ||
		(wantError != "" && (payload.Error == nil || payload.Error.Code != wantError || payload.Error.Retryable != wantError.Retryable())) {
		t.Fatalf("unexpected exec error: %+v", payload.Error)
	}
}
