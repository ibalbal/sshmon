package ptyhost

import (
	"bytes"
	"context"
	"encoding/json"
	"sshmon/mesh/frame"
	"sshmon/mesh/internal/testkit"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"sshmon/mesh/proto"
)

func TestMultiAttachStalledObserverDecoupledAndOverflowRecovery(t *testing.T) {
	// Deliberately tiny 96-byte ring so a multi-byte UTF-8 burst overflows mid-rune.
	mgr, mu, handles, _ := newStubPTYManager(96)
	defer mgr.CloseAll()

	mac := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-1", NodeID: "mac", ClientInstanceID: "m1", DeviceName: "Mac"}
	ios := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-1", NodeID: "ios", ClientInstanceID: "i1", DeviceName: "SlowPhone"}

	sess, _, err := mgr.GetOrCreate("stall-sess", mac, CreateOptions{Cols: 120, Rows: 40})
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	macCli := attachTestClient(t, ctx, sess, mac, proto.StreamOpenRequest{ClientInstanceID: "m1", Kind: proto.StreamPeerPTY, SessionID: "stall-sess", Cols: 120, Rows: 40}, false)
	defer macCli.conn.Close()

	// iPhone reads openResp ONLY and then completely stops calling Read (stalled observer).
	iosCli := attachTestClient(t, ctx, sess, ios, proto.StreamOpenRequest{ClientInstanceID: "i1", Kind: proto.StreamPeerPTY, SessionID: "stall-sess", Cols: 56, Rows: 28, AttachMode: proto.PTYAttachObserve}, true)
	defer iosCli.conn.Close()

	// Produce "INIT" (4B) + 80 * "你" (240B) + "Z" (1B) = 245B (> 96B ring).
	// rawBase = 245 - 96 = 149, which lands inside a 3-byte UTF-8 rune ("你" starts at 4,7,...,148,151).
	burst := "INIT" + strings.Repeat("你", 80) + "Z"
	writeErrCh := make(chan error, 1)
	go func() {
		// Write in small chunks while Mac actively drains and iPhone stays completely blocked.
		for off := 0; off < len(burst); off += 32 {
			end := min(off+32, len(burst))
			if _, werr := fake.OutW.Write([]byte(burst[off:end])); werr != nil {
				writeErrCh <- werr
				return
			}
		}
		writeErrCh <- nil
	}()

	// Fast controller Mac MUST receive all 245 bytes cleanly while iPhone is totally stalled!
	var macGot bytes.Buffer
	macReadDone := make(chan error, 1)
	go func() {
		for macGot.Len() < len(burst) {
			ft, payload, rerr := frame.Read(macCli.br)
			if rerr != nil {
				macReadDone <- rerr
				return
			}
			if ft == proto.PTYFrameData {
				macGot.Write(payload)
			}
		}
		macReadDone <- nil
	}()

	select {
	case rerr := <-macReadDone:
		if rerr != nil {
			t.Fatalf("mac read failed: %v", rerr)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("readPTYLoop/controller stalled by slow observer! macGot=%d/%d", macGot.Len(), len(burst))
	}
	if werr := <-writeErrCh; werr != nil {
		t.Fatalf("producer write error: %v", werr)
	}
	if macGot.String() != burst {
		t.Fatalf("controller bytes corrupted: got %d want %d", macGot.Len(), len(burst))
	}

	// Finish PTY so both legs drain cleanly and exit.
	fake.Finish(0)

	// Drain Mac's exit frame.
	macExited := false
	for !macExited {
		ft, payload, rerr := frame.Read(macCli.br)
		if rerr != nil {
			t.Fatalf("mac wait exit: %v", rerr)
		}
		if ft == proto.PTYFrameExit {
			var ep frame.ExitPayload
			_ = json.Unmarshal(payload, &ep)
			if ep.ExitCode != 0 {
				t.Fatalf("expected mac exitCode=0, got %d", ep.ExitCode)
			}
			macExited = true
		}
	}

	// Now stalled iPhone wakes up and drains: must receive overflow_reset with aligned BaseOffset,
	// OverflowRecoverySequence, valid UTF-8 aligned data ending in "Z", and PTYFrameExit(0)!
	var sawOverflow bool
	var overflowCtrl proto.PTYControlPayload
	var sawRecovery bool
	var postRecovery bytes.Buffer
	var iosExited bool
	for !iosExited {
		ft, payload, rerr := frame.Read(iosCli.br)
		if rerr != nil {
			t.Fatalf("ios read after stall: %v (sawOverflow=%v sawRecovery=%v post=%q)", rerr, sawOverflow, sawRecovery, postRecovery.String())
		}
		switch ft {
		case proto.PTYFrameControl:
			var ctrl proto.PTYControlPayload
			if json.Unmarshal(payload, &ctrl) == nil && ctrl.Type == proto.PTYControlOverflowReset {
				sawOverflow = true
				overflowCtrl = ctrl
			}
		case proto.PTYFrameData:
			if sawOverflow && !sawRecovery {
				if string(payload) != OverflowRecoverySequence {
					t.Fatalf("expected OverflowRecoverySequence immediately after overflow_reset, got %q", string(payload))
				}
				sawRecovery = true
				continue
			}
			if sawRecovery {
				postRecovery.Write(payload)
			}
		case proto.PTYFrameExit:
			iosExited = true
		}
	}

	if !sawOverflow || !sawRecovery {
		t.Fatalf("expected overflow_reset + recovery sequence for stalled observer, got sawOverflow=%v sawRecovery=%v", sawOverflow, sawRecovery)
	}
	rawBase := uint64(len(burst) - 96)
	if overflowCtrl.BaseOffset <= rawBase {
		t.Fatalf("expected aligned BaseOffset > rawBase(%d), got %d", rawBase, overflowCtrl.BaseOffset)
	}
	if overflowCtrl.RecoveryBytes != len(OverflowRecoverySequence) {
		t.Fatalf("expected RecoveryBytes=%d, got %d", len(OverflowRecoverySequence), overflowCtrl.RecoveryBytes)
	}
	if !utf8.Valid(postRecovery.Bytes()) {
		t.Fatalf("expected valid UTF-8 after observer overflow recovery, got %x", postRecovery.Bytes())
	}
	if !strings.HasPrefix(postRecovery.String(), "你") || !strings.HasSuffix(postRecovery.String(), "Z") {
		t.Fatalf("unexpected post-recovery output: %q", postRecovery.String())
	}
	if overflowCtrl.BaseOffset+uint64(postRecovery.Len()) != uint64(len(burst)) {
		t.Fatalf("offset accounting mismatch: base(%d) + len(%d) != total(%d)",
			overflowCtrl.BaseOffset, postRecovery.Len(), len(burst))
	}

	testkit.WaitForCondition(t, 2*time.Second, "exited session removed after all attachments exit", func() bool {
		return mgr.ActiveCount() == 0
	})
}

func TestRingBudgetDefaultsClampingAndGlobalCap(t *testing.T) {
	defaultMgr := NewHost()
	if defaultMgr.ringCap != 256*1024 {
		t.Fatalf("expected default plain shell ringCap=256KiB, got %d", defaultMgr.ringCap)
	}
	if defaultMgr.maxTotalRingBytes != 128*1024*1024 {
		t.Fatalf("expected global ring budget=128MiB, got %d", defaultMgr.maxTotalRingBytes)
	}

	if got := resolvePTYRingCapacity(0, nil, defaultPTYRingCapacity); got != 256*1024 {
		t.Fatalf("plain shell default: got %d want 256KiB", got)
	}
	if got := resolvePTYRingCapacity(0, map[string]string{"agentKind": "none"}, defaultPTYRingCapacity); got != 256*1024 {
		t.Fatalf("agentKind=none default: got %d want 256KiB", got)
	}
	if got := resolvePTYRingCapacity(0, map[string]string{"agentKind": "claude"}, defaultPTYRingCapacity); got != 2*1024*1024 {
		t.Fatalf("agent default: got %d want 2MiB", got)
	}
	if got := resolvePTYRingCapacity(1024, nil, defaultPTYRingCapacity); got != 256*1024 {
		t.Fatalf("clamp min: got %d want 256KiB", got)
	}
	if got := resolvePTYRingCapacity(16*1024*1024, nil, defaultPTYRingCapacity); got != 4*1024*1024 {
		t.Fatalf("clamp max: got %d want 4MiB", got)
	}
	if got := resolvePTYRingCapacity(3*1024*1024, nil, defaultPTYRingCapacity); got != 3*1024*1024 {
		t.Fatalf("explicit 3MiB: got %d want 3MiB", got)
	}

	// Enforce budget cap cleanly with explicit error (using 8 MiB budget to stay lean under -race).
	mgr, _, _, _ := newStubPTYManager(defaultPTYRingCapacity)
	mgr.maxTotalRingBytes = 8 * 1024 * 1024
	defer mgr.CloseAll()

	caller := Caller{Pub: testkit.MustGenTestPubKey(t), UserID: "u-budget"}

	sAgent, _, err := mgr.GetOrCreate("agent-1", caller, CreateOptions{
		Labels: map[string]string{"agentKind": "codex"},
	})
	if err != nil {
		t.Fatalf("create agent-1: %v", err)
	}
	if info, _ := sAgent.SnapshotInfo(); info.RingCapacityBytes != 2*1024*1024 {
		t.Fatalf("expected 2MiB agent ring, got %d", info.RingCapacityBytes)
	}

	if _, _, err := mgr.GetOrCreate("big-1", caller, CreateOptions{
		RingCapacityBytes: 8 * 1024 * 1024, // clamped to 4 MiB -> total 6 MiB
	}); err != nil {
		t.Fatalf("create big-1: %v", err)
	}
	if _, _, err := mgr.GetOrCreate("agent-2", caller, CreateOptions{
		Labels: map[string]string{"agentKind": "gemini"}, // 2 MiB -> total 8 MiB
	}); err != nil {
		t.Fatalf("create agent-2: %v", err)
	}
	if mgr.TotalRingBytes() != 8*1024*1024 {
		t.Fatalf("expected TotalRingBytes=8MiB, got %d", mgr.TotalRingBytes())
	}

	// Over-budget create MUST fail with clear error.
	if _, _, err := mgr.GetOrCreate("overflow-sess", caller, CreateOptions{}); err == nil || !strings.Contains(err.Error(), "budget exceeded") {
		t.Fatalf("expected budget exceeded error, got %v", err)
	}
	// expandRing over budget MUST fail too.
	if err := sAgent.expandRing(4 * 1024 * 1024); err == nil || !strings.Contains(err.Error(), "budget exceeded") {
		t.Fatalf("expected expandRing budget error, got %v", err)
	}

	// Freeing 2 MiB allows expanding sAgent to 4 MiB while preserving buffered bytes.
	sAgent.mu.Lock()
	sAgent.appendRingLocked([]byte("KEEP_ME_ON_EXPAND"))
	sAgent.mu.Unlock()
	mgr.TerminateSession("agent-2")
	if err := sAgent.expandRing(4 * 1024 * 1024); err != nil {
		t.Fatalf("expandRing after free: %v", err)
	}
	sAgent.mu.Lock()
	gotBuf, _ := sAgent.copyFromOffsetLocked(0)
	sAgent.mu.Unlock()
	if string(gotBuf) != "KEEP_ME_ON_EXPAND" || mgr.TotalRingBytes() != 8*1024*1024 {
		t.Fatalf("unexpected ring after expand: data=%q total=%d", string(gotBuf), mgr.TotalRingBytes())
	}
}
