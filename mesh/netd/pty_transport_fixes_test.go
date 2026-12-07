package netd

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/quic-go/quic-go"
	"golang.org/x/crypto/ssh"
	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

type blockingWriteQUICStream struct {
	quic.Stream
	r io.ReadCloser
	w io.WriteCloser

	blockWriteOnce sync.Once
	blockThreshold int
	writeStarted   chan struct{}
	releaseWrite   chan struct{}
	closeOnce      sync.Once
}

func newBlockingWriteQUICStream(r io.ReadCloser, w io.WriteCloser, blockThreshold int) *blockingWriteQUICStream {
	return &blockingWriteQUICStream{
		r:              r,
		w:              w,
		blockThreshold: blockThreshold,
		writeStarted:   make(chan struct{}),
		releaseWrite:   make(chan struct{}),
	}
}

func (s *blockingWriteQUICStream) Read(p []byte) (int, error) {
	return s.r.Read(p)
}

func (s *blockingWriteQUICStream) Write(p []byte) (int, error) {
	if s.blockThreshold > 0 && len(p) >= s.blockThreshold {
		s.blockWriteOnce.Do(func() {
			close(s.writeStarted)
			<-s.releaseWrite
		})
	}
	return s.w.Write(p)
}

func (s *blockingWriteQUICStream) Close() error {
	s.closeOnce.Do(func() {
		select {
		case <-s.releaseWrite:
		default:
			close(s.releaseWrite)
		}
		_ = s.w.Close()
		_ = s.r.Close()
	})
	return nil
}

func (s *blockingWriteQUICStream) CancelRead(_ quic.StreamErrorCode) {
	_ = s.r.Close()
}

func (s *blockingWriteQUICStream) CancelWrite(_ quic.StreamErrorCode) {
	_ = s.Close()
}

func (s *blockingWriteQUICStream) SetDeadline(_ time.Time) error      { return nil }
func (s *blockingWriteQUICStream) SetReadDeadline(_ time.Time) error  { return nil }
func (s *blockingWriteQUICStream) SetWriteDeadline(_ time.Time) error { return nil }

type resumableWireFrame struct {
	ft      byte
	payload []byte
	at      time.Time
}

func TestRunAttachPTYClientInstanceIDAndEarlyMigrationResumeZero(t *testing.T) {
	mgr, mu, handles, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()

	caller := ptyCallerIdentity{
		pub:        mustGenTestPubKey(t),
		userID:     "u-cli",
		nodeID:     "node-cli",
		deviceName: "MacCLI",
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	var qMu sync.Mutex
	var queries []url.Values
	var firstBridgeDone chan struct{}
	var firstSrvConn net.Conn
	var attempt int

	dialFn := func(dialCtx context.Context, pathAndQuery string) (*clientBridgeConn, error) {
		parsed, err := url.Parse(pathAndQuery)
		if err != nil {
			return nil, err
		}
		q := parsed.Query()
		qMu.Lock()
		attempt++
		curAttempt := attempt
		queries = append(queries, q)
		qMu.Unlock()

		sessionID := sanitizePTYSessionID(q.Get("sessionId"))
		clientInstID := sanitizePTYClientInstanceID(q.Get("clientInstanceId"))
		attachMode, err := normalizePTYAttachMode(q.Get("attachMode"))
		if err != nil {
			return nil, err
		}
		resumeOffset := parseUint64Query(q.Get("resumeOffset"))

		sess, resumed, err := mgr.getOrCreateWithOptions(sessionID, caller, ptyCreateOptions{
			cols:       80,
			rows:       24,
			attachMode: attachMode,
		})
		if err != nil {
			return nil, err
		}

		// Attach server-side managedPTYSession over an in-memory duplex pipe pair.
		peerCli, peerSrv := newDuplexPipePair()
		attDone := make(chan struct{})
		go func() {
			defer close(attDone)
			sess.attachWithCaller(ctx, peerSrv, caller, proto.StreamOpenRequest{
				Kind:             proto.StreamPeerPTY,
				SessionID:        sessionID,
				Cols:             80,
				Rows:             24,
				ResumeOffset:     resumeOffset,
				AttachMode:       attachMode,
				ClientInstanceID: clientInstID,
			}, proto.LinkDirect, resumed)
		}()
		peerBR := bufio.NewReader(peerCli)
		var openResp proto.StreamOpenResponse
		if err := ReadJSONLine(peerBR, maxControlHeaderBytes, &openResp); err != nil {
			_ = peerCli.Close()
			return nil, err
		}
		if !openResp.OK {
			_ = peerCli.Close()
			return nil, errors.New(openResp.Error)
		}

		cliConn, srvConn := net.Pipe()
		if curAttempt == 1 {
			firstBridgeDone = attDone
			firstSrvConn = srvConn
			// Emit PTYFrameMigrate immediately BEFORE any PTYFrameData bytes (receivedBytes == 0),
			// keeping peerCli open so leg #1 is STILL registered in s.attachments when leg #2 arrives!
			go func() {
				_ = NewPTYFrameWriter(srvConn).WriteFrame(proto.PTYFrameMigrate, nil)
				// Wait for leg #2 to replace leg #1 on the server before closing peerCli.
				<-attDone
				_ = peerCli.Close()
			}()
		} else {
			go func() {
				defer srvConn.Close()
				defer peerCli.Close()
				go func() {
					_, _ = io.Copy(peerCli, srvConn)
				}()
				_, _ = io.Copy(srvConn, peerBR)
			}()
		}

		hdr := make(http.Header)
		hdr.Set("X-SSHMon-Resumed", strconv.FormatBool(openResp.Resumed))
		hdr.Set("X-SSHMon-Base-Offset", strconv.FormatUint(openResp.BaseOffset, 10))
		hdr.Set("X-SSHMon-Current-Offset", strconv.FormatUint(openResp.CurrentOffset, 10))
		if openResp.Role != "" {
			hdr.Set("X-SSHMon-Role", openResp.Role)
		}
		return &clientBridgeConn{
			Conn:    cliConn,
			br:      bufio.NewReader(cliConn),
			headers: hdr,
		}, nil
	}

	inR, inW, err := os.Pipe()
	if err != nil {
		t.Fatalf("os.Pipe: %v", err)
	}
	defer inR.Close()
	defer inW.Close()

	var outBuf syncBuffer
	doneCh := make(chan struct {
		code int
		err  error
	}, 1)
	go func() {
		code, rerr := runAttachPTYWithDialer(ctx, "peer-b", "early-mig-sess", inR, &outBuf, dialFn)
		doneCh <- struct {
			code int
			err  error
		}{code: code, err: rerr}
	}()

	waitForCondition(t, 3*time.Second, "second attach attempt after early migrate", func() bool {
		qMu.Lock()
		defer qMu.Unlock()
		return len(queries) >= 2
	})
	if firstSrvConn != nil {
		_ = firstSrvConn.Close()
	}
	select {
	case <-firstBridgeDone:
	case <-time.After(3 * time.Second):
		t.Fatal("expected first attachment leg to be replaced even at resumeOffset=0")
	}

	qMu.Lock()
	q1, q2 := queries[0], queries[1]
	qMu.Unlock()
	id1, id2 := q1.Get("clientInstanceId"), q2.Get("clientInstanceId")
	if id1 == "" || id1 != id2 {
		t.Fatalf("expected stable non-empty clientInstanceId across migration, got q1=%q q2=%q", id1, id2)
	}
	if q1.Get("attachMode") != proto.PTYAttachAttach || q2.Get("attachMode") != proto.PTYAttachAttach {
		t.Fatalf("expected attachMode=%q on both attempts, got q1=%q q2=%q", proto.PTYAttachAttach, q1.Get("attachMode"), q2.Get("attachMode"))
	}
	if q2.Get("resumeOffset") != "0" {
		t.Fatalf("expected early migration resumeOffset=0, got %q", q2.Get("resumeOffset"))
	}

	// Send keystrokes after early resumeOffset=0 migration: MUST reach fake PTY (not dropped as observer!).
	if _, err := inW.Write([]byte("echo EARLY_OK\n")); err != nil {
		t.Fatalf("write stdin: %v", err)
	}
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()
	waitForCondition(t, 3*time.Second, "post-migration keystrokes reach PTY", func() bool {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		return fake.written.String() == "echo EARLY_OK\n"
	})

	fake.finish(0)
	select {
	case res := <-doneCh:
		if res.err != nil || res.code != 0 {
			t.Fatalf("expected clean exit 0, got code=%d err=%v out=%q", res.code, res.err, outBuf.String())
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("runAttachPTYWithDialer did not exit promptly; out=%q", outBuf.String())
	}
	if strings.Contains(outBuf.String(), "read-only observer") {
		t.Fatalf("unexpected control_denied notice for migrated controller: %q", outBuf.String())
	}
}

func TestRunAttachPTYInitialBaseOffsetAndOverflowResetMath(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	var qMu sync.Mutex
	var resumeOffsets []string
	var attempt int

	dialFn := func(_ context.Context, pathAndQuery string) (*clientBridgeConn, error) {
		parsed, err := url.Parse(pathAndQuery)
		if err != nil {
			return nil, err
		}
		qMu.Lock()
		attempt++
		cur := attempt
		resumeOffsets = append(resumeOffsets, parsed.Query().Get("resumeOffset"))
		qMu.Unlock()

		cliConn, srvConn := net.Pipe()
		hdr := make(http.Header)
		if cur == 1 {
			// Initial attach to an already-overflowed session starting at BaseOffset=500.
			hdr.Set("X-SSHMon-Resumed", "true")
			hdr.Set("X-SSHMon-Base-Offset", "500")
			hdr.Set("X-SSHMon-Current-Offset", "510")
			hdr.Set("X-SSHMon-Role", proto.PTYRoleController)
			go func() {
				defer srvConn.Close()
				fw := NewPTYFrameWriter(srvConn)
				_ = fw.WriteData([]byte("0123456789")) // 500 + 10 = 510

				rec := []byte(PTYOverflowRecoverySequence)
				// Overflow #1: exact single recovery frame + "hello" (2048 + 5 = 2053).
				_ = fw.WriteControl(proto.PTYControlPayload{
					Action:        proto.PTYControlOverflowReset,
					BaseOffset:    2048,
					CurrentOffset: 2053,
					RecoveryBytes: len(rec),
				})
				_ = fw.WriteData(rec)
				_ = fw.WriteData([]byte("hello"))

				// Overflow #2: split recovery bytes + coalesced tail "world!" (4096 + 6 = 4102).
				_ = fw.WriteControl(proto.PTYControlPayload{
					Action:        proto.PTYControlOverflowReset,
					BaseOffset:    4096,
					CurrentOffset: 4102,
					RecoveryBytes: len(rec),
				})
				splitAt := min(7, len(rec))
				_ = fw.WriteData(rec[:splitAt])
				combined := append(append([]byte(nil), rec[splitAt:]...), []byte("world!")...)
				_ = fw.WriteData(combined)

				// Force immediate migrate so attempt #2 reports exact receivedBytes in resumeOffset!
				_ = fw.WriteFrame(proto.PTYFrameMigrate, nil)
			}()
		} else {
			hdr.Set("X-SSHMon-Resumed", "true")
			hdr.Set("X-SSHMon-Base-Offset", "4096")
			hdr.Set("X-SSHMon-Current-Offset", "4102")
			hdr.Set("X-SSHMon-Role", proto.PTYRoleController)
			go func() {
				defer srvConn.Close()
				_ = NewPTYFrameWriter(srvConn).WriteExit(0)
			}()
		}

		return &clientBridgeConn{
			Conn:    cliConn,
			br:      bufio.NewReader(cliConn),
			headers: hdr,
		}, nil
	}

	var outBuf syncBuffer
	code, err := runAttachPTYWithDialer(ctx, "peer-b", "overflow-sess", nil, &outBuf, dialFn)
	if err != nil || code != 0 {
		t.Fatalf("runAttachPTYWithDialer: code=%d err=%v", code, err)
	}

	qMu.Lock()
	gotOffsets := append([]string(nil), resumeOffsets...)
	qMu.Unlock()
	if len(gotOffsets) != 2 || gotOffsets[0] != "" || gotOffsets[1] != "4102" {
		t.Fatalf("expected resumeOffsets=[\"\", \"4102\"], got %q", gotOffsets)
	}
	gotOut := outBuf.String()
	wantOut := "0123456789" + PTYOverflowRecoverySequence + "hello" + PTYOverflowRecoverySequence + "world!"
	if gotOut != wantOut {
		t.Fatalf("unexpected stdout output:\n got: %q\nwant: %q", gotOut, wantOut)
	}
}

func TestRunAttachPTYControlDeniedSurfaceAndRecovery(t *testing.T) {
	t.Run("fresh_observer_with_active_controller_surfaces_sanitized_notice_and_never_claims", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()

		var sawClaim atomic.Bool
		dialFn := func(_ context.Context, _ string) (*clientBridgeConn, error) {
			cliConn, srvConn := net.Pipe()
			hdr := make(http.Header)
			hdr.Set("X-SSHMon-Resumed", "true")
			hdr.Set("X-SSHMon-Role", proto.PTYRoleObserver)
			go func() {
				defer srvConn.Close()
				go func() {
					br := bufio.NewReader(srvConn)
					for {
						ft, payload, err := ReadPTYFrame(br)
						if err != nil {
							return
						}
						if ft == proto.PTYFrameControl {
							var ctrl proto.PTYControlPayload
							if json.Unmarshal(payload, &ctrl) == nil && ctrl.Action == proto.PTYControlClaimControl {
								sawClaim.Store(true)
							}
						}
					}
				}()
				fw := NewPTYFrameWriter(srvConn)
				_ = fw.WriteControl(proto.PTYControlPayload{
					Action:               proto.PTYControlDenied,
					ControllerID:         7,
					ControllerDeviceName: "Evil\x1b]52;c;abc\x07Phone",
					Reason:               "held by\x1b[31m another",
					YourRole:             proto.PTYRoleObserver,
				})
				time.Sleep(40 * time.Millisecond)
				_ = fw.WriteExit(0)
			}()
			return &clientBridgeConn{Conn: cliConn, br: bufio.NewReader(cliConn), headers: hdr}, nil
		}

		var outBuf syncBuffer
		code, err := runAttachPTYWithDialer(ctx, "peer-b", "obs-sess", nil, &outBuf, dialFn)
		if err != nil || code != 0 {
			t.Fatalf("code=%d err=%v", code, err)
		}
		if sawClaim.Load() {
			t.Fatal("fresh observer MUST NOT send claim_control")
		}
		got := outBuf.String()
		if !strings.Contains(got, "read-only observer") || !strings.Contains(got, "Phone") {
			t.Fatalf("expected surfaced control_denied notice, got %q", got)
		}
		if strings.ContainsRune(got, '\x1b') || strings.ContainsRune(got, '\x07') {
			t.Fatalf("expected control characters stripped from notice, got %q", got)
		}
	})

	t.Run("fresh_observer_uncontrolled_never_auto_claims", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()

		var sawClaim atomic.Bool
		dialFn := func(_ context.Context, _ string) (*clientBridgeConn, error) {
			cliConn, srvConn := net.Pipe()
			hdr := make(http.Header)
			hdr.Set("X-SSHMon-Resumed", "true")
			hdr.Set("X-SSHMon-Role", proto.PTYRoleObserver)
			go func() {
				defer srvConn.Close()
				go func() {
					br := bufio.NewReader(srvConn)
					for {
						ft, payload, err := ReadPTYFrame(br)
						if err != nil {
							return
						}
						if ft == proto.PTYFrameControl {
							var ctrl proto.PTYControlPayload
							if json.Unmarshal(payload, &ctrl) == nil && ctrl.Action == proto.PTYControlClaimControl {
								sawClaim.Store(true)
							}
						}
					}
				}()
				fw := NewPTYFrameWriter(srvConn)
				_ = fw.WriteControl(proto.PTYControlPayload{
					Action:       proto.PTYControlDenied,
					ControllerID: 0,
					Reason:       "attachment is in observer mode",
					YourRole:     proto.PTYRoleObserver,
				})
				time.Sleep(40 * time.Millisecond)
				_ = fw.WriteExit(0)
			}()
			return &clientBridgeConn{Conn: cliConn, br: bufio.NewReader(cliConn), headers: hdr}, nil
		}

		var outBuf syncBuffer
		code, err := runAttachPTYWithDialer(ctx, "peer-b", "obs-uncontrolled", nil, &outBuf, dialFn)
		if err != nil || code != 0 {
			t.Fatalf("code=%d err=%v", code, err)
		}
		if sawClaim.Load() {
			t.Fatal("fresh observer MUST NOT auto-claim control even when controllerID == 0")
		}
		if !strings.Contains(outBuf.String(), "read-only observer") {
			t.Fatalf("expected surfaced notice, got %q", outBuf.String())
		}
	})

	t.Run("demoted_controller_never_steals_back_when_released", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()

		var sawClaim atomic.Bool
		dialFn := func(_ context.Context, _ string) (*clientBridgeConn, error) {
			cliConn, srvConn := net.Pipe()
			hdr := make(http.Header)
			hdr.Set("X-SSHMon-Resumed", "false")
			hdr.Set("X-SSHMon-Role", proto.PTYRoleController)
			go func() {
				defer srvConn.Close()
				go func() {
					br := bufio.NewReader(srvConn)
					for {
						ft, payload, err := ReadPTYFrame(br)
						if err != nil {
							return
						}
						if ft == proto.PTYFrameControl {
							var ctrl proto.PTYControlPayload
							if json.Unmarshal(payload, &ctrl) == nil && ctrl.Action == proto.PTYControlClaimControl {
								sawClaim.Store(true)
							}
						}
					}
				}()
				fw := NewPTYFrameWriter(srvConn)
				// Another device explicitly took over control -> demotes this client.
				_ = fw.WriteControl(proto.PTYControlPayload{
					Action:               proto.PTYControlPresenceUpdate,
					ControllerID:         9,
					ControllerDeviceName: "iPhone",
					YourRole:             proto.PTYRoleObserver,
				})
				// Later iPhone released control (controllerID == 0).
				_ = fw.WriteControl(proto.PTYControlPayload{
					Action:       proto.PTYControlDenied,
					ControllerID: 0,
					Reason:       "attachment is in observer mode",
					YourRole:     proto.PTYRoleObserver,
				})
				time.Sleep(40 * time.Millisecond)
				_ = fw.WriteExit(0)
			}()
			return &clientBridgeConn{Conn: cliConn, br: bufio.NewReader(cliConn), headers: hdr}, nil
		}

		var outBuf syncBuffer
		code, err := runAttachPTYWithDialer(ctx, "peer-b", "demoted-sess", nil, &outBuf, dialFn)
		if err != nil || code != 0 {
			t.Fatalf("code=%d err=%v", code, err)
		}
		if sawClaim.Load() {
			t.Fatal("demoted controller MUST NOT auto-claim after another device explicitly took over")
		}
	})

	t.Run("prior_controller_reclaims_once_after_uncontrolled_reconnect_race", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()

		var claimCount atomic.Int32
		var attempt int
		claimSeen := make(chan struct{}, 4)

		dialFn := func(_ context.Context, _ string) (*clientBridgeConn, error) {
			attempt++
			cliConn, srvConn := net.Pipe()
			hdr := make(http.Header)
			if attempt == 1 {
				hdr.Set("X-SSHMon-Resumed", "false")
				hdr.Set("X-SSHMon-Role", proto.PTYRoleController)
				go func() {
					defer srvConn.Close()
					_ = NewPTYFrameWriter(srvConn).WriteFrame(proto.PTYFrameMigrate, nil)
				}()
			} else {
				// Simulate older server race leaving returning controller as observer with controllerID==0.
				hdr.Set("X-SSHMon-Resumed", "true")
				hdr.Set("X-SSHMon-Role", proto.PTYRoleObserver)
				go func() {
					defer srvConn.Close()
					go func() {
						br := bufio.NewReader(srvConn)
						for {
							ft, payload, err := ReadPTYFrame(br)
							if err != nil {
								return
							}
							if ft == proto.PTYFrameControl {
								var ctrl proto.PTYControlPayload
								if json.Unmarshal(payload, &ctrl) == nil && ctrl.Action == proto.PTYControlClaimControl {
									claimCount.Add(1)
									claimSeen <- struct{}{}
								}
							}
						}
					}()
					fw := NewPTYFrameWriter(srvConn)
					_ = fw.WriteControl(proto.PTYControlPayload{
						Action:       proto.PTYControlDenied,
						ControllerID: 0,
						Reason:       "attachment is in observer mode",
						YourRole:     proto.PTYRoleObserver,
					})
					select {
					case <-claimSeen:
					case <-time.After(2 * time.Second):
					}
					// A second denial on the same attempt must surface a notice rather than looping claim_control.
					_ = fw.WriteControl(proto.PTYControlPayload{
						Action:       proto.PTYControlDenied,
						ControllerID: 0,
						Reason:       "still denied",
						YourRole:     proto.PTYRoleObserver,
					})
					time.Sleep(40 * time.Millisecond)
					_ = fw.WriteExit(0)
				}()
			}
			return &clientBridgeConn{Conn: cliConn, br: bufio.NewReader(cliConn), headers: hdr}, nil
		}

		var outBuf syncBuffer
		code, err := runAttachPTYWithDialer(ctx, "peer-b", "reclaim-sess", nil, &outBuf, dialFn)
		if err != nil || code != 0 {
			t.Fatalf("code=%d err=%v", code, err)
		}
		if got := claimCount.Load(); got != 1 {
			t.Fatalf("expected exactly 1 claim_control recovery frame, got %d", got)
		}
		if !strings.Contains(outBuf.String(), "still denied") {
			t.Fatalf("expected second control_denied to be surfaced, got %q", outBuf.String())
		}
	})
}

func TestHandleBridgePTYValidationAndHotMigrationGate(t *testing.T) {
	d := newHandlerOnlyTestDaemon(t, http.NotFoundHandler())
	req := httptest.NewRequest(http.MethodPost, "/v1/bridge/pty?peer=node-b&sessionId=s1&attachMode=invalid_mode", nil)
	rr := httptest.NewRecorder()
	d.handleBridgePTY(rr, req)
	if rr.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid attachMode, got %d body=%q", rr.Code, rr.Body.String())
	}

	if got := sanitizePTYClientInstanceID("cli-abc_123.win1"); got != "cli-abc_123.win1" {
		t.Fatalf("unexpected sanitized valid clientInstanceId: %q", got)
	}
	if got := sanitizePTYClientInstanceID("bad\r\ninject"); got != "" {
		t.Fatalf("expected control chars rejected, got %q", got)
	}
	if got := sanitizePTYClientInstanceID(strings.Repeat("a", 129)); got != "" {
		t.Fatalf("expected oversized clientInstanceId rejected, got %q", got)
	}

	cases := []struct {
		name      string
		sessionID string
		entry     *peerConnEntry
		want      bool
	}{
		{"relay_with_session", "s1", &peerConnEntry{linkType: proto.LinkRelay, pathTier: 3}, true},
		{"relay_without_session", "", &peerConnEntry{linkType: proto.LinkRelay, pathTier: 3}, false},
		{"lan_direct", "s1", &peerConnEntry{linkType: proto.LinkDirect, pathTier: 0}, false},
		{"ipv6_direct", "s1", &peerConnEntry{linkType: proto.LinkDirect, pathTier: 1}, false},
		{"wan_ipv4_direct", "s1", &peerConnEntry{linkType: proto.LinkDirect, pathTier: 2}, false},
		{"aux_direct", "s1", &peerConnEntry{linkType: proto.LinkDirect, pathTier: 2, usesAux: true}, false},
		{"nil_entry", "s1", nil, false},
	}
	for _, tc := range cases {
		if got := shouldUseRelayPTYHotMigrationBridge(tc.sessionID, tc.entry); got != tc.want {
			t.Errorf("%s: shouldUseRelayPTYHotMigrationBridge = %v, want %v", tc.name, got, tc.want)
		}
	}
}

func TestPTYObserverSecurityInvariantNeverAutoPromoted(t *testing.T) {
	mgr, mu, handles, _ := newStubPTYManager(4096)
	defer mgr.CloseAll()

	owner := ptyCallerIdentity{
		pub:              mustGenTestPubKey(t),
		userID:           "u-sec",
		nodeID:           "node-1",
		clientInstanceID: "inst-owner",
		deviceName:       "OwnerMac",
	}
	// Different Ed25519 key attempting to spoof owner's nodeID + clientInstanceID on the same account.
	spoofPeer := ptyCallerIdentity{
		pub:              mustGenTestPubKey(t),
		userID:           "u-sec",
		nodeID:           "node-1",
		clientInstanceID: "inst-owner",
		deviceName:       "SpoofDevice",
	}
	// Second window on owner device (distinct clientInstanceID) joining via default attach while owner controls.
	win2 := ptyCallerIdentity{
		pub:              owner.pub,
		userID:           "u-sec",
		nodeID:           "node-1",
		clientInstanceID: "inst-win2",
		deviceName:       "OwnerWin2",
	}
	explicitObs := ptyCallerIdentity{
		pub:              mustGenTestPubKey(t),
		userID:           "u-sec",
		nodeID:           "node-ios",
		clientInstanceID: "inst-ios",
		deviceName:       "iPhone",
	}
	crossGrant := ptyCallerIdentity{
		pub:     mustGenTestPubKey(t),
		userID:  "u-guest",
		grantID: "grant-other",
		isGuest: true,
	}

	sess, _, err := mgr.getOrCreateWithOptions("sec-inv", owner, ptyCreateOptions{cols: 120, rows: 40})
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	if err := sess.authorizeCaller(crossGrant); err == nil {
		t.Fatal("expected cross-grant caller rejected")
	}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	ownerCli := attachTestClient(t, ctx, sess, owner, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-inv", Cols: 120, Rows: 40, ClientInstanceID: "inst-owner",
	}, false)
	defer ownerCli.conn.Close()
	if ownerCli.resp.Role != proto.PTYRoleController {
		t.Fatalf("expected owner controller, got %q", ownerCli.resp.Role)
	}

	// 1. Different pubkey claiming same nodeID + clientInstanceID MUST NOT replace owner or gain controller.
	spoofCli := attachTestClient(t, ctx, sess, spoofPeer, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-inv", Cols: 80, Rows: 24, ClientInstanceID: "inst-owner",
	}, true)
	defer spoofCli.conn.Close()
	if spoofCli.resp.Role != proto.PTYRoleObserver {
		t.Fatalf("SECURITY VIOLATION: different pubkey spoofing clientInstanceId got role=%q", spoofCli.resp.Role)
	}
	select {
	case <-ownerCli.done:
		t.Fatal("SECURITY VIOLATION: spoofPeer kicked legitimate owner leg")
	default:
	}

	// 2. Second window on same peer joins as observer.
	win2Cli := attachTestClient(t, ctx, sess, win2, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-inv", Cols: 80, Rows: 24, ClientInstanceID: "inst-win2",
	}, true)
	defer win2Cli.conn.Close()
	if win2Cli.resp.Role != proto.PTYRoleObserver {
		t.Fatalf("expected win2 observer, got %q", win2Cli.resp.Role)
	}

	// 3. Owner detaches -> controllerID clears to 0 without auto-promoting any observer.
	_ = ownerCli.fw.WriteDetach()
	<-ownerCli.done
	info, ok := sess.snapshotInfo()
	if !ok || info.ControllerID != 0 {
		t.Fatalf("expected controllerID=0 after owner detach, got ok=%v info=%+v", ok, info)
	}

	// 4. Migrating an existing observer leg (win2) while controllerID==0 MUST keep observer role!
	win2Migrated := attachTestClient(t, ctx, sess, win2, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-inv", Cols: 80, Rows: 24, ClientInstanceID: "inst-win2",
	}, true)
	defer win2Migrated.conn.Close()
	if win2Migrated.resp.Role != proto.PTYRoleObserver {
		t.Fatalf("SECURITY VIOLATION: migrating observer auto-promoted to %q when controllerID==0", win2Migrated.resp.Role)
	}
	<-win2Cli.done

	// 5. Explicit PTYAttachObserve joining uncontrolled session MUST remain observer.
	obsCli := attachTestClient(t, ctx, sess, explicitObs, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-inv", Cols: 60, Rows: 20, AttachMode: proto.PTYAttachObserve, ClientInstanceID: "inst-ios",
	}, true)
	defer obsCli.conn.Close()
	if obsCli.resp.Role != proto.PTYRoleObserver {
		t.Fatalf("SECURITY VIOLATION: PTYAttachObserve on uncontrolled session got role=%q", obsCli.resp.Role)
	}

	// Observer writes must still be denied while uncontrolled.
	_ = obsCli.fw.WriteData([]byte("blocked\n"))
	_ = obsCli.readControlMatching(t, 2*time.Second, func(c proto.PTYControlPayload) bool {
		return c.Action == proto.PTYControlDenied && c.ControllerID == 0
	})
	mu.Lock()
	fake := (*handles)[0]
	mu.Unlock()
	fake.mu.Lock()
	written := fake.written.String()
	fake.mu.Unlock()
	if written != "" {
		t.Fatalf("expected observer write dropped, got %q", written)
	}

	// 6. Legacy reconnect (empty clientInstanceId, ResumeOffset > 0) with both controller and
	//    observer legs from the same pubkey must deterministically replace the controller leg.
	legPub := mustGenTestPubKey(t)
	legCaller := ptyCallerIdentity{pub: legPub, userID: "u-leg2", nodeID: "node-leg2", deviceName: "Legacy"}
	sessLeg, _, err := mgr.getOrCreateWithOptions("sec-leg-pref", legCaller, ptyCreateOptions{cols: 80, rows: 24})
	if err != nil {
		t.Fatalf("create sec-leg-pref: %v", err)
	}
	legCtrl := attachTestClient(t, ctx, sessLeg, legCaller, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-leg-pref", Cols: 80, Rows: 24,
	}, false)
	defer legCtrl.conn.Close()
	legObs := attachTestClient(t, ctx, sessLeg, legCaller, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-leg-pref", Cols: 80, Rows: 24, ResumeOffset: 0,
	}, true)
	defer legObs.conn.Close()
	if legCtrl.resp.Role != proto.PTYRoleController || legObs.resp.Role != proto.PTYRoleObserver {
		t.Fatalf("unexpected legacy roles: ctrl=%q obs=%q", legCtrl.resp.Role, legObs.resp.Role)
	}
	legReconn := attachTestClient(t, ctx, sessLeg, legCaller, proto.StreamOpenRequest{
		Kind: proto.StreamPeerPTY, SessionID: "sec-leg-pref", Cols: 80, Rows: 24, ResumeOffset: 5,
	}, true)
	defer legReconn.conn.Close()
	if legReconn.resp.Role != proto.PTYRoleController {
		t.Fatalf("expected legacy ResumeOffset>0 reconnect to replace controller, got %q", legReconn.resp.Role)
	}
	select {
	case <-legCtrl.done:
	case <-time.After(2 * time.Second):
		t.Fatal("expected legacy controller leg replaced")
	}
	select {
	case <-legObs.done:
		t.Fatal("legacy observer leg must remain attached when controller reconnects")
	default:
	}
}

type halfCloseDuplexPipe struct {
	*duplexPipeConn
}

func (p *halfCloseDuplexPipe) CloseWrite() error {
	return p.w.Close()
}

func TestResumableFullDuplexSmallWindowNoDeadlockAndCleanHalfClose(t *testing.T) {
	// Exercise ResumableClientStream.runSingleLeg paired directly with resumableSession.serveAttachment
	// using a tiny 16 KiB ring while transferring 256 KiB (16x full window) concurrently in both
	// directions plus clean half-close -> ResumableFrameClose teardown.
	const (
		smallRing = 16 * 1024
		totalDir  = 256 * 1024
	)
	clientSend := make([]byte, totalDir)
	serverSend := make([]byte, totalDir)
	for i := range clientSend {
		clientSend[i] = byte((i*37 + 11) & 0xFF)
		serverSend[i] = byte((i*19 + 3) & 0xFF)
	}

	mgr := newResumableSessionManager()
	mgr.ringCap = smallRing
	defer mgr.CloseAll()

	backendCli, rawBackendSrv := newDuplexPipePair()
	backendSrv := &halfCloseDuplexPipe{duplexPipeConn: rawBackendSrv}
	defer backendCli.Close()
	defer backendSrv.Close()

	sess, err := mgr.registerNew("fd-small-win", proto.StreamLocalPort, 8080, mustGenTestPubKey(t), "", "", backendSrv, nil)
	if err != nil {
		t.Fatalf("registerNew: %v", err)
	}

	c2sR, c2sW := io.Pipe()
	s2cR, s2cW := io.Pipe()
	defer c2sW.Close()
	defer s2cR.Close()

	srvQS := newBlockingWriteQUICStream(c2sR, s2cW, 0)
	cliQS := newBlockingWriteQUICStream(s2cR, c2sW, 0)
	srvBS := NewBufferedStream(srvQS)
	cliBS := NewBufferedStream(cliQS)

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	serveDone := make(chan struct{})
	go func() {
		defer close(serveDone)
		sess.serveAttachment(ctx, srvBS, 0, false, proto.LinkDirect)
	}()

	var openResp proto.StreamOpenResponse
	if err := ReadJSONLine(cliBS.br, maxControlHeaderBytes, &openResp); err != nil || !openResp.OK {
		t.Fatalf("openResp: %+v err=%v", openResp, err)
	}

	leg := &trackedStream{BufferedStream: cliBS}
	cs := &ResumableClientStream{
		daemon:    &Daemon{ctx: ctx},
		peerID:    "peer-b",
		sessionID: "fd-small-win",
		txRing:    newSlidingByteRing(smallRing),
		txWakeCh:  make(chan struct{}, 1),
		activeLeg: leg,
		closedCh:  make(chan struct{}),
		doneCh:    make(chan struct{}),
	}
	legDone := make(chan struct{})
	go func() {
		defer close(legDone)
		cs.runSingleLeg(leg, openResp)
	}()

	errCh := make(chan error, 4)
	go func() {
		for off := 0; off < len(serverSend); off += 2048 {
			end := min(off+2048, len(serverSend))
			if _, werr := backendCli.Write(serverSend[off:end]); werr != nil {
				errCh <- fmt.Errorf("backend write: %w", werr)
				return
			}
		}
		_ = backendCli.w.Close()
		errCh <- nil
	}()
	go func() {
		got, rerr := io.ReadAll(backendCli)
		if rerr != nil {
			errCh <- fmt.Errorf("backend read: %w", rerr)
			return
		}
		if !bytes.Equal(got, clientSend) {
			errCh <- fmt.Errorf("backend received mismatch: len=%d want=%d", len(got), len(clientSend))
			return
		}
		errCh <- nil
	}()
	go func() {
		for off := 0; off < len(clientSend); off += 1536 {
			end := min(off+1536, len(clientSend))
			if _, werr := cs.Write(clientSend[off:end]); werr != nil {
				errCh <- fmt.Errorf("client write: %w", werr)
				return
			}
		}
		_ = cs.CloseWrite()
		errCh <- nil
	}()
	go func() {
		got, rerr := io.ReadAll(cs)
		if rerr != nil {
			errCh <- fmt.Errorf("client read: %w", rerr)
			return
		}
		if !bytes.Equal(got, serverSend) {
			errCh <- fmt.Errorf("client received mismatch: len=%d want=%d", len(got), len(serverSend))
			return
		}
		errCh <- nil
	}()

	for i := 0; i < 4; i++ {
		select {
		case e := <-errCh:
			if e != nil {
				t.Fatal(e)
			}
		case <-time.After(8 * time.Second):
			t.Fatalf("full-duplex transfer deadlocked on small 16 KiB window (completed %d/4 goroutines)", i)
		}
	}

	_ = cs.Close()
	select {
	case <-legDone:
	case <-time.After(3 * time.Second):
		t.Fatal("client runSingleLeg did not terminate cleanly")
	}
	select {
	case <-serveDone:
	case <-time.After(3 * time.Second):
		t.Fatal("server serveAttachment did not terminate cleanly")
	}
	waitForCondition(t, 2*time.Second, "resumable session cleaned up from manager", func() bool {
		return mgr.ActiveCount() == 0
	})
}

func TestResumableSessionRXCtrlCNotBlockedByStalledTX(t *testing.T) {
	mgr := newResumableSessionManager()
	defer mgr.CloseAll()

	backendCli, backendSrv := newDuplexPipePair()
	defer backendCli.Close()
	defer backendSrv.Close()

	ownerPub := mustGenTestPubKey(t)
	sess, err := mgr.registerNew("ctrlc-sess", proto.StreamHostSSH, 0, ownerPub, "", "", backendSrv, nil)
	if err != nil {
		t.Fatalf("registerNew: %v", err)
	}

	c2sR, c2sW := io.Pipe()
	s2cR, s2cW := io.Pipe()
	defer c2sW.Close()
	defer s2cR.Close()

	// Block outbound Write once a 32 KiB ResumableFrameData frame starts writing (simulates stalled QUIC stream holding fw.mu).
	qs := newBlockingWriteQUICStream(c2sR, s2cW, resumableMaxFrameChunk)
	bs := NewBufferedStream(qs)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	serveDone := make(chan struct{})
	go func() {
		defer close(serveDone)
		sess.serveAttachment(ctx, bs, 0, false, proto.LinkDirect)
	}()

	s2cBR := bufio.NewReader(s2cR)
	var openResp proto.StreamOpenResponse
	if err := ReadJSONLine(s2cBR, maxControlHeaderBytes, &openResp); err != nil || !openResp.OK {
		t.Fatalf("openResp: %+v err=%v", openResp, err)
	}

	// Feed 32 KiB from backend so server TX enters and blocks inside WriteFrame(ResumableFrameData).
	bigChunk := bytes.Repeat([]byte("X"), resumableMaxFrameChunk)
	go func() {
		_, _ = backendCli.Write(bigChunk)
	}()

	select {
	case <-qs.writeStarted:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for server TX to block on 32 KiB write")
	}

	// While server TX is blocked mid-Write, send keystrokes + Ctrl-C (\x03) inbound!
	clientFW := NewPTYFrameWriter(c2sW)
	ctrlReceived := make(chan []byte, 1)
	go func() {
		buf := make([]byte, 4)
		_, rerr := io.ReadFull(backendCli, buf)
		if rerr == nil {
			ctrlReceived <- buf
		}
	}()

	if err := clientFW.WriteFrame(proto.ResumableFrameData, []byte("ab\x03\n")); err != nil {
		t.Fatalf("write Ctrl-C frame: %v", err)
	}
	select {
	case got := <-ctrlReceived:
		if string(got) != "ab\x03\n" {
			t.Fatalf("unexpected backend bytes: %q", got)
		}
	case <-time.After(500 * time.Millisecond):
		t.Fatal("inbound Ctrl-C stalled behind blocked outbound 32 KiB write!")
	}

	// Release outbound TX and verify the 32 KiB frame + coalesced ACK arrive cleanly.
	close(qs.releaseWrite)
	gotData := 0
	var gotAck uint64
	readDone := make(chan error, 1)
	go func() {
		for gotData < len(bigChunk) || gotAck < 4 {
			ft, payload, rerr := ReadPTYFrame(s2cBR)
			if rerr != nil {
				readDone <- rerr
				return
			}
			switch ft {
			case proto.ResumableFrameData:
				gotData += len(payload)
			case proto.ResumableFrameAck:
				if len(payload) >= 8 {
					gotAck = binary.BigEndian.Uint64(payload[:8])
				}
			}
		}
		readDone <- nil
	}()
	select {
	case rerr := <-readDone:
		if rerr != nil {
			t.Fatalf("drain after unblock: %v", rerr)
		}
	case <-time.After(2 * time.Second):
		t.Fatalf("timed out waiting for unblocked TX data/ACK (gotData=%d gotAck=%d)", gotData, gotAck)
	}

	_ = clientFW.WriteFrame(proto.ResumableFrameClose, nil)
	select {
	case <-serveDone:
	case <-time.After(2 * time.Second):
		t.Fatal("serveAttachment did not exit cleanly")
	}
}

func TestResumableSessionAckCoalescingDataPriorityAndWindowThreshold(t *testing.T) {
	if resumableRingCapacity != 1024*1024 {
		t.Fatalf("expected resumableRingCapacity=1MiB, got %d", resumableRingCapacity)
	}
	if got := resumableAckWindowThreshold(8 * 1024); got != 2*1024 {
		t.Fatalf("expected small ring ack threshold 2048, got %d", got)
	}
	if got := resumableAckWindowThreshold(resumableRingCapacity); got != resumableAckThreshold {
		t.Fatalf("expected default ring ack threshold %d, got %d", resumableAckThreshold, got)
	}

	mgr := newResumableSessionManager()
	defer mgr.CloseAll()

	backendCli, backendSrv := newDuplexPipePair()
	defer backendCli.Close()
	defer backendSrv.Close()

	// Drain backend inbound bytes asynchronously and track total.
	var backendGot atomic.Int64
	go func() {
		buf := make([]byte, 32*1024)
		for {
			n, err := backendCli.Read(buf)
			if n > 0 {
				backendGot.Add(int64(n))
			}
			if err != nil {
				return
			}
		}
	}()

	sess, err := mgr.registerNew("coal-sess", proto.StreamHostSSH, 0, mustGenTestPubKey(t), "", "", backendSrv, nil)
	if err != nil {
		t.Fatalf("registerNew: %v", err)
	}

	c2sR, c2sW := io.Pipe()
	s2cR, s2cW := io.Pipe()
	defer c2sW.Close()
	defer s2cR.Close()

	qs := newBlockingWriteQUICStream(c2sR, s2cW, 0)
	bs := NewBufferedStream(qs)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	serveDone := make(chan struct{})
	go func() {
		defer close(serveDone)
		sess.serveAttachment(ctx, bs, 0, false, proto.LinkDirect)
	}()

	s2cBR := bufio.NewReader(s2cR)
	var openResp proto.StreamOpenResponse
	if err := ReadJSONLine(s2cBR, maxControlHeaderBytes, &openResp); err != nil || !openResp.OK {
		t.Fatalf("openResp: %+v err=%v", openResp, err)
	}

	framesCh := make(chan resumableWireFrame, 128)
	go func() {
		for {
			ft, payload, rerr := ReadPTYFrame(s2cBR)
			if rerr != nil {
				return
			}
			cp := append([]byte(nil), payload...)
			framesCh <- resumableWireFrame{ft: ft, payload: cp, at: time.Now()}
		}
	}()

	clientFW := NewPTYFrameWriter(c2sW)

	// 1. Send 10 rapid 1-byte keystrokes: must coalesce into 1 (at most 2 under heavy -race jitter) ACKs instead of 10!
	for i := 0; i < 10; i++ {
		if err := clientFW.WriteFrame(proto.ResumableFrameData, []byte{'a' + byte(i)}); err != nil {
			t.Fatalf("write key %d: %v", i, err)
		}
	}
	var ackCount int
	var lastAck uint64
	deadline := time.After(2 * time.Second)
	for lastAck < 10 {
		select {
		case fr := <-framesCh:
			if fr.ft == proto.ResumableFrameAck && len(fr.payload) >= 8 {
				ackCount++
				lastAck = binary.BigEndian.Uint64(fr.payload[:8])
			}
		case <-deadline:
			t.Fatalf("timed out waiting for coalesced ack=10 (got lastAck=%d count=%d)", lastAck, ackCount)
		}
	}
	if ackCount > 2 {
		t.Fatalf("expected 10 rapid keystrokes coalesced into <=2 ACKs (typically 1), got %d ACKs", ackCount)
	}

	// 2. Send a small inbound frame AND immediately produce outbound backend data:
	//    outbound ResumableFrameData must go ahead of the non-urgent delayed ACK!
	if err := clientFW.WriteFrame(proto.ResumableFrameData, []byte("hi")); err != nil {
		t.Fatalf("write hi: %v", err)
	}
	if _, err := backendCli.Write([]byte("ECHO_FIRST")); err != nil {
		t.Fatalf("backend write: %v", err)
	}
	select {
	case first := <-framesCh:
		if first.ft != proto.ResumableFrameData || string(first.payload) != "ECHO_FIRST" {
			t.Fatalf("expected outbound Data prioritized ahead of non-urgent ACK, got ft=%d payload=%q", first.ft, first.payload)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for outbound Data frame")
	}
	// Drain delayed ACK for offset 12.
	for lastAck < 12 {
		select {
		case fr := <-framesCh:
			if fr.ft == proto.ResumableFrameAck && len(fr.payload) >= 8 {
				lastAck = binary.BigEndian.Uint64(fr.payload[:8])
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for delayed ack=12, got %d", lastAck)
		}
	}

	// 3. Urgent window threshold: sending resumableAckThreshold bytes triggers immediate ACK without waiting for full delay.
	bulk := bytes.Repeat([]byte("B"), resumableMaxFrameChunk)
	sent := uint64(12)
	start := time.Now()
	for sent < 12+resumableAckThreshold {
		if err := clientFW.WriteFrame(proto.ResumableFrameData, bulk); err != nil {
			t.Fatalf("write bulk: %v", err)
		}
		sent += uint64(len(bulk))
	}
	for lastAck < sent {
		select {
		case fr := <-framesCh:
			if fr.ft == proto.ResumableFrameAck && len(fr.payload) >= 8 {
				lastAck = binary.BigEndian.Uint64(fr.payload[:8])
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for urgent ack=%d, got %d", sent, lastAck)
		}
	}
	if elapsed := time.Since(start); elapsed > 500*time.Millisecond {
		t.Fatalf("urgent window-threshold ACK took too long: %v", elapsed)
	}

	_ = clientFW.WriteFrame(proto.ResumableFrameClose, nil)
	<-serveDone
}

func TestResumableClientStreamAckCoalescingDataPriorityAndWakeRace(t *testing.T) {
	c2sR, c2sW := io.Pipe()
	s2cR, s2cW := io.Pipe()
	defer c2sR.Close()
	defer s2cW.Close()

	qs := newBlockingWriteQUICStream(s2cR, c2sW, 0)
	leg := &trackedStream{BufferedStream: NewBufferedStream(qs)}

	dCtx, dCancel := context.WithCancel(context.Background())
	defer dCancel()
	cs := &ResumableClientStream{
		daemon:    &Daemon{ctx: dCtx},
		peerID:    "peer-b",
		sessionID: "rs-unit-1",
		txRing:    newSlidingByteRing(resumableRingCapacity),
		txWakeCh:  make(chan struct{}, 1),
		activeLeg: leg,
		closedCh:  make(chan struct{}),
		doneCh:    make(chan struct{}),
	}

	legDone := make(chan struct{})
	go func() {
		defer close(legDone)
		cs.runSingleLeg(leg, proto.StreamOpenResponse{OK: true, Resumable: true})
	}()

	srvFW := NewPTYFrameWriter(s2cW)
	srvFrames := make(chan resumableWireFrame, 128)
	go func() {
		br := bufio.NewReader(c2sR)
		for {
			ft, payload, err := ReadPTYFrame(br)
			if err != nil {
				return
			}
			srvFrames <- resumableWireFrame{ft: ft, payload: append([]byte(nil), payload...), at: time.Now()}
		}
	}()

	// 1. Rapidly receive & Read() 8 tiny frames: must coalesce into <=2 ACKs (typically 1), never 8!
	readBuf := make([]byte, 64)
	for i := 0; i < 8; i++ {
		if err := srvFW.WriteFrame(proto.ResumableFrameData, []byte{'x'}); err != nil {
			t.Fatalf("srv write %d: %v", i, err)
		}
		if _, err := io.ReadFull(cs, readBuf[:1]); err != nil {
			t.Fatalf("client Read %d: %v", i, err)
		}
	}
	var ackCount int
	var lastAck uint64
	for lastAck < 8 {
		select {
		case fr := <-srvFrames:
			if fr.ft == proto.ResumableFrameAck && len(fr.payload) >= 8 {
				ackCount++
				lastAck = binary.BigEndian.Uint64(fr.payload[:8])
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for client coalesced ack=8 (got %d count=%d)", lastAck, ackCount)
		}
	}
	if ackCount > 2 {
		t.Fatalf("expected 8 rapid client reads coalesced into <=2 ACKs, got %d", ackCount)
	}

	// 2. Small Read() + immediate Write(): outbound ResumableFrameData must beat non-urgent ACK.
	if err := srvFW.WriteFrame(proto.ResumableFrameData, []byte("ok")); err != nil {
		t.Fatalf("srv write ok: %v", err)
	}
	if _, err := io.ReadFull(cs, readBuf[:2]); err != nil {
		t.Fatalf("client Read ok: %v", err)
	}
	if _, err := cs.Write([]byte("KEYSTROKE")); err != nil {
		t.Fatalf("client Write: %v", err)
	}
	select {
	case fr := <-srvFrames:
		if fr.ft != proto.ResumableFrameData || string(fr.payload) != "KEYSTROKE" {
			t.Fatalf("expected client Data before delayed ACK, got ft=%d payload=%q", fr.ft, fr.payload)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for client KEYSTROKE frame")
	}
	for lastAck < 10 {
		select {
		case fr := <-srvFrames:
			if fr.ft == proto.ResumableFrameAck && len(fr.payload) >= 8 {
				lastAck = binary.BigEndian.Uint64(fr.payload[:8])
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for client ack=10 (got %d)", lastAck)
		}
	}

	// 3. Urgent window-threshold ACK after consuming >= resumableAckThreshold bytes.
	chunk := bytes.Repeat([]byte("D"), resumableMaxFrameChunk)
	go func() {
		_ = srvFW.WriteFrame(proto.ResumableFrameData, chunk)
		_ = srvFW.WriteFrame(proto.ResumableFrameData, chunk)
	}()
	sink := make([]byte, 2*len(chunk))
	if _, err := io.ReadFull(cs, sink); err != nil {
		t.Fatalf("client ReadFull bulk: %v", err)
	}
	wantAck := uint64(10 + len(sink))
	for lastAck < wantAck {
		select {
		case fr := <-srvFrames:
			if fr.ft == proto.ResumableFrameAck && len(fr.payload) >= 8 {
				lastAck = binary.BigEndian.Uint64(fr.payload[:8])
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for client urgent ack=%d (got %d)", wantAck, lastAck)
		}
	}

	// 4. Verify lazy readWakeCh deadline wakeup + clean Close teardown.
	_ = cs.SetReadDeadline(time.Now().Add(20 * time.Millisecond))
	if _, rerr := cs.Read(readBuf[:1]); !errors.Is(rerr, os.ErrDeadlineExceeded) {
		t.Fatalf("expected ErrDeadlineExceeded, got %v", rerr)
	}
	_ = cs.Close()
	select {
	case <-legDone:
	case <-time.After(2 * time.Second):
		t.Fatal("runSingleLeg did not exit after Close")
	}
}

func TestNativeSSHBulkPoolLaneAndInvalidateClassification(t *testing.T) {
	defReq := bulkPoolConnection(sshcore.ConnectionRequest{Host: "10.0.0.1"})
	if defReq.PoolLane != sshcore.PoolLaneBulk {
		t.Fatalf("expected default PoolLane=%q, got %q", sshcore.PoolLaneBulk, defReq.PoolLane)
	}
	customReq := bulkPoolConnection(sshcore.ConnectionRequest{Host: "10.0.0.1", PoolLane: sshcore.PoolLaneInteractive})
	if customReq.PoolLane != sshcore.PoolLaneInteractive {
		t.Fatalf("expected explicit PoolLane preserved, got %q", customReq.PoolLane)
	}

	noInvalidate := []error{
		nil,
		&ssh.OpenChannelError{Reason: ssh.Prohibited, Message: "open failed"},
		&ssh.OpenChannelError{Reason: ssh.ResourceShortage, Message: "MaxSessions exceeded"},
		fmt.Errorf("wrapped: %w", &ssh.OpenChannelError{Reason: ssh.ResourceShortage, Message: "no more sessions"}),
		errors.New("ssh: rejected: administratively prohibited (open failed)"),
		errors.New("ssh: command LC_ALL=C sh -s failed"),
		context.Canceled,
		context.DeadlineExceeded,
	}
	for _, err := range noInvalidate {
		if shouldInvalidateSSHPoolOnSessionError(nil, err) {
			t.Errorf("shouldInvalidateSSHPoolOnSessionError(%v) = true, want false", err)
		}
	}

	mustInvalidate := []error{
		io.EOF,
		io.ErrUnexpectedEOF,
		io.ErrClosedPipe,
		net.ErrClosed,
		&net.OpError{Op: "write", Net: "tcp", Err: errors.New("broken pipe")},
		errors.New("ssh: disconnect, reason 11: disconnected by user"),
		errors.New("write tcp: connection reset by peer"),
		errors.New("use of closed network connection"),
	}
	for _, err := range mustInvalidate {
		if !shouldInvalidateSSHPoolOnSessionError(nil, err) {
			t.Errorf("shouldInvalidateSSHPoolOnSessionError(%v) = false, want true", err)
		}
	}

	// An already-dead PooledClient (nil entry -> IsAlive() == false) must always invalidate on error.
	deadPC := &sshcore.PooledClient{}
	if !shouldInvalidateSSHPoolOnSessionError(deadPC, &ssh.OpenChannelError{Reason: ssh.Prohibited, Message: "open failed"}) {
		t.Fatal("expected dead PooledClient (!IsAlive) to return true")
	}
}
