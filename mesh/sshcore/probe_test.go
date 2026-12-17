package sshcore

import (
	"context"
	"path/filepath"
	"strings"
	"testing"
)

func TestJumpProbeSplitsJumpAuthAndJumpForwardStages(t *testing.T) {
	vnet := newMemNet()
	jumpSrv := startTestSSHServer(t, vnet, "relay", "jump-secret", "", nil)
	targetSrv := startTestSSHServer(t, vnet, "ubuntu", "target-secret", "", nil)

	jHost, jPort := jumpSrv.addr()
	tHost, tPort := targetSrv.addr()
	khPath := filepath.Join(t.TempDir(), "known_hosts")

	approveAllHostKeys := PromptFunc(func(_ context.Context, item PromptItem) (PromptResponse, error) {
		if item.Kind == PromptHostKeyUnknown || item.Kind == PromptHostKeyChanged {
			return PromptResponse{PromptID: item.PromptID, Accepted: true, Remember: true}, nil
		}
		return PromptResponse{PromptID: item.PromptID, Accepted: false}, nil
	})
	opts := DialOptions{
		Transport:       tcpTransport(vnet.Dial),
		HostKeyCallback: testKnownHostsCallback(khPath, approveAllHostKeys, "jump-probe-test"),
		Broker:          approveAllHostKeys,
		PromptSessionID: "jump-probe-test",
	}

	// Case 1: Jump host TCP unreachable -> failedStage == "tcp"
	unreachableJump := TestConnection(context.Background(), ConnectionRequest{
		ServerID:       "srv-jump-tcp-fail",
		Host:           tHost,
		Port:           tPort,
		Username:       "ubuntu",
		AuthMethod:     "password",
		KnownHostsPath: khPath,
		TimeoutSeconds: 5,
		Jump: &JumpConfig{
			Host:       "127.0.0.1",
			Port:       59999,
			Username:   "relay",
			AuthMethod: "password",
		},
	}, fixtureCredentials(opts, fixturePassword("jump-secret"), fixturePassword("target-secret")))
	if unreachableJump.OK || unreachableJump.FailedStage != "tcp" {
		t.Fatalf("expected failedStage=tcp when jump TCP fails, got ok=%v stage=%q stages=%+v", unreachableJump.OK, unreachableJump.FailedStage, unreachableJump.Stages)
	}

	// Case 2: Jump host reachable, wrong jump password -> failedStage == "jumpAuth"
	wrongJumpAuth := TestConnection(context.Background(), ConnectionRequest{
		ServerID:       "srv-jump-auth-fail",
		Host:           tHost,
		Port:           tPort,
		Username:       "ubuntu",
		AuthMethod:     "password",
		KnownHostsPath: khPath,
		TimeoutSeconds: 5,
		Jump: &JumpConfig{
			Host:       jHost,
			Port:       jPort,
			Username:   "relay",
			AuthMethod: "password",
		},
	}, fixtureCredentials(opts, fixturePassword("wrong-jump-password"), fixturePassword("target-secret")))
	if wrongJumpAuth.OK || wrongJumpAuth.FailedStage != "jumpAuth" {
		t.Fatalf("expected failedStage=jumpAuth when jump password fails, got ok=%v stage=%q err=%q stages=%+v", wrongJumpAuth.OK, wrongJumpAuth.FailedStage, wrongJumpAuth.Error, wrongJumpAuth.Stages)
	}
	if len(wrongJumpAuth.Stages) != 2 || wrongJumpAuth.Stages[0].Name != "tcp" || wrongJumpAuth.Stages[0].Status != "ok" || wrongJumpAuth.Stages[1].Name != "jumpAuth" || wrongJumpAuth.Stages[1].Status != "failed" {
		t.Fatalf("unexpected stages for jumpAuth failure: %+v", wrongJumpAuth.Stages)
	}

	// Case 3: Jump host auth succeeds, but inner target is unreachable -> failedStage == "jumpForward"
	unreachableInner := TestConnection(context.Background(), ConnectionRequest{
		ServerID:       "srv-jump-fwd-fail",
		Host:           "127.0.0.1",
		Port:           59998,
		Username:       "ubuntu",
		AuthMethod:     "password",
		KnownHostsPath: khPath,
		TimeoutSeconds: 5,
		Jump: &JumpConfig{
			Host:       jHost,
			Port:       jPort,
			Username:   "relay",
			AuthMethod: "password",
		},
	}, fixtureCredentials(opts, fixturePassword("jump-secret"), fixturePassword("target-secret")))
	if unreachableInner.OK || unreachableInner.FailedStage != "jumpForward" {
		t.Fatalf("expected failedStage=jumpForward when inner dial fails, got ok=%v stage=%q err=%q stages=%+v", unreachableInner.OK, unreachableInner.FailedStage, unreachableInner.Error, unreachableInner.Stages)
	}
	if len(unreachableInner.Stages) != 3 ||
		unreachableInner.Stages[0].Name != "tcp" || unreachableInner.Stages[0].Status != "ok" ||
		unreachableInner.Stages[1].Name != "jumpAuth" || unreachableInner.Stages[1].Status != "ok" ||
		unreachableInner.Stages[2].Name != "jumpForward" || unreachableInner.Stages[2].Status != "failed" {
		t.Fatalf("unexpected stages for jumpForward failure: %+v", unreachableInner.Stages)
	}

	// Case 4: Full jump -> inner target success -> all 7 stages ok
	fullOK := TestConnection(context.Background(), ConnectionRequest{
		ServerID:       "srv-jump-ok",
		Host:           tHost,
		Port:           tPort,
		Username:       "ubuntu",
		AuthMethod:     "password",
		KnownHostsPath: khPath,
		TimeoutSeconds: 10,
		Jump: &JumpConfig{
			Host:       jHost,
			Port:       jPort,
			Username:   "relay",
			AuthMethod: "password",
		},
	}, fixtureCredentials(opts, fixturePassword("jump-secret"), fixturePassword("target-secret")))
	if !fullOK.OK || !fullOK.Authenticated {
		t.Fatalf("expected full jump probe OK, got stage=%q err=%q stages=%+v", fullOK.FailedStage, fullOK.Error, fullOK.Stages)
	}
	wantStageOrder := []string{"tcp", "jumpAuth", "jumpForward", "handshake", "hostKey", "auth", "probe"}
	if len(fullOK.Stages) != len(wantStageOrder) {
		t.Fatalf("expected %d stages, got %d: %+v", len(wantStageOrder), len(fullOK.Stages), fullOK.Stages)
	}
	for i, want := range wantStageOrder {
		if fullOK.Stages[i].Name != want || fullOK.Stages[i].Status != "ok" {
			t.Fatalf("stage[%d] = %+v, want name=%s status=ok", i, fullOK.Stages[i], want)
		}
	}
	if !strings.Contains(fullOK.RemoteSystemSummary, "Linux") {
		t.Fatalf("expected Linux remote summary, got %q", fullOK.RemoteSystemSummary)
	}
}
