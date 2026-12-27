package proto_test

import (
	"encoding/json"
	"strings"
	"testing"

	"sshmon/mesh/proto"
)

func TestACCRemoteTerminalOptionsAllowlistAndStrictJSON(t *testing.T) {
	validRaw := `{"term":"xterm-256color","colorterm":"truecolor","lang":"en_US.UTF-8","lc_ctype":"zh_CN.utf8","lc_all":"C.UTF-8","lc_messages":"POSIX.UTF-8","lc_collate":"en.UTF-8","lc_time":"ast_ES.UTF-8","lc_numeric":"ja_JP.UTF-8"}`
	var opts proto.RemoteTerminalOptions
	if err := json.Unmarshal([]byte(validRaw), &opts); err != nil {
		t.Fatalf("valid RemoteTerminalOptions failed: %v", err)
	}
	env, err := opts.ToEnvMap()
	if err != nil {
		t.Fatalf("ToEnvMap failed: %v", err)
	}
	if env["TERM"] != "xterm-256color" || env["COLORTERM"] != "truecolor" || env["LANG"] != "en_US.UTF-8" ||
		env["LC_CTYPE"] != "zh_CN.utf8" || env["LC_ALL"] != "C.UTF-8" || env["LC_MESSAGES"] != "POSIX.UTF-8" ||
		env["LC_COLLATE"] != "en.UTF-8" || env["LC_TIME"] != "ast_ES.UTF-8" || env["LC_NUMERIC"] != "ja_JP.UTF-8" {
		t.Fatalf("unexpected env map: %+v", env)
	}

	// Empty options default TERM to xterm-256color; explicit empty term/colorterm allowed, explicit empty/null locales rejected (§2.5).
	for _, okEmpty := range []string{`{}`, `{"term":""}`, `{"colorterm":""}`} {
		var empty proto.RemoteTerminalOptions
		if err := json.Unmarshal([]byte(okEmpty), &empty); err != nil {
			t.Fatalf("expected valid RemoteTerminalOptions for %s: %v", okEmpty, err)
		}
		if empty.EffectiveTerm() != proto.DefaultRemoteTerm {
			t.Fatalf("EffectiveTerm = %q, want %q", empty.EffectiveTerm(), proto.DefaultRemoteTerm)
		}
	}
	for _, badEmptyOrNull := range []string{
		`{"lang":""}`, `{"lc_ctype":""}`, `{"lc_all":""}`, `{"lc_messages":""}`,
		`{"lc_collate":""}`, `{"lc_time":""}`, `{"lc_numeric":""}`,
		`{"lang":null}`, `{"lc_all":null}`, `{"term":null}`, `{"colorterm":null}`,
	} {
		if err := json.Unmarshal([]byte(badEmptyOrNull), new(proto.RemoteTerminalOptions)); err == nil {
			t.Errorf("expected RemoteTerminalOptions decode error for %s", badEmptyOrNull)
		}
	}

	// Strictly reject proxy, SSH agent, AirTTY hooks, PATH, loader vars, and unlisted LC_* keys.
	for _, key := range []string{
		"HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy",
		"ALL_PROXY", "all_proxy", "NO_PROXY", "no_proxy",
		"SSH_AUTH_SOCK", "AIRTTY_HOOK_TOKEN", "AIRTTY_HOOK_SOCKET",
		"PATH", "LD_PRELOAD", "DYLD_INSERT_LIBRARIES",
		"lc_monetary", "LC_CTYPE", "env",
	} {
		raw := `{"` + key + `":"value"}`
		var bad proto.RemoteTerminalOptions
		err := json.Unmarshal([]byte(raw), &bad)
		if err == nil || !strings.Contains(err.Error(), "unknown field") {
			t.Fatalf("expected unknown-field error for %s, got %v", raw, err)
		}
	}

	// Duplicate keys must be rejected.
	if err := json.Unmarshal([]byte(`{"term":"xterm","term":"screen"}`), new(proto.RemoteTerminalOptions)); err == nil {
		t.Fatal("duplicate key must fail")
	}

	// Exact TERM regex boundaries.
	if err := (proto.RemoteTerminalOptions{Term: strings.Repeat("a", 64)}).Validate(); err != nil {
		t.Fatalf("64-char term failed: %v", err)
	}
	for _, badTerm := range []string{strings.Repeat("a", 65), "xterm 256", "xterm;id", "xterm\n"} {
		if err := (proto.RemoteTerminalOptions{Term: badTerm}).Validate(); err == nil {
			t.Errorf("bad term %q must fail", badTerm)
		}
	}

	// Exact COLORTERM enum.
	for _, okCT := range []string{"", "truecolor", "24bit"} {
		if err := (proto.RemoteTerminalOptions{ColorTerm: okCT}).Validate(); err != nil {
			t.Errorf("colorterm %q failed: %v", okCT, err)
		}
	}
	for _, badCT := range []string{"256color", "TRUECOLOR", "16bit"} {
		if err := (proto.RemoteTerminalOptions{ColorTerm: badCT}).Validate(); err == nil {
			t.Errorf("bad colorterm %q must fail", badCT)
		}
	}

	// Exact UTF-8 locale validation (§2.5).
	for _, okLoc := range []string{"en_US.UTF-8", "zh_CN.utf8", "en.UTF-8", "ast_ES.UTF-8", "C.UTF-8", "POSIX.UTF-8"} {
		if !proto.ValidUTF8Locale(okLoc) {
			t.Errorf("locale %q must be valid", okLoc)
		}
	}
	for _, badLoc := range []string{
		"", "UTF-8", "utf8", "C.utf8", "POSIX.utf8", "en_US.ISO8859-1",
		"en_US.UTF-8;id", "en_US.UTF-8\n", "aaaa_US.UTF-8", "en_USA.UTF-8",
		"12_US.UTF-8", strings.Repeat("a", 27) + ".UTF-8",
	} {
		if proto.ValidUTF8Locale(badLoc) {
			t.Errorf("locale %q must be rejected", badLoc)
		}
	}
}

func TestACCStreamOpenRequestFourModeMatrix(t *testing.T) {
	// 1) PEER_PTY create mode.
	createReq := proto.StreamOpenRequest{
		ControlProtocol:       "2.0",
		Kind:                  proto.StreamPeerPTY,
		AccessID:              testAccessID,
		HostOnlineSessionID:   testHostOnlineID,
		AttachMode:            proto.PTYAttachCreate,
		ClientInstanceID:      "ci-550e8400-e29b-41d4-a716-446655440010",
		Cols:                  120,
		Rows:                  36,
		RemoteTerminalOptions: &proto.RemoteTerminalOptions{Term: "xterm-256color", ColorTerm: "truecolor", Lang: "en_US.UTF-8"},
		Command:               "/bin/zsh",
		Args:                  []string{"-l"},
		Cwd:                   "/Users/dev/project",
		Labels:                map[string]string{"workspaceId": "ws-1"},
		RingCapacityBytes:     1 << 20,
		Resumable:             true,
		DisplayHintDeviceName: "iPhone 17 Pro",
	}
	if err := proto.ValidateACCStreamOpenRequest(createReq); err != nil {
		t.Fatalf("valid PEER_PTY create failed: %v", err)
	}
	for name, mutate := range map[string]func(*proto.StreamOpenRequest){
		"sessionId":               func(r *proto.StreamOpenRequest) { r.SessionID = "client-picked" },
		"resumeOffset":            func(r *proto.StreamOpenRequest) { r.ResumeOffset = 10 },
		"resumeBackendId":         func(r *proto.StreamOpenRequest) { r.ResumeBackendID = testBackendID },
		"controlLease":            func(r *proto.StreamOpenRequest) { r.ControlLease = "lease-1" },
		"ackedShellGeneration":    func(r *proto.StreamOpenRequest) { r.AckedShellGeneration = 1 },
		"expectedShellGeneration": func(r *proto.StreamOpenRequest) { r.ExpectedShellGeneration = 1 },
		"colsTooSmall":            func(r *proto.StreamOpenRequest) { r.Cols = 1 },
		"rowsZero":                func(r *proto.StreamOpenRequest) { r.Rows = 0 },
		"relativeCwd":             func(r *proto.StreamOpenRequest) { r.Cwd = "relative/dir" },
		"uncleanCwd":              func(r *proto.StreamOpenRequest) { r.Cwd = "/Users/dev/../etc" },
		"trailingSlashCwd":        func(r *proto.StreamOpenRequest) { r.Cwd = "/Users/dev/" },
		"nulCwd":                  func(r *proto.StreamOpenRequest) { r.Cwd = "/tmp/\x00evil" },
		"argsWithoutCommand":      func(r *proto.StreamOpenRequest) { r.Command = ""; r.Args = []string{"-c"} },
		"legacyGrantTicket":       func(r *proto.StreamOpenRequest) { r.GrantTicket = "old" },
		"legacyEnv":               func(r *proto.StreamOpenRequest) { r.Env = map[string]string{"A": "B"} },
		"legacyTerm":              func(r *proto.StreamOpenRequest) { r.Term = "xterm" },
		"wrongProtocol":           func(r *proto.StreamOpenRequest) { r.ControlProtocol = "1.0" },
	} {
		bad := createReq
		mutate(&bad)
		if err := proto.ValidateACCStreamOpenRequest(bad); err == nil {
			t.Errorf("PEER_PTY create negative %s must fail", name)
		}
	}

	// 2) PEER_PTY attach / takeover modes.
	for _, mode := range []string{proto.PTYAttachAttach, proto.PTYAttachTakeover} {
		attachReq := proto.StreamOpenRequest{
			ControlProtocol:         "2.0",
			Kind:                    proto.StreamPeerPTY,
			AccessID:                testAccessID,
			HostOnlineSessionID:     testHostOnlineID,
			AttachMode:              mode,
			ClientInstanceID:        "ci-550e8400-e29b-41d4-a716-446655440010",
			SessionID:               "mpty-ep7-4b1c001122334455",
			Cols:                    100,
			Rows:                    30,
			Resumable:               true,
			ResumeOffset:            512,
			ResumeBackendID:         testBackendID,
			ControlLease:            "lease-1",
			AckedShellGeneration:    2,
			ExpectedShellGeneration: 2,
		}
		if err := proto.ValidateACCStreamOpenRequest(attachReq); err != nil {
			t.Fatalf("valid PEER_PTY %s failed: %v", mode, err)
		}
		for name, mutate := range map[string]func(*proto.StreamOpenRequest){
			"missingSessionId":      func(r *proto.StreamOpenRequest) { r.SessionID = "" },
			"remoteTerminalOptions": func(r *proto.StreamOpenRequest) { r.RemoteTerminalOptions = &proto.RemoteTerminalOptions{} },
			"command":               func(r *proto.StreamOpenRequest) { r.Command = "/bin/sh" },
			"args":                  func(r *proto.StreamOpenRequest) { r.Args = []string{"-i"} },
			"cwd":                   func(r *proto.StreamOpenRequest) { r.Cwd = "/tmp" },
			"labels":                func(r *proto.StreamOpenRequest) { r.Labels = map[string]string{"k": "v"} },
			"ringCapacityBytes":     func(r *proto.StreamOpenRequest) { r.RingCapacityBytes = 4096 },
		} {
			bad := attachReq
			mutate(&bad)
			if err := proto.ValidateACCStreamOpenRequest(bad); err == nil {
				t.Errorf("PEER_PTY %s negative %s must fail", mode, name)
			}
		}
	}

	// 3) PEER_PTY observe mode.
	observeReq := proto.StreamOpenRequest{
		ControlProtocol:         "2.0",
		Kind:                    proto.StreamPeerPTY,
		AccessID:                testAccessID,
		HostOnlineSessionID:     testHostOnlineID,
		AttachMode:              proto.PTYAttachObserve,
		ClientInstanceID:        "ci-550e8400-e29b-41d4-a716-446655440010",
		SessionID:               "mpty-ep7-4b1c001122334455",
		ExpectedShellGeneration: 3,
		Resumable:               true,
		ResumeOffset:            18432,
	}
	if err := proto.ValidateACCStreamOpenRequest(observeReq); err != nil {
		t.Fatalf("valid PEER_PTY observe failed: %v", err)
	}
	for name, mutate := range map[string]func(*proto.StreamOpenRequest){
		"cols":                  func(r *proto.StreamOpenRequest) { r.Cols = 80 },
		"rows":                  func(r *proto.StreamOpenRequest) { r.Rows = 24 },
		"controlLease":          func(r *proto.StreamOpenRequest) { r.ControlLease = "lease" },
		"ackedShellGeneration":  func(r *proto.StreamOpenRequest) { r.AckedShellGeneration = 1 },
		"remoteTerminalOptions": func(r *proto.StreamOpenRequest) { r.RemoteTerminalOptions = &proto.RemoteTerminalOptions{} },
		"name":                  func(r *proto.StreamOpenRequest) { r.Name = "hijack" },
	} {
		bad := observeReq
		mutate(&bad)
		if err := proto.ValidateACCStreamOpenRequest(bad); err == nil {
			t.Errorf("PEER_PTY observe negative %s must fail", name)
		}
	}

	// 4) Non-PTY business streams + transport control streams + unknown kind fail-closed.
	for _, req := range []proto.StreamOpenRequest{
		{ControlProtocol: "2.0", Kind: proto.StreamPeerHello},
		{ControlProtocol: "2.0", Kind: proto.StreamPingDiag, ClientTime: 123456},
		{ControlProtocol: "2.0", Kind: proto.StreamAccessRequest},
		{ControlProtocol: "2.0", Kind: proto.StreamPeerSFTP, AccessID: testAccessID, HostOnlineSessionID: testHostOnlineID, Resumable: true, ResumeBackendID: testBackendID},
		{ControlProtocol: "2.0", Kind: proto.StreamHostSSH, AccessID: testAccessID, HostOnlineSessionID: testHostOnlineID},
		{ControlProtocol: "2.0", Kind: proto.StreamSubnetTCP, AccessID: testAccessID, HostOnlineSessionID: testHostOnlineID, Target: "192.168.1.50:22"},
		{ControlProtocol: "2.0", Kind: proto.StreamLocalPort, AccessID: testAccessID, HostOnlineSessionID: testHostOnlineID, RemotePort: 8080},
		{ControlProtocol: "2.0", Kind: proto.StreamPeerMetrics, AccessID: testAccessID, HostOnlineSessionID: testHostOnlineID},
		{ControlProtocol: "2.0", Kind: proto.StreamPeerPTYCtrl, AccessID: testAccessID, HostOnlineSessionID: testHostOnlineID},
	} {
		if err := proto.ValidateACCStreamOpenRequest(req); err != nil {
			t.Fatalf("valid %s request failed: %v", req.Kind, err)
		}
	}
	for _, bad := range []proto.StreamOpenRequest{
		{ControlProtocol: "2.0", Kind: proto.StreamSubnetTCP, AccessID: testAccessID, HostOnlineSessionID: testHostOnlineID},
		{ControlProtocol: "2.0", Kind: proto.StreamLocalPort, AccessID: testAccessID, HostOnlineSessionID: testHostOnlineID},
		{ControlProtocol: "2.0", Kind: proto.StreamPeerSFTP, AccessID: testAccessID, HostOnlineSessionID: testHostOnlineID, AttachMode: proto.PTYAttachObserve},
		{ControlProtocol: "2.0", Kind: proto.StreamPeerSFTP, AccessID: testAccessID, HostOnlineSessionID: testHostOnlineID, ResumeOffset: 10},
		{ControlProtocol: "2.0", Kind: proto.StreamKind("UNKNOWN_KIND"), AccessID: testAccessID, HostOnlineSessionID: testHostOnlineID},
		{ControlProtocol: "2.0", Kind: proto.StreamPingDiag, AccessID: testAccessID},
	} {
		if err := proto.ValidateACCStreamOpenRequest(bad); err == nil {
			t.Errorf("expected invalid request to fail: %+v", bad)
		}
	}

	// Raw JSON strict presence/allowlist decoding rejects zero-valued forbidden fields & legacy keys (§2.5, §3.3).
	rawCreate := `{"kind":"PEER_PTY","controlProtocol":"2.0","accessId":"` + string(testAccessID) + `","hostOnlineSessionId":"` + string(testHostOnlineID) + `","attachMode":"create","clientInstanceId":"ci-1","cols":120,"rows":36}`
	if _, err := proto.DecodeACCStreamOpenRequest([]byte(rawCreate)); err != nil {
		t.Fatalf("valid raw create failed: %v", err)
	}
	rawObserve := `{"kind":"PEER_PTY","controlProtocol":"2.0","accessId":"` + string(testAccessID) + `","hostOnlineSessionId":"` + string(testHostOnlineID) + `","attachMode":"observe","clientInstanceId":"ci-1","sessionId":"mpty-1"}`
	if _, err := proto.DecodeACCStreamOpenRequest([]byte(rawObserve)); err != nil {
		t.Fatalf("valid raw observe failed: %v", err)
	}
	rawAttach := `{"kind":"PEER_PTY","controlProtocol":"2.0","accessId":"` + string(testAccessID) + `","hostOnlineSessionId":"` + string(testHostOnlineID) + `","attachMode":"attach","clientInstanceId":"ci-1","sessionId":"mpty-1"}`
	if _, err := proto.DecodeACCStreamOpenRequest([]byte(rawAttach)); err != nil {
		t.Fatalf("valid raw attach failed: %v", err)
	}
	rawSFTP := `{"kind":"PEER_SFTP","controlProtocol":"2.0","accessId":"` + string(testAccessID) + `","hostOnlineSessionId":"` + string(testHostOnlineID) + `"}`
	if _, err := proto.DecodeACCStreamOpenRequest([]byte(rawSFTP)); err != nil {
		t.Fatalf("valid raw SFTP failed: %v", err)
	}

	inject := func(base, extra string) string { return base[:len(base)-1] + "," + extra + "}" }
	for _, badRaw := range []string{
		inject(rawCreate, `"sessionId":""`),
		inject(rawCreate, `"resumeOffset":0`),
		inject(rawCreate, `"resumeBackendId":""`),
		inject(rawCreate, `"controlLease":""`),
		inject(rawCreate, `"ackedShellGeneration":0`),
		inject(rawCreate, `"expectedShellGeneration":0`),
		inject(rawCreate, `"name":"tab-1"`),
		inject(rawCreate, `"name":""`),
		inject(rawCreate, `"env":{}`),
		inject(rawCreate, `"grantTicket":""`),
		inject(rawCreate, `"term":""`),
		inject(rawCreate, `"deviceName":""`),
		inject(rawCreate, `"remoteTerminalOptions":null`),
		inject(rawCreate, `"args":null`),
		inject(rawCreate, `"cwd":""`),
		inject(rawCreate, `"command":""`),
		inject(rawCreate, `"args":[]`),
		inject(rawCreate, `"ringCapacityBytes":0`),
		inject(rawCreate, `"displayHintDeviceName":""`),
		inject(rawCreate, `"unknownKey":1`),
		inject(rawAttach, `"remoteTerminalOptions":null`),
		inject(rawAttach, `"remoteTerminalOptions":{}`),
		inject(rawAttach, `"command":""`),
		inject(rawAttach, `"args":[]`),
		inject(rawAttach, `"cwd":""`),
		inject(rawAttach, `"labels":{}`),
		inject(rawAttach, `"ringCapacityBytes":0`),
		inject(rawAttach, `"env":{}`),
		inject(rawAttach, `"cols":0,"rows":0`),
		inject(rawAttach, `"cols":80`),
		inject(rawAttach, `"controlLease":""`),
		inject(rawAttach, `"ackedShellGeneration":0`),
		inject(rawAttach, `"expectedShellGeneration":0`),
		inject(rawObserve, `"cols":0`),
		inject(rawObserve, `"rows":0`),
		inject(rawObserve, `"controlLease":""`),
		inject(rawObserve, `"ackedShellGeneration":0`),
		inject(rawObserve, `"command":""`),
		inject(rawObserve, `"args":[]`),
		inject(rawObserve, `"labels":{}`),
		inject(rawObserve, `"remoteTerminalOptions":null`),
		inject(rawObserve, `"resumable":false,"resumeOffset":0`),
		inject(rawObserve, `"resumeOffset":0`),
		inject(rawObserve, `"expectedShellGeneration":0`),
		inject(rawSFTP, `"cols":0`),
		inject(rawSFTP, `"attachMode":""`),
		inject(rawSFTP, `"sessionId":""`),
		inject(rawSFTP, `"env":{}`),
		inject(rawSFTP, `"target":""`),
		inject(rawSFTP, `"remotePort":0`),
		inject(rawSFTP, `"resumable":false,"resumeOffset":0`),
		`{"kind":"PEER_HELLO","controlProtocol":"2.0","clientTime":0}`,
		`{"kind":"ACCESS_REQUEST","controlProtocol":"2.0","accessId":""}`,
		rawCreate + ` {}`,
	} {
		if _, err := proto.DecodeACCStreamOpenRequest([]byte(badRaw)); err == nil {
			t.Errorf("DecodeACCStreamOpenRequest must reject %s", badRaw)
		}
	}
	// Explicit resumeOffset:0 with resumable:true remains valid.
	if _, err := proto.DecodeACCStreamOpenRequest([]byte(inject(rawObserve, `"resumable":true,"resumeOffset":0`))); err != nil {
		t.Fatalf("resumable=true with resumeOffset=0 must succeed: %v", err)
	}
}

func TestACCEgressConnScopeAndStreamOpenErrors(t *testing.T) {
	// EgressPurpose & EgressMode & DialEgressDecision.
	for _, p := range []proto.EgressPurpose{
		proto.EgressDirectSSH, proto.EgressMeshPeer, proto.EgressCoordination,
		proto.EgressRelayUDP, proto.EgressRelayWSS, proto.EgressSTUN, proto.EgressDNS,
	} {
		var dec proto.EgressPurpose
		if err := json.Unmarshal([]byte(`"`+string(p)+`"`), &dec); err != nil || dec != p {
			t.Fatalf("EgressPurpose %q decode failed: %v", p, err)
		}
	}
	sshDecision := proto.DialEgressDecision{
		Mode:                 proto.EgressBypassStrict,
		AllowCoordinatorSTUN: true,
		CanonicalHostKey:     "srv-prod-01",
	}
	if err := sshDecision.ValidateForPurpose(proto.EgressDirectSSH); err != nil {
		t.Fatalf("directSSH decision failed: %v", err)
	}
	if err := sshDecision.ValidateForPurpose(proto.EgressMeshPeer); err == nil {
		t.Fatal("meshPeer decision with non-empty canonicalHostKey must fail")
	}
	meshDecision := proto.DialEgressDecision{Mode: proto.EgressDirectOS, AllowCoordinatorSTUN: true}
	if err := meshDecision.ValidateForPurpose(proto.EgressMeshPeer); err != nil {
		t.Fatalf("meshPeer decision failed: %v", err)
	}
	if err := meshDecision.ValidateForPurpose(proto.EgressDirectSSH); err == nil {
		t.Fatal("directSSH decision without canonicalHostKey must fail")
	}

	// ConnScopeKey comparability and validation.
	principal := proto.MeshPrincipal{ServerFingerprint: testServerFP, UserID: "usr-1"}
	kLocal := proto.LocalConnScopeKey(testLocalHostID)
	kMesh1 := proto.MeshConnScopeKey(testLocalHostID, principal, testHostOnlineID)
	kMesh2 := proto.MeshConnScopeKey(testLocalHostID, principal, testGuestOnlineID)
	if err := kLocal.Validate(); err != nil {
		t.Fatalf("kLocal invalid: %v", err)
	}
	if err := kMesh1.Validate(); err != nil {
		t.Fatalf("kMesh1 invalid: %v", err)
	}
	scopes := map[proto.ConnScopeKey]string{kLocal: "local", kMesh1: "m1", kMesh2: "m2"}
	if len(scopes) != 3 || scopes[kLocal] != "local" || scopes[kMesh1] != "m1" || scopes[kMesh2] != "m2" {
		t.Fatalf("ConnScopeKey map keying failed: %+v", scopes)
	}
	if err := (proto.ConnScopeKey{Kind: proto.ScopeLocal, LocalHostID: testLocalHostID, UserID: "usr-1"}).Validate(); err == nil {
		t.Fatal("local scope key with userId must fail")
	}
	if err := (proto.ConnScopeKey{Kind: proto.ScopeMesh, LocalHostID: testLocalHostID}).Validate(); err == nil {
		t.Fatal("mesh scope key missing principal/session must fail")
	}

	// StreamOpenErrorCode: 5 existing + 13 Peer ACC codes = 18 valid; coordinator-only codes rejected.
	peerCodes := []proto.StreamOpenErrorCode{
		proto.StreamOpenUpgradeRequired, proto.StreamOpenMaxSessions, proto.StreamOpenInvalidRequest,
		proto.StreamOpenSessionNotFound, proto.StreamOpenSessionTerminated,
		proto.StreamOpenOffline, proto.StreamOpenOnlineSessionClosed, proto.StreamOpenAuthorizationUnavailable,
		proto.StreamOpenAuthorizationStale, proto.StreamOpenAccessDenied, proto.StreamOpenAccessRevoked,
		proto.StreamOpenGrantExpired, proto.StreamOpenResourceScopeMismatch, proto.StreamOpenConfirmationExpired,
		proto.StreamOpenInteractionUnavailable, proto.StreamOpenAccessLimitReached, proto.StreamOpenResumeUnavailable,
		proto.StreamOpenPrivacyModeConflict,
	}
	for _, c := range peerCodes {
		var dec proto.StreamOpenErrorCode
		if err := json.Unmarshal([]byte(`"`+string(c)+`"`), &dec); err != nil || dec != c {
			t.Fatalf("StreamOpenErrorCode %q failed: %v", c, err)
		}
	}
	for _, nonPeer := range []string{"deviceRemoved", "devicePendingApproval", "totpRequired", "twoFactorRequired", "impactChanged", "unknown"} {
		if err := json.Unmarshal([]byte(`"`+nonPeer+`"`), new(proto.StreamOpenErrorCode)); err == nil {
			t.Errorf("non-peer error code %q must be rejected on StreamOpenErrorCode", nonPeer)
		}
	}
}
