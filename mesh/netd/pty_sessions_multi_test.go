package netd

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/quic-go/quic-go"
	"sshmon/mesh/proto"
)

// duplexPipeConn implements io.ReadWriteCloser purely over in-memory io.Pipe pairs
// (no loopback sockets required).
type duplexPipeConn struct {
	r         *io.PipeReader
	w         *io.PipeWriter
	closeOnce sync.Once
}

func newDuplexPipePair() (*duplexPipeConn, *duplexPipeConn) {
	c2sR, c2sW := io.Pipe()
	s2cR, s2cW := io.Pipe()
	client := &duplexPipeConn{r: s2cR, w: c2sW}
	server := &duplexPipeConn{r: c2sR, w: s2cW}
	return client, server
}

func (p *duplexPipeConn) Read(b []byte) (int, error)  { return p.r.Read(b) }
func (p *duplexPipeConn) Write(b []byte) (int, error) { return p.w.Write(b) }
func (p *duplexPipeConn) Close() error {
	p.closeOnce.Do(func() {
		_ = p.w.Close()
		_ = p.r.Close()
	})
	return nil
}

func mustGenTestPubKey(t *testing.T) ed25519.PublicKey {
	t.Helper()
	pub, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("GenerateKey: %v", err)
	}
	return pub
}

type ptyTestClient struct {
	conn *duplexPipeConn
	br   *bufio.Reader
	fw   *PTYFrameWriter
	resp proto.StreamOpenResponse
	done chan struct{}
}

func attachTestClient(
	t *testing.T,
	ctx context.Context,
	sess *managedPTYSession,
	caller ptyCallerIdentity,
	req proto.StreamOpenRequest,
	resumed bool,
) *ptyTestClient {
	t.Helper()
	cli, srv := newDuplexPipePair()
	done := make(chan struct{})
	go func() {
		defer close(done)
		sess.attachWithCaller(ctx, srv, caller, req, proto.LinkDirect, resumed)
	}()
	br := bufio.NewReader(cli)
	var resp proto.StreamOpenResponse
	if err := ReadJSONLine(br, maxControlHeaderBytes, &resp); err != nil {
		_ = cli.Close()
		<-done
		t.Fatalf("ReadJSONLine openResp: %v", err)
	}
	if !resp.OK {
		_ = cli.Close()
		<-done
		t.Fatalf("expected OK openResp, got %+v", resp)
	}
	return &ptyTestClient{
		conn: cli,
		br:   br,
		fw:   NewPTYFrameWriter(cli),
		resp: resp,
		done: done,
	}
}

func (c *ptyTestClient) readControlMatching(t *testing.T, timeout time.Duration, pred func(proto.PTYControlPayload) bool) proto.PTYControlPayload {
	t.Helper()
	type res struct {
		ctrl proto.PTYControlPayload
		err  error
	}
	ch := make(chan res, 1)
	go func() {
		for {
			ft, payload, err := ReadPTYFrame(c.br)
			if err != nil {
				ch <- res{err: err}
				return
			}
			if ft != proto.PTYFrameControl {
				continue
			}
			var ctrl proto.PTYControlPayload
			if json.Unmarshal(payload, &ctrl) == nil && pred(ctrl) {
				ch <- res{ctrl: ctrl}
				return
			}
		}
	}()
	select {
	case r := <-ch:
		if r.err != nil {
			t.Fatalf("readControlMatching failed: %v", r.err)
		}
		return r.ctrl
	case <-time.After(timeout):
		t.Fatalf("timed out waiting for matching PTYFrameControl after %v", timeout)
		return proto.PTYControlPayload{}
	}
}

func (c *ptyTestClient) readDataContaining(t *testing.T, substr string, timeout time.Duration) string {
	t.Helper()
	type res struct {
		data string
		err  error
	}
	ch := make(chan res, 1)
	go func() {
		var buf bytes.Buffer
		for {
			ft, payload, err := ReadPTYFrame(c.br)
			if err != nil {
				ch <- res{data: buf.String(), err: err}
				return
			}
			if ft == proto.PTYFrameData {
				buf.Write(payload)
				if strings.Contains(buf.String(), substr) {
					ch <- res{data: buf.String()}
					return
				}
			}
		}
	}()
	select {
	case r := <-ch:
		if r.err != nil {
			t.Fatalf("readDataContaining(%q) failed: %v (got=%q)", substr, r.err, r.data)
		}
		return r.data
	case <-time.After(timeout):
		t.Fatalf("timed out waiting for data containing %q", substr)
		return ""
	}
}

func newStubPTYManager(ringCap int) (*ptySessionManager, *sync.Mutex, *[]*fakePTYHandle, *[]ptyLaunchSpec) {
	mgr := newPTYSessionManager()
	if ringCap > 0 {
		mgr.ringCap = ringCap
	}
	var mu sync.Mutex
	var handles []*fakePTYHandle
	var specs []ptyLaunchSpec
	mgr.startFn = func(_, _ uint16, spec ptyLaunchSpec) (ptyHandle, error) {
		f := newFakePTYHandle()
		mu.Lock()
		handles = append(handles, f)
		specs = append(specs, spec)
		mu.Unlock()
		return f, nil
	}
	return mgr, &mu, &handles, &specs
}

func waitForCondition(t *testing.T, timeout time.Duration, desc string, fn func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if fn() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for condition: %s", desc)
}

func TestMultiAttachSameAccountConcurrentAndLiveFanout(t *testing.T) {
	mgr, mu, handles, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()

	macPub := mustGenTestPubKey(t)
	iphonePub := mustGenTestPubKey(t)

	macCaller := ptyCallerIdentity{
		pub:              macPub,
		userID:           "user-alice",
		nodeID:           "node-mac",
		clientInstanceID: "inst-mac-1",
		deviceName:       "MacBook Pro",
	}
	iphoneCaller := ptyCallerIdentity{
		pub:              iphonePub,
		userID:           "user-alice",
		nodeID:           "node-iphone",
		clientInstanceID: "inst-ios-1",
		deviceName:       "iPhone 16",
	}

	sess, resumed, err := mgr.getOrCreateWithOptions("sess-fanout", macCaller, ptyCreateOptions{
		cols: 180,
		rows: 50,
		spec: ptyLaunchSpec{Term: "xterm-256color"},
	})
	if err != nil || resumed {
		t.Fatalf("mac getOrCreate: err=%v resumed=%v", err, resumed)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	macCli := attachTestClient(t, ctx, sess, macCaller, proto.StreamOpenRequest{
		Kind:             proto.StreamPeerPTY,
		SessionID:        "sess-fanout",
		Cols:             180,
		Rows:             50,
		ClientInstanceID: "inst-mac-1",
		DeviceName:       "MacBook Pro",
	}, false)
	defer macCli.conn.Close()

	if macCli.resp.Role != proto.PTYRoleController || macCli.resp.WriteMode != proto.PTYWriteModeExclusive {
		t.Fatalf("unexpected mac openResp: %+v", macCli.resp)
	}

	// Second device (different Ed25519 key, same user-alice) attaches concurrently as observer.
	sess2, resumed2, err := mgr.getOrCreateWithOptions("sess-fanout", iphoneCaller, ptyCreateOptions{
		cols:       56,
		rows:       28,
		attachMode: proto.PTYAttachObserve,
	})
	if err != nil || !resumed2 || sess2 != sess {
		t.Fatalf("iphone same-account attach failed: err=%v resumed=%v same=%v", err, resumed2, sess2 == sess)
	}

	iphoneCli := attachTestClient(t, ctx, sess, iphoneCaller, proto.StreamOpenRequest{
		Kind:             proto.StreamPeerPTY,
		SessionID:        "sess-fanout",
		Cols:             56,
		Rows:             28,
		AttachMode:       proto.PTYAttachObserve,
		ClientInstanceID: "inst-ios-1",
		DeviceName:       "iPhone 16",
	}, true)
	defer iphoneCli.conn.Close()

	if iphoneCli.resp.Role != proto.PTYRoleObserver || iphoneCli.resp.ControllerDeviceName != "MacBook Pro" {
		t.Fatalf("unexpected iphone openResp: %+v", iphoneCli.resp)
	}

	// Both devices receive presence_update showing 2 attachments.
	macPres := macCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlPresenceUpdate && len(c.Attachments) == 2
	})
	if macPres.YourRole != proto.PTYRoleController || macPres.ControllerDeviceName != "MacBook Pro" {
		t.Fatalf("unexpected mac presence: %+v", macPres)
	}
	iosPres := iphoneCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlPresenceUpdate && len(c.Attachments) == 2
	})
	if iosPres.YourRole != proto.PTYRoleObserver || iosPres.ControllerDeviceName != "MacBook Pro" {
		t.Fatalf("unexpected iphone presence: %+v", iosPres)
	}

	// Live fanout from PTY reaches BOTH Mac and iPhone concurrently.
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()
	go func() {
		_, _ = fake.outW.Write([]byte("LIVE_FANOUT_BOTH_OK\r\n"))
	}()
	if got := macCli.readDataContaining(t, "LIVE_FANOUT_BOTH_OK", 2*time.Second); !strings.Contains(got, "LIVE_FANOUT_BOTH_OK") {
		t.Fatalf("mac missed fanout: %q", got)
	}
	if got := iphoneCli.readDataContaining(t, "LIVE_FANOUT_BOTH_OK", 2*time.Second); !strings.Contains(got, "LIVE_FANOUT_BOTH_OK") {
		t.Fatalf("iphone missed fanout: %q", got)
	}

	// Same-account controller write reaches PTY.
	if err := macCli.fw.WriteData([]byte("echo hi\n")); err != nil {
		t.Fatalf("mac WriteData: %v", err)
	}
	waitForCondition(t, 2*time.Second, "mac input written to PTY", func() bool {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		return fake.written.String() == "echo hi\n"
	})

	// Hot-migration: matching (node-mac, inst-mac-1) replaces ONLY old Mac leg, preserving controller role and iPhone.
	macCli2 := attachTestClient(t, ctx, sess, macCaller, proto.StreamOpenRequest{
		Kind:             proto.StreamPeerPTY,
		SessionID:        "sess-fanout",
		Cols:             180,
		Rows:             50,
		ResumeOffset:     uint64(len("LIVE_FANOUT_BOTH_OK\r\n")),
		ClientInstanceID: "inst-mac-1",
		DeviceName:       "MacBook Pro",
	}, true)
	defer macCli2.conn.Close()

	if macCli2.resp.Role != proto.PTYRoleController {
		t.Fatalf("expected hot-migrated Mac leg to inherit controller role, got %q", macCli2.resp.Role)
	}
	select {
	case <-macCli.done:
	case <-time.After(2 * time.Second):
		t.Fatal("expected replaced Mac leg to exit cleanly")
	}

	// A second Mac window with a distinct clientInstanceId must NOT displace macCli2.
	macWin2Caller := macCaller
	macWin2Caller.clientInstanceID = "inst-mac-2"
	macWin2 := attachTestClient(t, ctx, sess, macWin2Caller, proto.StreamOpenRequest{
		Kind:             proto.StreamPeerPTY,
		SessionID:        "sess-fanout",
		Cols:             140,
		Rows:             40,
		ClientInstanceID: "inst-mac-2",
		DeviceName:       "MacBook Pro Win2",
	}, true)
	defer macWin2.conn.Close()
	if macWin2.resp.Role != proto.PTYRoleObserver {
		t.Fatalf("expected second Mac window to join as observer, got %q", macWin2.resp.Role)
	}

	info, ok := sess.snapshotInfo()
	if !ok || info.AttachmentCount != 3 {
		t.Fatalf("expected 3 concurrent attachments (mac2, iphone, macWin2), got ok=%v count=%d", ok, info.AttachmentCount)
	}
}

func TestMultiAttachAuthorizationIsolation(t *testing.T) {
	mgr, _, _, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()

	alicePub1 := mustGenTestPubKey(t)
	alicePub2 := mustGenTestPubKey(t)
	bobPub := mustGenTestPubKey(t)
	guestPub1 := mustGenTestPubKey(t)
	guestPub2 := mustGenTestPubKey(t)

	alice1 := ptyCallerIdentity{pub: alicePub1, userID: "user-alice", nodeID: "n-a1"}
	alice2 := ptyCallerIdentity{pub: alicePub2, userID: "user-alice", nodeID: "n-a2"}
	bob := ptyCallerIdentity{pub: bobPub, userID: "user-bob", nodeID: "n-b1"}
	guestSpoofingAlice := ptyCallerIdentity{pub: bobPub, userID: "user-alice", grantID: "grant-x", isGuest: true}

	// 1. Same-account session
	if _, _, err := mgr.getOrCreateWithOptions("acct-sess", alice1, ptyCreateOptions{}); err != nil {
		t.Fatalf("create acct-sess: %v", err)
	}
	if _, resumed, err := mgr.getOrCreateWithOptions("acct-sess", alice2, ptyCreateOptions{}); err != nil || !resumed {
		t.Fatalf("expected same-account alice2 allowed, got resumed=%v err=%v", resumed, err)
	}
	if _, _, err := mgr.getOrCreateWithOptions("acct-sess", bob, ptyCreateOptions{}); err == nil {
		t.Fatal("expected different account bob rejected")
	}
	if _, _, err := mgr.getOrCreateWithOptions("acct-sess", guestSpoofingAlice, ptyCreateOptions{}); err == nil {
		t.Fatal("expected guest caller rejected from same-account session")
	}
	if _, _, err := mgr.getOrCreateWithOptions("acct-sess", alice1, ptyCreateOptions{attachMode: proto.PTYAttachCreate}); err == nil {
		t.Fatal("expected attachMode=create to fail for existing session")
	}
	if _, _, err := mgr.getOrCreateWithOptions("missing-sess", alice1, ptyCreateOptions{attachMode: proto.PTYAttachObserve}); err == nil {
		t.Fatal("expected attachMode=observe to fail for missing session")
	}
	if _, _, err := mgr.getOrCreateWithOptions("acct-sess", alice1, ptyCreateOptions{attachMode: "bogus"}); err == nil {
		t.Fatal("expected invalid attachMode rejected")
	}

	// 2. Legacy pubkey-only session (empty ownerUserID) falls back to constant-time ownerPub match.
	legacyOwner := ptyCallerIdentity{pub: alicePub1}
	legacyOther := ptyCallerIdentity{pub: alicePub2}
	if _, _, err := mgr.getOrCreateWithOptions("legacy-sess", legacyOwner, ptyCreateOptions{}); err != nil {
		t.Fatalf("create legacy-sess: %v", err)
	}
	if _, resumed, err := mgr.getOrCreateWithOptions("legacy-sess", legacyOwner, ptyCreateOptions{}); err != nil || !resumed {
		t.Fatalf("expected same pubkey allowed on legacy session, got resumed=%v err=%v", resumed, err)
	}
	if _, _, err := mgr.getOrCreateWithOptions("legacy-sess", legacyOther, ptyCreateOptions{}); err == nil {
		t.Fatal("expected different pubkey rejected on legacy pubkey-only session")
	}

	// 3. Cross-account GrantTicket session
	grantA1 := ptyCallerIdentity{pub: guestPub1, userID: "user-guest", grantID: "grant-1", shareID: "share-1", isGuest: true}
	grantA2 := ptyCallerIdentity{pub: guestPub2, userID: "user-guest", grantID: "grant-1", shareID: "share-1", isGuest: true}
	wrongGrant := ptyCallerIdentity{pub: guestPub1, userID: "user-guest", grantID: "grant-2", isGuest: true}
	wrongGrantee := ptyCallerIdentity{pub: guestPub2, userID: "user-other-guest", grantID: "grant-1", isGuest: true}
	if _, _, err := mgr.getOrCreateWithOptions("grant-sess", grantA1, ptyCreateOptions{}); err != nil {
		t.Fatalf("create grant-sess: %v", err)
	}
	if _, resumed, err := mgr.getOrCreateWithOptions("grant-sess", grantA2, ptyCreateOptions{}); err != nil || !resumed {
		t.Fatalf("expected same grantID+granteeUserID allowed, got resumed=%v err=%v", resumed, err)
	}
	if _, _, err := mgr.getOrCreateWithOptions("grant-sess", wrongGrant, ptyCreateOptions{}); err == nil {
		t.Fatal("expected wrong grantID rejected")
	}
	if _, _, err := mgr.getOrCreateWithOptions("grant-sess", wrongGrantee, ptyCreateOptions{}); err == nil {
		t.Fatal("expected wrong granteeUserID rejected")
	}
	if _, _, err := mgr.getOrCreateWithOptions("grant-sess", alice1, ptyCreateOptions{}); err == nil {
		t.Fatal("expected non-grant caller rejected from grant-scoped session")
	}

	// 4. GrantTicket session with empty granteeUserID falls back to grantID + ownerPub.
	grantNoUID1 := ptyCallerIdentity{pub: guestPub1, grantID: "grant-nouid", isGuest: true}
	grantNoUID2 := ptyCallerIdentity{pub: guestPub2, grantID: "grant-nouid", isGuest: true}
	if _, _, err := mgr.getOrCreateWithOptions("grant-nouid-sess", grantNoUID1, ptyCreateOptions{}); err != nil {
		t.Fatalf("create grant-nouid-sess: %v", err)
	}
	if _, _, err := mgr.getOrCreateWithOptions("grant-nouid-sess", grantNoUID2, ptyCreateOptions{}); err == nil {
		t.Fatal("expected different pubkey rejected when grant ownerUserID is empty")
	}

	// Revocation only kills matching grant session.
	if killed := mgr.RevokeByGrantOrShare("grant-1", ""); killed != 1 {
		t.Fatalf("expected 1 revoked grant session, got %d", killed)
	}
	if mgr.lookup("acct-sess") == nil {
		t.Fatal("expected same-account session to remain untouched after grant revoke")
	}
}

func TestMultiAttachObserverInputDeniedAndResizeIgnored(t *testing.T) {
	mgr, mu, handles, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()

	mac := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "u-1", nodeID: "mac", clientInstanceID: "m1", deviceName: "MacBook Pro"}
	ios := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "u-1", nodeID: "ios", clientInstanceID: "i1", deviceName: "iPhone 16"}

	sess, _, err := mgr.getOrCreateWithOptions("arb-sess", mac, ptyCreateOptions{cols: 180, rows: 50})
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	macCli := attachTestClient(t, ctx, sess, mac, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "arb-sess", Cols: 180, Rows: 50}, false)
	defer macCli.conn.Close()

	iosCli := attachTestClient(t, ctx, sess, ios, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "arb-sess", Cols: 56, Rows: 28, AttachMode: proto.PTYAttachObserve}, true)
	defer iosCli.conn.Close()

	// Drain initial presence updates.
	_ = macCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool { return c.Action == proto.PTYControlPresenceUpdate })
	_ = iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool { return c.Action == proto.PTYControlPresenceUpdate })

	// Observer input is dropped and triggers control_denied naming current controller device.
	if err := iosCli.fw.WriteData([]byte("rm -rf /\n")); err != nil {
		t.Fatalf("ios WriteData: %v", err)
	}
	denied := iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlDenied
	})
	if denied.ControllerDeviceName != "MacBook Pro" || denied.YourRole != proto.PTYRoleObserver {
		t.Fatalf("unexpected control_denied payload: %+v", denied)
	}

	// Observer resize MUST be ignored so Mac stays 180x50.
	if err := iosCli.fw.WriteResize(48, 20); err != nil {
		t.Fatalf("ios WriteResize: %v", err)
	}
	// Ping roundtrip on observer confirms the preceding resize frame was already processed.
	if err := iosCli.fw.WritePing(); err != nil {
		t.Fatalf("ios WritePing: %v", err)
	}
	for {
		ft, _, err := ReadPTYFrame(iosCli.br)
		if err != nil {
			t.Fatalf("ios wait pong: %v", err)
		}
		if ft == proto.PTYFramePong {
			break
		}
	}

	fake.mu.Lock()
	writtenSnap := fake.written.String()
	resizes := append([][2]uint16(nil), fake.resizeCalls...)
	refreshes := append([][2]uint16(nil), fake.refreshCalls...)
	fake.mu.Unlock()
	if writtenSnap != "" {
		t.Fatalf("expected observer input dropped, got written=%q", writtenSnap)
	}
	if len(resizes) != 1 || resizes[0] != [2]uint16{180, 50} || len(refreshes) != 0 {
		t.Fatalf("expected PTY to remain 180x50 with no observer resize, got resizes=%+v refreshes=%+v", resizes, refreshes)
	}

	// Observer cannot change writeMode.
	if err := iosCli.fw.WriteControl(proto.PTYControlPayload{Action: proto.PTYControlSetWriteMode, WriteMode: proto.PTYWriteModeShared}); err != nil {
		t.Fatalf("ios set_write_mode: %v", err)
	}
	_ = iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlDenied
	})

	// Controller switches to shared writeMode -> observer input & resize are now allowed.
	if err := macCli.fw.WriteControl(proto.PTYControlPayload{Action: proto.PTYControlSetWriteMode, WriteMode: proto.PTYWriteModeShared}); err != nil {
		t.Fatalf("mac set_write_mode: %v", err)
	}
	_ = iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlPresenceUpdate && c.WriteMode == proto.PTYWriteModeShared
	})
	if err := iosCli.fw.WriteData([]byte("shared_ok")); err != nil {
		t.Fatalf("ios shared WriteData: %v", err)
	}
	if err := iosCli.fw.WriteResize(120, 32); err != nil {
		t.Fatalf("ios shared WriteResize: %v", err)
	}
	waitForCondition(t, 2*time.Second, "shared observer write & resize", func() bool {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		return fake.written.String() == "shared_ok" && len(fake.resizeCalls) == 2 && fake.resizeCalls[1] == [2]uint16{120, 32}
	})
}

func TestMultiAttachClaimControlHandoffAndResizeAdoption(t *testing.T) {
	mgr, mu, handles, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()

	mac := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "u-1", nodeID: "mac", clientInstanceID: "m1", deviceName: "MacBook Pro"}
	ios := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "u-1", nodeID: "ios", clientInstanceID: "i1", deviceName: "iPhone 16"}
	ipad := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "u-1", nodeID: "ipad", clientInstanceID: "p1", deviceName: "iPad Pro"}

	sess, _, err := mgr.getOrCreateWithOptions("claim-sess", mac, ptyCreateOptions{cols: 180, rows: 50})
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	macCli := attachTestClient(t, ctx, sess, mac, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "claim-sess", Cols: 180, Rows: 50}, false)
	defer macCli.conn.Close()

	iosCli := attachTestClient(t, ctx, sess, ios, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "claim-sess", Cols: 56, Rows: 28, AttachMode: proto.PTYAttachObserve}, true)
	defer iosCli.conn.Close()

	_ = macCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool { return c.Action == proto.PTYControlPresenceUpdate })
	_ = iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool { return c.Action == proto.PTYControlPresenceUpdate })

	// iPhone updates its local viewport size while observing (must not resize PTY yet).
	if err := iosCli.fw.WriteResize(64, 30); err != nil {
		t.Fatalf("ios WriteResize: %v", err)
	}
	// iPhone claims control -> broadcasts presence_update to both peers and adopts 64x30.
	if err := iosCli.fw.WriteControl(proto.PTYControlPayload{Action: proto.PTYControlClaimControl}); err != nil {
		t.Fatalf("ios claim_control: %v", err)
	}

	macUpdate := macCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlPresenceUpdate && c.ControllerDeviceName == "iPhone 16"
	})
	if macUpdate.YourRole != proto.PTYRoleObserver || macUpdate.Cols != 64 || macUpdate.Rows != 30 {
		t.Fatalf("unexpected mac presence after handoff: %+v", macUpdate)
	}
	iosUpdate := iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlPresenceUpdate && c.ControllerDeviceName == "iPhone 16"
	})
	if iosUpdate.YourRole != proto.PTYRoleController {
		t.Fatalf("unexpected ios presence after handoff: %+v", iosUpdate)
	}

	waitForCondition(t, 2*time.Second, "PTY adopted iPhone 64x30", func() bool {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		return len(fake.resizeCalls) >= 2 && fake.resizeCalls[len(fake.resizeCalls)-1] == [2]uint16{64, 30}
	})

	// Demoted Mac input is now rejected with control_denied naming iPhone 16.
	if err := macCli.fw.WriteData([]byte("blocked")); err != nil {
		t.Fatalf("mac WriteData: %v", err)
	}
	denied := macCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlDenied
	})
	if denied.ControllerDeviceName != "iPhone 16" {
		t.Fatalf("expected controllerDeviceName='iPhone 16', got %+v", denied)
	}

	// New controller iPhone writes cleanly.
	if err := iosCli.fw.WriteData([]byte("ios_cmd")); err != nil {
		t.Fatalf("ios WriteData: %v", err)
	}
	waitForCondition(t, 2*time.Second, "ios input received", func() bool {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		return fake.written.String() == "ios_cmd"
	})

	// release_control clears controllerID without auto-promoting Mac.
	if err := iosCli.fw.WriteControl(proto.PTYControlPayload{Action: proto.PTYControlReleaseControl}); err != nil {
		t.Fatalf("ios release_control: %v", err)
	}
	released := macCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlPresenceUpdate && c.ControllerID == 0
	})
	if released.YourRole != proto.PTYRoleObserver {
		t.Fatalf("expected Mac to stay observer on release_control, got %+v", released)
	}

	// AttachMode=takeover grabs control immediately.
	ipadCli := attachTestClient(t, ctx, sess, ipad, proto.StreamOpenRequest{
		Kind:       proto.StreamPeerPTY,
		SessionID:  "claim-sess",
		Cols:       110,
		Rows:       38,
		AttachMode: proto.PTYAttachTakeover,
	}, true)
	defer ipadCli.conn.Close()
	if ipadCli.resp.Role != proto.PTYRoleController {
		t.Fatalf("expected takeover role=controller, got %q", ipadCli.resp.Role)
	}
	_ = macCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlPresenceUpdate && c.ControllerDeviceName == "iPad Pro"
	})
}

func TestMultiAttachStalledObserverDecoupledAndOverflowRecovery(t *testing.T) {
	// Deliberately tiny 96-byte ring so a multi-byte UTF-8 burst overflows mid-rune.
	mgr, mu, handles, _ := newStubPTYManager(96)
	defer mgr.CloseAll()

	mac := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "u-1", nodeID: "mac", clientInstanceID: "m1", deviceName: "Mac"}
	ios := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "u-1", nodeID: "ios", clientInstanceID: "i1", deviceName: "SlowPhone"}

	sess, _, err := mgr.getOrCreateWithOptions("stall-sess", mac, ptyCreateOptions{cols: 120, rows: 40})
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	macCli := attachTestClient(t, ctx, sess, mac, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "stall-sess", Cols: 120, Rows: 40}, false)
	defer macCli.conn.Close()

	// iPhone reads openResp ONLY and then completely stops calling Read (stalled observer).
	iosCli := attachTestClient(t, ctx, sess, ios, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "stall-sess", Cols: 56, Rows: 28, AttachMode: proto.PTYAttachObserve}, true)
	defer iosCli.conn.Close()

	// Produce "INIT" (4B) + 80 * "你" (240B) + "Z" (1B) = 245B (> 96B ring).
	// rawBase = 245 - 96 = 149, which lands inside a 3-byte UTF-8 rune ("你" starts at 4,7,...,148,151).
	burst := "INIT" + strings.Repeat("你", 80) + "Z"
	writeErrCh := make(chan error, 1)
	go func() {
		// Write in small chunks while Mac actively drains and iPhone stays completely blocked.
		for off := 0; off < len(burst); off += 32 {
			end := min(off+32, len(burst))
			if _, werr := fake.outW.Write([]byte(burst[off:end])); werr != nil {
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
			ft, payload, rerr := ReadPTYFrame(macCli.br)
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
	fake.finish(0)

	// Drain Mac's exit frame.
	macExited := false
	for !macExited {
		ft, payload, rerr := ReadPTYFrame(macCli.br)
		if rerr != nil {
			t.Fatalf("mac wait exit: %v", rerr)
		}
		if ft == proto.PTYFrameExit {
			var ep PTYExitPayload
			_ = json.Unmarshal(payload, &ep)
			if ep.ExitCode != 0 {
				t.Fatalf("expected mac exitCode=0, got %d", ep.ExitCode)
			}
			macExited = true
		}
	}

	// Now stalled iPhone wakes up and drains: must receive overflow_reset with aligned BaseOffset,
	// PTYOverflowRecoverySequence, valid UTF-8 aligned data ending in "Z", and PTYFrameExit(0)!
	var sawOverflow bool
	var overflowCtrl proto.PTYControlPayload
	var sawRecovery bool
	var postRecovery bytes.Buffer
	var iosExited bool
	for !iosExited {
		ft, payload, rerr := ReadPTYFrame(iosCli.br)
		if rerr != nil {
			t.Fatalf("ios read after stall: %v (sawOverflow=%v sawRecovery=%v post=%q)", rerr, sawOverflow, sawRecovery, postRecovery.String())
		}
		switch ft {
		case proto.PTYFrameControl:
			var ctrl proto.PTYControlPayload
			if json.Unmarshal(payload, &ctrl) == nil && ctrl.Action == proto.PTYControlOverflowReset {
				sawOverflow = true
				overflowCtrl = ctrl
			}
		case proto.PTYFrameData:
			if sawOverflow && !sawRecovery {
				if string(payload) != PTYOverflowRecoverySequence {
					t.Fatalf("expected PTYOverflowRecoverySequence immediately after overflow_reset, got %q", string(payload))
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
	if overflowCtrl.RecoveryBytes != len(PTYOverflowRecoverySequence) {
		t.Fatalf("expected RecoveryBytes=%d, got %d", len(PTYOverflowRecoverySequence), overflowCtrl.RecoveryBytes)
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

	waitForCondition(t, 2*time.Second, "exited session removed after all attachments exit", func() bool {
		return mgr.ActiveCount() == 0
	})
}

func TestPTYFrameDetachVsCloseAndLastAttachmentTimer(t *testing.T) {
	mgr, mu, handles, _ := newStubPTYManager(4096)
	mgr.SetDetachedTTLForTest(120 * time.Millisecond)
	defer mgr.CloseAll()

	mac := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "u-1", nodeID: "mac", clientInstanceID: "m1", deviceName: "Mac"}
	ios := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "u-1", nodeID: "ios", clientInstanceID: "i1", deviceName: "iPhone"}

	sess, _, err := mgr.getOrCreateWithOptions("detach-sess", mac, ptyCreateOptions{cols: 160, rows: 45})
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	macCli := attachTestClient(t, ctx, sess, mac, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "detach-sess", Cols: 160, Rows: 45}, false)
	iosCli := attachTestClient(t, ctx, sess, ios, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "detach-sess", Cols: 56, Rows: 28, AttachMode: proto.PTYAttachObserve}, true)
	defer iosCli.conn.Close()

	_ = iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool { return c.Action == proto.PTYControlPresenceUpdate })

	// 1. Controller sends explicit PTYFrameDetach(9): disconnects ONLY Mac, keeps session alive,
	//    does NOT auto-promote observer, and does NOT start detachTimer while iPhone remains attached.
	if err := macCli.fw.WriteDetach(); err != nil {
		t.Fatalf("mac WriteDetach: %v", err)
	}
	select {
	case <-macCli.done:
	case <-time.After(2 * time.Second):
		t.Fatal("mac attachment did not exit after PTYFrameDetach")
	}
	_ = macCli.conn.Close()

	pres := iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlPresenceUpdate && c.ControllerID == 0 && len(c.Attachments) == 1
	})
	if pres.YourRole != proto.PTYRoleObserver {
		t.Fatalf("expected observer NOT to auto-promote when controller detaches, got %q", pres.YourRole)
	}

	time.Sleep(220 * time.Millisecond) // > 120ms detachedTTL
	if mgr.ActiveCount() != 1 {
		t.Fatalf("detachTimer fired while observer was still attached! active=%d", mgr.ActiveCount())
	}
	fake.mu.Lock()
	resizeCount := len(fake.resizeCalls)
	fake.mu.Unlock()
	if resizeCount != 1 {
		t.Fatalf("expected no surprise resize after controller detach, got %+v", fake.resizeCalls)
	}

	// 2. Observer PTYFrameClose(4) MUST be denied!
	if err := iosCli.fw.WriteClose(); err != nil {
		t.Fatalf("ios WriteClose: %v", err)
	}
	_ = iosCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlDenied
	})
	if mgr.ActiveCount() != 1 {
		t.Fatalf("observer PTYFrameClose terminated session! active=%d", mgr.ActiveCount())
	}

	// 3. Last attachment detaches -> detachTimer now fires and reaps session.
	if err := iosCli.fw.WriteDetach(); err != nil {
		t.Fatalf("ios WriteDetach: %v", err)
	}
	select {
	case <-iosCli.done:
	case <-time.After(2 * time.Second):
		t.Fatal("ios attachment did not exit after PTYFrameDetach")
	}
	waitForCondition(t, 2*time.Second, "session reaped after last attachment detached", func() bool {
		return mgr.ActiveCount() == 0
	})

	// 4. Reattach cancels detachTimer, and controller PTYFrameClose(4) closes cleanly immediately.
	sess2, _, err := mgr.getOrCreateWithOptions("close-sess", mac, ptyCreateOptions{cols: 100, rows: 30})
	if err != nil {
		t.Fatalf("create close-sess: %v", err)
	}
	c1 := attachTestClient(t, ctx, sess2, mac, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "close-sess", Cols: 100, Rows: 30}, false)
	_ = c1.fw.WriteDetach()
	<-c1.done
	_ = c1.conn.Close()

	time.Sleep(40 * time.Millisecond) // before 120ms TTL expires
	c2 := attachTestClient(t, ctx, sess2, mac, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "close-sess", Cols: 100, Rows: 30}, true)
	defer c2.conn.Close()
	obs2 := attachTestClient(t, ctx, sess2, ios, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "close-sess", Cols: 56, Rows: 28, AttachMode: proto.PTYAttachObserve}, true)
	defer obs2.conn.Close()

	time.Sleep(180 * time.Millisecond)
	if mgr.ActiveCount() != 1 {
		t.Fatalf("expected detachTimer cancelled on reattach, active=%d", mgr.ActiveCount())
	}

	if err := c2.fw.WriteClose(); err != nil {
		t.Fatalf("controller WriteClose: %v", err)
	}
	waitForCondition(t, 2*time.Second, "controller PTYFrameClose removes session", func() bool {
		return mgr.ActiveCount() == 0
	})
	select {
	case <-obs2.done:
	case <-time.After(2 * time.Second):
		t.Fatal("expected observer stream to close when controller terminated session")
	}
}

func TestRingBudgetDefaultsClampingAndGlobalCap(t *testing.T) {
	defaultMgr := newPTYSessionManager()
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

	caller := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "u-budget"}

	sAgent, _, err := mgr.getOrCreateWithOptions("agent-1", caller, ptyCreateOptions{
		labels: map[string]string{"agentKind": "codex"},
	})
	if err != nil {
		t.Fatalf("create agent-1: %v", err)
	}
	if info, _ := sAgent.snapshotInfo(); info.RingCapacityBytes != 2*1024*1024 {
		t.Fatalf("expected 2MiB agent ring, got %d", info.RingCapacityBytes)
	}

	if _, _, err := mgr.getOrCreateWithOptions("big-1", caller, ptyCreateOptions{
		ringCapacityBytes: 8 * 1024 * 1024, // clamped to 4 MiB -> total 6 MiB
	}); err != nil {
		t.Fatalf("create big-1: %v", err)
	}
	if _, _, err := mgr.getOrCreateWithOptions("agent-2", caller, ptyCreateOptions{
		labels: map[string]string{"agentKind": "gemini"}, // 2 MiB -> total 8 MiB
	}); err != nil {
		t.Fatalf("create agent-2: %v", err)
	}
	if mgr.TotalRingBytes() != 8*1024*1024 {
		t.Fatalf("expected TotalRingBytes=8MiB, got %d", mgr.TotalRingBytes())
	}

	// Over-budget create MUST fail with clear error.
	if _, _, err := mgr.getOrCreateWithOptions("overflow-sess", caller, ptyCreateOptions{}); err == nil || !strings.Contains(err.Error(), "budget exceeded") {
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

func TestEnvSanitizationAndPTYCtrlTenantIsolation(t *testing.T) {
	// 1. Forbidden & malformed env keys rejected.
	badKeys := []string{
		"DYLD_INSERT_LIBRARIES",
		"DYLD_LIBRARY_PATH",
		"dyld_framework_path",
		"LD_PRELOAD",
		"LD_LIBRARY_PATH",
		"ld_audit",
		"BASH_ENV",
		"ENV",
		"IFS",
		"BASH_FUNC_evil",
		"PATH",
		"NODE_OPTIONS",
		"PYTHONPATH",
		"GIT_SSH_COMMAND",
		"COMSPEC",
		"BAD=KEY",
		"BAD\x00KEY",
		"123DIGIT",
		"",
		"HAS SPACE",
	}
	for _, k := range badKeys {
		if _, err := sanitizePTYEnvOverrides(map[string]string{k: "/tmp/evil.so"}); err == nil {
			t.Fatalf("expected env key %q to be rejected", k)
		}
	}
	if _, err := sanitizePTYEnvOverrides(map[string]string{"SAFE_KEY": "abc\x00def"}); err == nil {
		t.Fatal("expected NUL byte in env value to be rejected")
	}

	// 2. Safe overrides sorted deterministically + N10 proxy preservation + UTF-8 locale setup.
	overrides, err := sanitizePTYEnvOverrides(map[string]string{
		"Z_VAR":             "last",
		"AIRTTY_SESSION_ID": "mpty-123",
		"LANG":              "C", // must NOT downgrade inherited UTF-8 LANG
		"LC_ALL":            "C", // must NOT downgrade UTF-8 locale
	})
	if err != nil {
		t.Fatalf("unexpected error on safe overrides: %v", err)
	}
	if len(overrides) != 4 || overrides[0].key != "AIRTTY_SESSION_ID" || overrides[3].key != "Z_VAR" {
		t.Fatalf("expected sorted overrides, got %+v", overrides)
	}

	baseEnv := []string{
		"HOME=/Users/alice",
		"LANG=en_US.UTF-8",
		"LC_ALL=C",
		"HTTP_PROXY=http://127.0.0.1:7890",
		"HTTPS_PROXY=http://127.0.0.1:7890",
		"NO_PROXY=localhost,127.0.0.1",
		"http_proxy=http://127.0.0.1:7890",
		"TERM=dumb",
	}
	merged := mergeUnixPTYEnv(baseEnv, "xterm-256color", overrides, func() string { return "C.UTF-8" })
	envMap := make(map[string]string, len(merged))
	for _, kv := range merged {
		k, v, ok := strings.Cut(kv, "=")
		if ok {
			envMap[k] = v
		}
	}
	if envMap["HTTP_PROXY"] != "http://127.0.0.1:7890" || envMap["HTTPS_PROXY"] != "http://127.0.0.1:7890" ||
		envMap["NO_PROXY"] != "localhost,127.0.0.1" || envMap["http_proxy"] != "http://127.0.0.1:7890" {
		t.Fatalf("N10 violated: inherited proxy env altered: %+v", envMap)
	}
	if envMap["LANG"] != "en_US.UTF-8" {
		t.Fatalf("expected inherited UTF-8 LANG preserved, got %q", envMap["LANG"])
	}
	if _, hasLCAll := envMap["LC_ALL"]; hasLCAll {
		t.Fatalf("expected non-UTF8 LC_ALL=C stripped, got %q", envMap["LC_ALL"])
	}
	if envMap["TERM"] != "xterm-256color" || envMap["COLORTERM"] != "truecolor" || envMap["AIRTTY_SESSION_ID"] != "mpty-123" {
		t.Fatalf("unexpected merged core env: %+v", envMap)
	}

	// Fallback UTF-8 locale applies when inherited LANG is non-UTF-8.
	mergedFallback := mergeUnixPTYEnv([]string{"LANG=C"}, "xterm-256color", nil, func() string { return "C.UTF-8" })
	if !strings.Contains(strings.Join(mergedFallback, "\n"), "LANG=C.UTF-8") {
		t.Fatalf("expected fallback UTF-8 LANG, got %v", mergedFallback)
	}

	// Explicit proxy override in spec is honored when requested.
	proxyOverrides, err := sanitizePTYEnvOverrides(map[string]string{"HTTP_PROXY": "http://10.0.0.2:8080"})
	if err != nil {
		t.Fatalf("explicit HTTP_PROXY override: %v", err)
	}
	mergedProxy := mergeUnixPTYEnv(baseEnv, "xterm-256color", proxyOverrides, nil)
	foundProxy := ""
	for _, kv := range mergedProxy {
		if strings.HasPrefix(kv, "HTTP_PROXY=") {
			foundProxy = kv
		}
	}
	if foundProxy != "HTTP_PROXY=http://10.0.0.2:8080" {
		t.Fatalf("expected explicit HTTP_PROXY override, got %q", foundProxy)
	}

	// 3. Cwd and Command validation.
	validDir := t.TempDir()
	wantDir, err := filepath.EvalSymlinks(validDir)
	if err != nil {
		t.Fatalf("EvalSymlinks: %v", err)
	}
	regFile := filepath.Join(validDir, "file.txt")
	if err := os.WriteFile(regFile, []byte("x"), 0o600); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	if got, err := validatePTYCwd(validDir); err != nil || got != wantDir {
		t.Fatalf("valid cwd rejected: got=%q want=%q err=%v", got, wantDir, err)
	}
	if _, err := validatePTYCwd("relative/dir"); err == nil {
		t.Fatal("expected relative cwd rejected")
	}
	if _, err := validatePTYCwd(filepath.Join(validDir, "does-not-exist")); err == nil {
		t.Fatal("expected missing cwd rejected")
	}
	if _, err := validatePTYCwd(regFile); err == nil {
		t.Fatal("expected file-as-cwd rejected")
	}
	if _, _, err := validatePTYCommand("", []string{"-c", "id"}); err == nil {
		t.Fatal("expected args without command rejected")
	}
	if _, _, err := validatePTYCommand("/bin/sh\necho hi", nil); err == nil {
		t.Fatal("expected newline in command rejected")
	}
	if _, _, err := validatePTYCommand("/bin/sh\recho hi", nil); err == nil {
		t.Fatal("expected carriage return in command rejected")
	}

	// 4. PEER_PTY_CTRL tenant isolation & CRUD.
	mgr, specMu, _, specs := newStubPTYManager(defaultPTYRingCapacity)
	defer mgr.CloseAll()

	alice1 := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "user-alice", nodeID: "n-a1", deviceName: "Alice Mac"}
	alice2 := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "user-alice", nodeID: "n-a2", deviceName: "Alice iPhone"}
	bob := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "user-bob", nodeID: "n-b1", deviceName: "Bob Mac"}
	guest1a := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "user-g1", nodeID: "n-g1a", grantID: "grant-1", isGuest: true}
	guest1b := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "user-g1", nodeID: "n-g1b", grantID: "grant-1", isGuest: true}
	guest2 := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "user-g2", nodeID: "n-g2", grantID: "grant-2", isGuest: true}

	// Forbidden env rejected by create_session.
	badResp := mgr.handleCtrlRequest(alice1, proto.PTYCtrlRequest{
		Action:    proto.PTYCtrlCreateSession,
		SessionID: "bad-env",
		Env:       map[string]string{"DYLD_INSERT_LIBRARIES": "/tmp/x.dylib"},
	})
	if badResp.OK || !strings.Contains(badResp.Error, "forbidden") {
		t.Fatalf("expected forbidden env rejection, got %+v", badResp)
	}

	// Alice device 1 creates agent session with custom cwd/command/args/env.
	crAlice := mgr.handleCtrlRequest(alice1, proto.PTYCtrlRequest{
		Action:    proto.PTYCtrlCreateSession,
		SessionID: "alice-agent",
		Cols:      160,
		Rows:      48,
		Cwd:       validDir,
		Command:   "/bin/sh",
		Args:      []string{"-c", "echo ok"},
		Env:       map[string]string{"AIRTTY_SESSION_ID": "alice-agent"},
		Labels:    map[string]string{"agentKind": "claude", "workspaceId": "ws-1"},
	})
	if !crAlice.OK || crAlice.Session == nil || crAlice.Session.RingCapacityBytes != 2*1024*1024 || crAlice.Session.Cwd != wantDir {
		t.Fatalf("unexpected alice create_session resp: %+v", crAlice)
	}
	specMu.Lock()
	if len(*specs) != 1 || (*specs)[0].Command != "/bin/sh" || (*specs)[0].Cwd != wantDir {
		specMu.Unlock()
		t.Fatalf("unexpected recorded launch spec: %+v", *specs)
	}
	specMu.Unlock()

	// Guest 1 creates grant-scoped session.
	crGuest := mgr.handleCtrlRequest(guest1a, proto.PTYCtrlRequest{
		Action:    proto.PTYCtrlCreateSession,
		SessionID: "guest-shell",
	})
	if !crGuest.OK || crGuest.Session == nil || crGuest.Session.ShareScope != proto.PTYShareScopeGrant {
		t.Fatalf("unexpected guest create_session resp: %+v", crGuest)
	}

	// Tenant isolation on list_sessions:
	aliceList := mgr.handleCtrlRequest(alice2, proto.PTYCtrlRequest{Action: proto.PTYCtrlListSessions})
	if !aliceList.OK || len(aliceList.Sessions) != 1 || aliceList.Sessions[0].SessionID != "alice-agent" {
		t.Fatalf("alice2 list_sessions leak/mismatch: %+v", aliceList)
	}
	bobList := mgr.handleCtrlRequest(bob, proto.PTYCtrlRequest{Action: proto.PTYCtrlListSessions})
	if !bobList.OK || len(bobList.Sessions) != 0 {
		t.Fatalf("bob must see 0 sessions, got %+v", bobList)
	}
	guest1List := mgr.handleCtrlRequest(guest1b, proto.PTYCtrlRequest{Action: proto.PTYCtrlListSessions})
	if !guest1List.OK || len(guest1List.Sessions) != 1 || guest1List.Sessions[0].SessionID != "guest-shell" {
		t.Fatalf("guest1b list_sessions mismatch: %+v", guest1List)
	}
	guest2List := mgr.handleCtrlRequest(guest2, proto.PTYCtrlRequest{Action: proto.PTYCtrlListSessions})
	if !guest2List.OK || len(guest2List.Sessions) != 0 {
		t.Fatalf("guest2 must see 0 sessions, got %+v", guest2List)
	}

	// Cross-tenant inspect/terminate rejected.
	if r := mgr.handleCtrlRequest(bob, proto.PTYCtrlRequest{Action: proto.PTYCtrlInspectSession, SessionID: "alice-agent"}); r.OK {
		t.Fatal("bob inspected alice session")
	}
	if r := mgr.handleCtrlRequest(bob, proto.PTYCtrlRequest{Action: proto.PTYCtrlTerminateSession, SessionID: "alice-agent"}); r.OK {
		t.Fatal("bob terminated alice session")
	}
	if r := mgr.handleCtrlRequest(guest2, proto.PTYCtrlRequest{Action: proto.PTYCtrlTerminateSession, SessionID: "guest-shell"}); r.OK {
		t.Fatal("guest2 terminated guest1 session")
	}

	// Same-grant second device cannot terminate while guest1a actively holds controller.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	gSess := mgr.lookup("guest-shell")
	gCli := attachTestClient(t, ctx, gSess, guest1a, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "guest-shell"}, true)
	if r := mgr.handleCtrlRequest(guest1b, proto.PTYCtrlRequest{Action: proto.PTYCtrlTerminateSession, SessionID: "guest-shell"}); r.OK {
		t.Fatal("expected non-controller guest device denied terminate while controller active")
	}
	_ = gCli.fw.WriteDetach()
	<-gCli.done
	_ = gCli.conn.Close()
	if r := mgr.handleCtrlRequest(guest1b, proto.PTYCtrlRequest{Action: proto.PTYCtrlTerminateSession, SessionID: "guest-shell"}); !r.OK {
		t.Fatalf("expected same-grant terminate after controller detach, got %+v", r)
	}

	// Same-account owner device 2 can inspect and terminate alice-agent.
	if r := mgr.handleCtrlRequest(alice2, proto.PTYCtrlRequest{Action: proto.PTYCtrlInspectSession, SessionID: "alice-agent"}); !r.OK || r.Session.SessionID != "alice-agent" {
		t.Fatalf("alice2 inspect failed: %+v", r)
	}
	if r := mgr.handleCtrlRequest(alice2, proto.PTYCtrlRequest{Action: proto.PTYCtrlTerminateSession, SessionID: "alice-agent"}); !r.OK {
		t.Fatalf("alice2 terminate failed: %+v", r)
	}
	if mgr.ActiveCount() != 0 {
		t.Fatalf("expected 0 active sessions after terminate, got %d", mgr.ActiveCount())
	}
}

func TestPTYCtrlPolicyGateAndWireRoundtrip(t *testing.T) {
	// Self-policy and SandboxInProcess enforcement for StreamPeerPTYCtrl.
	if err := checkSelfPolicyForStream(proto.NodeSelfPolicy{AllowHostPTY: false}, proto.StreamPeerPTYCtrl); err == nil {
		t.Fatal("expected StreamPeerPTYCtrl blocked when AllowHostPTY=false")
	}
	if err := checkSelfPolicyForStream(proto.NodeSelfPolicy{AllowHostPTY: true}, proto.StreamPeerPTYCtrl); err != nil {
		t.Fatalf("expected StreamPeerPTYCtrl allowed when AllowHostPTY=true, got %v", err)
	}

	dSandbox := &Daemon{cfg: Config{SandboxInProcess: true}}
	if err := dSandbox.checkSelfPolicyForStream(proto.NodeSelfPolicy{AllowHostPTY: true}, proto.StreamPeerPTYCtrl); err == nil {
		t.Fatal("expected StreamPeerPTYCtrl blocked in SandboxInProcess mode")
	}

	// Wire-level serveInboundPTYCtrl over in-memory net.Pipe (zero loopback sockets).
	d, err := NewDaemon(Config{StateDir: filepath.Join(t.TempDir(), "state"), UDPPort: 0})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	defer d.Close()
	owner := proto.UserInfo{ID: "u-wire", Username: "alice", Role: proto.RoleUser}
	d.SetOwnerUserForTest(owner)
	if err := d.SetSelfPolicyLocal(proto.NodeSelfPolicy{AllowHostPTY: true, SubnetPolicy: proto.SubnetPolicy{Mode: proto.SubnetNone}}); err != nil {
		t.Fatalf("SetSelfPolicyLocal: %v", err)
	}
	d.ptyManager.startFn = func(_, _ uint16, _ ptyLaunchSpec) (ptyHandle, error) {
		return newFakePTYHandle(), nil
	}

	callerPub := mustGenTestPubKey(t)
	d.UpsertPeer(proto.NodeInfo{
		ID:          "peer-alice-mac",
		OwnerUserID: owner.ID,
		Name:        "Alice Mac",
		PublicKey:   base64.StdEncoding.EncodeToString(callerPub),
	})

	cli, srv := net.Pipe()
	defer cli.Close()
	rec := &recordingCancelQUICStream{Conn: srv}
	bs := NewBufferedStream(rec)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	done := make(chan struct{})
	go func() {
		defer close(done)
		d.serveInboundPTYCtrl(ctx, bs, cancel, callerPub, proto.StreamOpenRequest{Kind: proto.StreamPeerPTYCtrl}, nil, proto.LinkDirect)
	}()

	br := bufio.NewReader(cli)
	var openResp proto.StreamOpenResponse
	if err := ReadJSONLine(br, maxControlHeaderBytes, &openResp); err != nil || !openResp.OK {
		t.Fatalf("openResp: err=%v resp=%+v", err, openResp)
	}

	if err := WriteJSONLine(cli, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession, SessionID: "wire-1"}); err != nil {
		t.Fatalf("write create: %v", err)
	}
	var crResp proto.PTYCtrlResponse
	if err := ReadJSONLine(br, maxControlHeaderBytes, &crResp); err != nil || !crResp.OK || crResp.Session == nil || crResp.Session.SessionID != "wire-1" {
		t.Fatalf("create resp: err=%v resp=%+v", err, crResp)
	}

	if err := WriteJSONLine(cli, proto.PTYCtrlRequest{Action: proto.PTYCtrlListSessions}); err != nil {
		t.Fatalf("write list: %v", err)
	}
	var lsResp proto.PTYCtrlResponse
	if err := ReadJSONLine(br, maxControlHeaderBytes, &lsResp); err != nil || !lsResp.OK || len(lsResp.Sessions) != 1 {
		t.Fatalf("list resp: err=%v resp=%+v", err, lsResp)
	}

	if err := WriteJSONLine(cli, proto.PTYCtrlRequest{Action: proto.PTYCtrlTerminateSession, SessionID: "wire-1"}); err != nil {
		t.Fatalf("write terminate: %v", err)
	}
	var tmResp proto.PTYCtrlResponse
	if err := ReadJSONLine(br, maxControlHeaderBytes, &tmResp); err != nil || !tmResp.OK {
		t.Fatalf("terminate resp: err=%v resp=%+v", err, tmResp)
	}

	_ = cli.Close()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("serveInboundPTYCtrl did not exit after client close")
	}
}

func TestPTYFrameControlAndDetachRoundtrip(t *testing.T) {
	var buf bytes.Buffer
	fw := NewPTYFrameWriter(&buf)

	want := proto.PTYControlPayload{
		Action:               proto.PTYControlClaimControl,
		Cols:                 120,
		Rows:                 40,
		ControllerDeviceName: "iPhone",
	}
	if err := fw.WriteControl(want); err != nil {
		t.Fatalf("WriteControl: %v", err)
	}
	if err := fw.WriteDetach(); err != nil {
		t.Fatalf("WriteDetach: %v", err)
	}

	ft1, p1, err := ReadPTYFrame(&buf)
	if err != nil || ft1 != proto.PTYFrameControl {
		t.Fatalf("frame 1: ft=%d err=%v", ft1, err)
	}
	var got proto.PTYControlPayload
	if err := json.Unmarshal(p1, &got); err != nil || got.Action != want.Action || got.Cols != 120 || got.Rows != 40 {
		t.Fatalf("unmarshal control: err=%v got=%+v", err, got)
	}

	ft2, p2, _, err := ReadPTYFrameInto(&buf, nil)
	if err != nil || ft2 != proto.PTYFrameDetach || len(p2) != 0 {
		t.Fatalf("frame 2: ft=%d len=%d err=%v", ft2, len(p2), err)
	}

	// Verify backward-compatible JSON omitempty on StreamOpenRequest.
	raw, err := json.Marshal(proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, Cols: 80, Rows: 24})
	if err != nil {
		t.Fatalf("marshal legacy StreamOpenRequest: %v", err)
	}
	for _, forbidden := range []string{"cwd", "command", "args", "env", "attachMode", "clientInstanceId", "deviceName", "labels", "ringCapacityBytes"} {
		if strings.Contains(string(raw), `"`+forbidden+`"`) {
			t.Fatalf("expected %q omitted from minimal StreamOpenRequest JSON, got %s", forbidden, string(raw))
		}
	}
}

// halfCloseQUICStream mimics real quic.Stream semantics: Close() only closes the send side (FIN)
// and neither unblocks ReceiveStream.Read nor aborts a SendStream.Write blocked on flow control
// until CancelRead or an expired SetWriteDeadline is invoked.
type halfCloseQUICStream struct {
	quic.Stream
	c2sR *io.PipeReader
	s2cW *io.PipeWriter

	mu            sync.Mutex
	readCodes     []quic.StreamErrorCode
	writeCodes    []quic.StreamErrorCode
	writeBlocked  bool
	writeEntered  chan struct{}
	writeUnblock  chan struct{}
	writeUnblOnce sync.Once
	writeDeadline time.Time
}

func newHalfCloseQUICStreamPair() (*duplexPipeConn, *halfCloseQUICStream) {
	c2sR, c2sW := io.Pipe()
	s2cR, s2cW := io.Pipe()
	cli := &duplexPipeConn{r: s2cR, w: c2sW}
	srv := &halfCloseQUICStream{
		c2sR:         c2sR,
		s2cW:         s2cW,
		writeEntered: make(chan struct{}),
		writeUnblock: make(chan struct{}),
	}
	return cli, srv
}

func (s *halfCloseQUICStream) Read(p []byte) (int, error) {
	return s.c2sR.Read(p)
}

func (s *halfCloseQUICStream) Write(p []byte) (int, error) {
	s.mu.Lock()
	blocked := s.writeBlocked
	dl := s.writeDeadline
	s.mu.Unlock()
	if !dl.IsZero() && !dl.After(time.Now()) {
		return 0, context.DeadlineExceeded
	}
	if blocked {
		select {
		case <-s.writeEntered:
		default:
			close(s.writeEntered)
		}
		<-s.writeUnblock
		return 0, context.DeadlineExceeded
	}
	return s.s2cW.Write(p)
}

// Close only sends FIN on s2cW (does NOT unblock c2sR.Read or flow-control-blocked Write).
func (s *halfCloseQUICStream) Close() error {
	return s.s2cW.Close()
}

func (s *halfCloseQUICStream) SetWriteDeadline(t time.Time) error {
	s.mu.Lock()
	s.writeDeadline = t
	s.mu.Unlock()
	if !t.IsZero() && !t.After(time.Now()) {
		s.writeUnblOnce.Do(func() { close(s.writeUnblock) })
	}
	return nil
}

func (s *halfCloseQUICStream) SetReadDeadline(_ time.Time) error { return nil }
func (s *halfCloseQUICStream) SetDeadline(_ time.Time) error     { return nil }

func (s *halfCloseQUICStream) CancelRead(code quic.StreamErrorCode) {
	s.mu.Lock()
	s.readCodes = append(s.readCodes, code)
	s.mu.Unlock()
	_ = s.c2sR.CloseWithError(io.ErrClosedPipe)
}

func (s *halfCloseQUICStream) CancelWrite(code quic.StreamErrorCode) {
	s.mu.Lock()
	s.writeCodes = append(s.writeCodes, code)
	s.mu.Unlock()
	s.writeUnblOnce.Do(func() { close(s.writeUnblock) })
	_ = s.s2cW.CloseWithError(io.ErrClosedPipe)
}

func TestMultiAttachQUICBufferedStreamTeardownNoLeak(t *testing.T) {
	mgr, mu, handles, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()

	mac := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "u-q", nodeID: "mac", clientInstanceID: "m1", deviceName: "Mac"}
	ios := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "u-q", nodeID: "ios", clientInstanceID: "i1", deviceName: "iPhone"}

	// (a) PTYFrameExit returns cleanly without hanging <-inDone when peer has not closed its write half,
	//     and does NOT call CancelWrite or expire write deadline before clean FIN.
	sess1, _, err := mgr.getOrCreateWithOptions("quic-exit", mac, ptyCreateOptions{cols: 80, rows: 24})
	if err != nil {
		t.Fatalf("create quic-exit: %v", err)
	}
	mu.Lock()
	fake1 := (*handles)[0]
	mu.Unlock()

	cli1, srv1 := newHalfCloseQUICStreamPair()
	defer cli1.Close()
	done1 := make(chan struct{})
	go func() {
		defer close(done1)
		sess1.attachWithCaller(context.Background(), NewBufferedStream(srv1), mac, proto.StreamOpenRequest{
			Kind: proto.StreamPeerPTY, SessionID: "quic-exit", Cols: 80, Rows: 24, ClientInstanceID: "m1",
		}, proto.LinkDirect, false)
	}()

	br1 := bufio.NewReader(cli1)
	var r1 proto.StreamOpenResponse
	if err := ReadJSONLine(br1, maxControlHeaderBytes, &r1); err != nil || !r1.OK {
		t.Fatalf("openResp1: err=%v resp=%+v", err, r1)
	}
	fake1.finish(0)
	ft, _, err := ReadPTYFrame(br1)
	if err != nil || ft != proto.PTYFrameExit {
		t.Fatalf("expected PTYFrameExit, got ft=%d err=%v", ft, err)
	}
	// Notice cli1 is intentionally NOT closed yet (peer hasn't sent FIN)!
	select {
	case <-done1:
	case <-time.After(2 * time.Second):
		t.Fatal("attachWithCaller leaked <-inDone on real QUIC half-close semantics after PTYFrameExit")
	}
	srv1.mu.Lock()
	if len(srv1.readCodes) != 1 || srv1.readCodes[0] != 0 || len(srv1.writeCodes) != 0 || !srv1.writeDeadline.IsZero() {
		srv1.mu.Unlock()
		t.Fatalf("expected CancelRead(0) with zero CancelWrite and no expired write deadline on clean exit; read=%v write=%v dl=%v",
			srv1.readCodes, srv1.writeCodes, srv1.writeDeadline)
	}
	srv1.mu.Unlock()

	// (b) Flow-control-blocked observer sending PTYFrameDetach(9) unblocks <-outDone via SetWriteDeadline
	//     without calling CancelWrite, and hot-migration prevLeg kick unblocks both halves too.
	sess2, _, err := mgr.getOrCreateWithOptions("quic-stall", mac, ptyCreateOptions{cols: 80, rows: 24})
	if err != nil {
		t.Fatalf("create quic-stall: %v", err)
	}
	mu.Lock()
	fake2 := (*handles)[1]
	mu.Unlock()

	macCli, macSrv := newHalfCloseQUICStreamPair()
	defer macCli.Close()
	macDone := make(chan struct{})
	go func() {
		defer close(macDone)
		sess2.attachWithCaller(context.Background(), NewBufferedStream(macSrv), mac, proto.StreamOpenRequest{
			Kind: proto.StreamPeerPTY, SessionID: "quic-stall", Cols: 80, Rows: 24, ClientInstanceID: "m1",
		}, proto.LinkDirect, false)
	}()
	macBR := bufio.NewReader(macCli)
	var mr proto.StreamOpenResponse
	if err := ReadJSONLine(macBR, maxControlHeaderBytes, &mr); err != nil || !mr.OK {
		t.Fatalf("mac openResp: err=%v resp=%+v", err, mr)
	}

	obsCli, obsSrv := newHalfCloseQUICStreamPair()
	defer obsCli.Close()
	obsDone := make(chan struct{})
	go func() {
		defer close(obsDone)
		sess2.attachWithCaller(context.Background(), NewBufferedStream(obsSrv), ios, proto.StreamOpenRequest{
			Kind: proto.StreamPeerPTY, SessionID: "quic-stall", Cols: 56, Rows: 28, AttachMode: proto.PTYAttachObserve, ClientInstanceID: "i1",
		}, proto.LinkDirect, true)
	}()
	obsBR := bufio.NewReader(obsCli)
	var or proto.StreamOpenResponse
	if err := ReadJSONLine(obsBR, maxControlHeaderBytes, &or); err != nil || !or.OK {
		t.Fatalf("obs openResp: err=%v resp=%+v", err, or)
	}

	// Drain obs's initial presence_update so the synchronous io.Pipe is idle, then simulate a
	// QUIC send flow-control stall on observer stream right before PTY output.
	if _, _, rerr := ReadPTYFrame(obsBR); rerr != nil {
		t.Fatalf("obs initial presence_update: %v", rerr)
	}
	obsSrv.mu.Lock()
	obsSrv.writeBlocked = true
	obsSrv.mu.Unlock()
	go func() { _, _ = fake2.outW.Write([]byte("STALL_TRIGGER")) }()
	select {
	case <-obsSrv.writeEntered:
	case <-time.After(2 * time.Second):
		t.Fatal("observer pump never entered blocked Write")
	}

	if err := NewPTYFrameWriter(obsCli).WriteDetach(); err != nil {
		t.Fatalf("obs WriteDetach: %v", err)
	}
	select {
	case <-obsDone:
	case <-time.After(2 * time.Second):
		t.Fatal("stalled observer leaked <-outDone after PTYFrameDetach on QUIC stream")
	}
	obsSrv.mu.Lock()
	if len(obsSrv.writeCodes) != 0 {
		obsSrv.mu.Unlock()
		t.Fatalf("expected clean detach without CancelWrite, got %v", obsSrv.writeCodes)
	}
	obsSrv.mu.Unlock()

	// (c) Hot-migration kick of flow-control-blocked prevLeg exits immediately.
	// First drain earlier presence/STALL_TRIGGER frames from macBR so mac's synchronous io.Pipe
	// write completes and the next Write hits the simulated QUIC flow-control block.
	sawDetachPres := false
	sawStallData := false
	for !sawDetachPres || !sawStallData {
		ft, payload, rerr := ReadPTYFrame(macBR)
		if rerr != nil {
			t.Fatalf("macBR drain: %v", rerr)
		}
		if ft == proto.PTYFrameControl {
			var ctrl proto.PTYControlPayload
			if json.Unmarshal(payload, &ctrl) == nil && ctrl.Action == proto.PTYControlPresenceUpdate && len(ctrl.Attachments) == 1 {
				sawDetachPres = true
			}
		} else if ft == proto.PTYFrameData && strings.Contains(string(payload), "STALL_TRIGGER") {
			sawStallData = true
		}
	}
	macSrv.mu.Lock()
	macSrv.writeBlocked = true
	macSrv.mu.Unlock()
	go func() { _, _ = fake2.outW.Write([]byte("KICK_TRIGGER")) }()
	select {
	case <-macSrv.writeEntered:
	case <-time.After(2 * time.Second):
		t.Fatal("mac pump never entered blocked Write")
	}
	macCli2, macSrv2 := newHalfCloseQUICStreamPair()
	defer macCli2.Close()
	macDone2 := make(chan struct{})
	go func() {
		defer close(macDone2)
		sess2.attachWithCaller(context.Background(), NewBufferedStream(macSrv2), mac, proto.StreamOpenRequest{
			Kind: proto.StreamPeerPTY, SessionID: "quic-stall", Cols: 80, Rows: 24, ClientInstanceID: "m1",
		}, proto.LinkDirect, true)
	}()
	var mr2 proto.StreamOpenResponse
	if err := ReadJSONLine(bufio.NewReader(macCli2), maxControlHeaderBytes, &mr2); err != nil || !mr2.OK || mr2.Role != proto.PTYRoleController {
		t.Fatalf("mac2 openResp: err=%v resp=%+v", err, mr2)
	}
	select {
	case <-macDone:
	case <-time.After(2 * time.Second):
		t.Fatal("replaced prevLeg leaked goroutines on QUIC stream kick")
	}
	_ = NewPTYFrameWriter(macCli2).WriteClose()
	<-macDone2
}

func TestMultiAttachHotMigrationEmptyNodeIDAndLegacyReconnect(t *testing.T) {
	mgr, _, _, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// 1. GrantTicket peer absent from local directory cache (nodeID == "") with stable clientInstanceId.
	guestPub := mustGenTestPubKey(t)
	guest := ptyCallerIdentity{pub: guestPub, userID: "u-guest", grantID: "g-1", isGuest: true, clientInstanceID: "mcli-abc", deviceName: "GuestPhone"}
	sess, _, err := mgr.getOrCreateWithOptions("grant-mig", guest, ptyCreateOptions{cols: 80, rows: 24})
	if err != nil {
		t.Fatalf("create grant-mig: %v", err)
	}
	g1 := attachTestClient(t, ctx, sess, guest, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "grant-mig", Cols: 80, Rows: 24, ClientInstanceID: "mcli-abc",
	}, false)
	defer g1.conn.Close()
	if g1.resp.Role != proto.PTYRoleController {
		t.Fatalf("expected g1 controller, got %q", g1.resp.Role)
	}
	// Direct leg arrives BEFORE old Relay leg closes: must replace g1 and keep controller role!
	g2 := attachTestClient(t, ctx, sess, guest, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "grant-mig", Cols: 80, Rows: 24, ClientInstanceID: "mcli-abc",
	}, true)
	defer g2.conn.Close()
	if g2.resp.Role != proto.PTYRoleController {
		t.Fatalf("expected g2 (empty nodeID + matching pub+clientInstanceId) to inherit controller, got %q", g2.resp.Role)
	}
	select {
	case <-g1.done:
	case <-time.After(2 * time.Second):
		t.Fatal("expected g1 replaced on hot-migration with empty nodeID")
	}

	// 2. Legacy client WITHOUT clientInstanceId: fresh ResumeOffset==0 joins as concurrent observer,
	//    while ResumeOffset>0 from identical pubkey replaces old leg and inherits controller.
	legacyPub := mustGenTestPubKey(t)
	legacy := ptyCallerIdentity{pub: legacyPub, userID: "u-leg", nodeID: "node-leg", deviceName: "LegacyCLI"}
	sessL, _, err := mgr.getOrCreateWithOptions("legacy-mig", legacy, ptyCreateOptions{cols: 80, rows: 24})
	if err != nil {
		t.Fatalf("create legacy-mig: %v", err)
	}
	l1 := attachTestClient(t, ctx, sessL, legacy, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "legacy-mig", Cols: 80, Rows: 24,
	}, false)
	defer l1.conn.Close()
	lFresh := attachTestClient(t, ctx, sessL, legacy, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "legacy-mig", Cols: 80, Rows: 24, ResumeOffset: 0,
	}, true)
	defer lFresh.conn.Close()
	if lFresh.resp.Role != proto.PTYRoleObserver {
		t.Fatalf("expected fresh empty-clientInstanceId ResumeOffset=0 attach to be observer, got %q", lFresh.resp.Role)
	}
	_ = lFresh.fw.WriteDetach()
	<-lFresh.done

	lMig := attachTestClient(t, ctx, sessL, legacy, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "legacy-mig", Cols: 80, Rows: 24, ResumeOffset: 10,
	}, true)
	defer lMig.conn.Close()
	if lMig.resp.Role != proto.PTYRoleController {
		t.Fatalf("expected legacy same-pub ResumeOffset>0 reconnect to inherit controller, got %q", lMig.resp.Role)
	}
	select {
	case <-l1.done:
	case <-time.After(2 * time.Second):
		t.Fatal("expected l1 replaced on legacy ResumeOffset>0 reconnect")
	}
}

func TestPTYCtrlGrantMaxSessionsAndExpiryAndRingCap(t *testing.T) {
	mgr, _, _, _ := newStubPTYManager(defaultPTYRingCapacity)
	mgr.maxGrantRingBytes = 4 * 1024 * 1024 // 4 MiB per-grant cap for lean -race test
	defer mgr.CloseAll()

	futureExp := time.Now().Add(time.Hour).Unix()
	guest := ptyCallerIdentity{
		pub:            mustGenTestPubKey(t),
		userID:         "u-guest",
		grantID:        "grant-capped",
		maxSessions:    2,
		grantExpiresAt: futureExp,
		isGuest:        true,
	}

	if r := mgr.handleCtrlRequest(guest, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession, SessionID: "g-1"}); !r.OK {
		t.Fatalf("g-1 create failed: %+v", r)
	}
	if r := mgr.handleCtrlRequest(guest, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession, SessionID: "g-2"}); !r.OK {
		t.Fatalf("g-2 create failed: %+v", r)
	}
	if r := mgr.handleCtrlRequest(guest, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession, SessionID: "g-3"}); r.OK || !strings.Contains(r.Error, "maxSessions") {
		t.Fatalf("expected maxSessions rejection on 3rd grant session, got %+v", r)
	}

	// Host owner is unaffected by guest's MaxSessions cap.
	owner := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "u-owner"}
	if r := mgr.handleCtrlRequest(owner, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession, SessionID: "owner-1"}); !r.OK {
		t.Fatalf("owner create failed: %+v", r)
	}

	// Per-grant ring budget rejects a single grant trying to exhaust host memory even when MaxSessions == 0.
	unlimGuest := ptyCallerIdentity{
		pub:            mustGenTestPubKey(t),
		userID:         "u-guest2",
		grantID:        "grant-ring",
		maxSessions:    0,
		grantExpiresAt: futureExp,
		isGuest:        true,
	}
	if r := mgr.handleCtrlRequest(unlimGuest, proto.PTYCtrlRequest{
		Action: proto.PTYCtrlCreateSession, SessionID: "gr-1", RingCapacityBytes: 4 * 1024 * 1024,
	}); !r.OK {
		t.Fatalf("gr-1 create failed: %+v", r)
	}
	if r := mgr.handleCtrlRequest(unlimGuest, proto.PTYCtrlRequest{
		Action: proto.PTYCtrlCreateSession, SessionID: "gr-2",
	}); r.OK || !strings.Contains(r.Error, "grant PTY ring buffer memory budget exceeded") {
		t.Fatalf("expected grant ring budget rejection, got %+v", r)
	}

	// Wire-level serveInboundPTYCtrl rejects requests once GrantTicket expires mid-stream.
	d, err := NewDaemon(Config{StateDir: filepath.Join(t.TempDir(), "state"), UDPPort: 0})
	if err != nil {
		t.Fatalf("NewDaemon: %v", err)
	}
	defer d.Close()
	if err := d.SetSelfPolicyLocal(proto.NodeSelfPolicy{AllowHostPTY: true, SubnetPolicy: proto.SubnetPolicy{Mode: proto.SubnetNone}}); err != nil {
		t.Fatalf("SetSelfPolicyLocal: %v", err)
	}
	d.ptyManager.startFn = func(_, _ uint16, _ ptyLaunchSpec) (ptyHandle, error) { return newFakePTYHandle(), nil }

	cli, srv := net.Pipe()
	defer cli.Close()
	bs := NewBufferedStream(&recordingCancelQUICStream{Conn: srv})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	expiredTicket := &proto.GrantTicketPayload{
		GrantID:       "grant-exp",
		GranteeUserID: "u-exp",
		MaxSessions:   1,
		ExpiresAt:     time.Now().Add(-time.Second).Unix(),
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		d.serveInboundPTYCtrl(ctx, bs, cancel, guest.pub, proto.StreamOpenRequest{Kind: proto.StreamPeerPTYCtrl}, expiredTicket, proto.LinkDirect)
	}()
	br := bufio.NewReader(cli)
	var openResp proto.StreamOpenResponse
	if err := ReadJSONLine(br, maxControlHeaderBytes, &openResp); err != nil || !openResp.OK {
		t.Fatalf("openResp: err=%v resp=%+v", err, openResp)
	}
	var expResp proto.PTYCtrlResponse
	if err := ReadJSONLine(br, maxControlHeaderBytes, &expResp); err != nil || expResp.OK || !strings.Contains(expResp.Error, "expired") {
		t.Fatalf("expected grantTicket expired error on PEER_PTY_CTRL, got err=%v resp=%+v", err, expResp)
	}
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("serveInboundPTYCtrl did not exit after ticket expiry")
	}
}

func TestManagedPTYDetachTimerTOCTOUAndCreateSessionImmediateTTL(t *testing.T) {
	mgr, _, _, _ := newStubPTYManager(4096)
	mgr.SetDetachedTTLForTest(80 * time.Millisecond)
	defer mgr.CloseAll()

	caller := ptyCallerIdentity{pub: mustGenTestPubKey(t), userID: "u-ttl"}

	// 1. Stale session instance whose detachTimer fires after being replaced in m.sessions
	//    by a newly recreated same-ID session MUST NOT kill the new session!
	oldSess, _, err := mgr.getOrCreateWithOptions("reuse-id", caller, ptyCreateOptions{startDetachedTTL: true})
	if err != nil {
		t.Fatalf("create oldSess: %v", err)
	}
	// Replace in manager with a brand new session of the same ID while keeping oldSess's timer armed.
	mgr.mu.Lock()
	delete(mgr.sessions, "reuse-id")
	mgr.mu.Unlock()
	newSess, resumed, err := mgr.getOrCreateWithOptions("reuse-id", caller, ptyCreateOptions{})
	if err != nil || resumed || newSess == oldSess {
		t.Fatalf("recreate newSess failed: err=%v resumed=%v same=%v", err, resumed, newSess == oldSess)
	}
	time.Sleep(160 * time.Millisecond)
	if cur := mgr.lookup("reuse-id"); cur != newSess {
		t.Fatalf("stale detachTimer killed newly recreated same-ID session! cur=%v", cur)
	}
	oldSess.terminate()

	// 2. Rapid create_session -> attach -> detach reaps cleanly without timer gen=0 overwrite leak.
	crResp := mgr.handleCtrlRequest(caller, proto.PTYCtrlRequest{Action: proto.PTYCtrlCreateSession, SessionID: "rapid-ttl"})
	if !crResp.OK {
		t.Fatalf("create rapid-ttl: %+v", crResp)
	}
	rapidSess := mgr.lookup("rapid-ttl")
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	cli := attachTestClient(t, ctx, rapidSess, caller, proto.StreamOpenRequest{Kind: proto.StreamPeerPTY, SessionID: "rapid-ttl"}, true)
	_ = cli.fw.WriteDetach()
	<-cli.done
	_ = cli.conn.Close()

	waitForCondition(t, 2*time.Second, "rapid attach+detach session reaped", func() bool {
		return mgr.lookup("rapid-ttl") == nil
	})

	// 3. expandRing rejects a session already removed from manager.
	if err := oldSess.expandRing(2 * 1024 * 1024); err == nil {
		t.Fatal("expected expandRing rejected on closed/removed session")
	}
}

func TestEnvSanitizationPSModulePathAndWindowsCaseDedup(t *testing.T) {
	for _, k := range []string{"PSMODULEPATH", "PSModulePath", "psmodulepath"} {
		if _, err := sanitizePTYEnvOverrides(map[string]string{k: `C:\evil`}); err == nil {
			t.Fatalf("expected %q to be blocked", k)
		}
	}

	overrides, err := sanitizePTYEnvOverrides(map[string]string{
		"FOO": "upper",
		"foo": "lower",
		"Bar": "one",
	})
	if err != nil {
		t.Fatalf("sanitizePTYEnvOverrides: %v", err)
	}
	base := []string{
		"HTTP_PROXY=http://127.0.0.1:7890",
		"Foo=inherited",
		"TERM=vt100",
	}
	merged := mergeWindowsPTYEnv(base, "xterm-256color", overrides)
	fooCount := 0
	fooVal := ""
	proxyVal := ""
	for _, kv := range merged {
		k, v, ok := strings.Cut(kv, "=")
		if !ok {
			continue
		}
		if strings.EqualFold(k, "FOO") {
			fooCount++
			fooVal = v
		}
		if strings.EqualFold(k, "HTTP_PROXY") {
			proxyVal = v
		}
	}
	if fooCount != 1 || fooVal != "lower" {
		t.Fatalf("expected exactly 1 case-deduplicated FOO='lower', got count=%d val=%q merged=%v", fooCount, fooVal, merged)
	}
	if proxyVal != "http://127.0.0.1:7890" {
		t.Fatalf("expected inherited Windows HTTP_PROXY untouched, got %q", proxyVal)
	}

	// Whitespace-only userID/grantID treated as empty (pubkey fallback, never matches another pubkey).
	mgr, _, _, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()
	p1 := mustGenTestPubKey(t)
	p2 := mustGenTestPubKey(t)
	if _, _, err := mgr.getOrCreateWithOptions("ws-uid", ptyCallerIdentity{pub: p1, userID: "   "}, ptyCreateOptions{}); err != nil {
		t.Fatalf("create ws-uid: %v", err)
	}
	if _, _, err := mgr.getOrCreateWithOptions("ws-uid", ptyCallerIdentity{pub: p2, userID: "   "}, ptyCreateOptions{}); err == nil {
		t.Fatal("expected whitespace-only userID NOT to match a different peer pubkey")
	}
}
