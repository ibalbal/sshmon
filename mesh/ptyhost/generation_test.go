package ptyhost

import (
	"bytes"
	"encoding/json"
	"io"
	"sync"
	"testing"
	"time"

	"sshmon/mesh/proto"
)

type genChunk struct {
	gen  uint64
	data []byte
}

// deterministicGenHandle implements Handle, GenerationReader, and GenerationWriter
// with channel barriers (no sleeps or polling).
type deterministicGenHandle struct {
	chunks chan genChunk
	done   chan struct{}
	once   sync.Once

	mu             sync.Mutex
	activeGen      uint64
	written        map[uint64]*bytes.Buffer
	beforeWriteGen func(gen uint64)
}

func newDeterministicGenHandle() *deterministicGenHandle {
	return &deterministicGenHandle{
		chunks:    make(chan genChunk),
		done:      make(chan struct{}),
		activeGen: 1,
		written:   make(map[uint64]*bytes.Buffer),
	}
}

func (h *deterministicGenHandle) setActiveGen(gen uint64) {
	h.mu.Lock()
	h.activeGen = gen
	h.mu.Unlock()
}

func (h *deterministicGenHandle) writtenFor(gen uint64) string {
	h.mu.Lock()
	defer h.mu.Unlock()
	if b := h.written[gen]; b != nil {
		return b.String()
	}
	return ""
}

func (h *deterministicGenHandle) push(gen uint64, s string) bool {
	select {
	case h.chunks <- genChunk{gen: gen, data: []byte(s)}:
		return true
	case <-h.done:
		return false
	}
}

func (h *deterministicGenHandle) ReadGeneration(p []byte) (int, uint64, error) {
	select {
	case <-h.done:
		return 0, 0, io.EOF
	case ch := <-h.chunks:
		return copy(p, ch.data), ch.gen, nil
	}
}

func (h *deterministicGenHandle) Read(p []byte) (int, error) {
	n, _, err := h.ReadGeneration(p)
	return n, err
}

func (h *deterministicGenHandle) Write(p []byte) (int, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.writeLocked(h.activeGen, p)
}

func (h *deterministicGenHandle) setBeforeWriteGen(fn func(uint64)) {
	h.mu.Lock()
	h.beforeWriteGen = fn
	h.mu.Unlock()
}

func (h *deterministicGenHandle) WriteGeneration(p []byte, gen uint64) (int, error) {
	h.mu.Lock()
	hook := h.beforeWriteGen
	h.mu.Unlock()
	if hook != nil {
		hook(gen)
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.activeGen != gen {
		return 0, io.ErrClosedPipe
	}
	return h.writeLocked(gen, p)
}

func (h *deterministicGenHandle) writeLocked(gen uint64, p []byte) (int, error) {
	b := h.written[gen]
	if b == nil {
		b = new(bytes.Buffer)
		h.written[gen] = b
	}
	return b.Write(p)
}

func (*deterministicGenHandle) Resize(uint16, uint16) error      { return nil }
func (*deterministicGenHandle) RefreshSize(uint16, uint16) error { return nil }
func (h *deterministicGenHandle) Wait() int                      { <-h.done; return 0 }
func (h *deterministicGenHandle) Terminate()                     { h.once.Do(func() { close(h.done) }) }
func (h *deterministicGenHandle) Close() error                   { h.Terminate(); return nil }

func readOutputGenFrame(t *testing.T, c *ptyTestClient, wantGen, wantOffset uint64) {
	t.Helper()
	sawSize := false
	for {
		ft, payload := c.readFrameBounded(t, defaultTestTimeout)
		if ft != proto.PTYFrameControl {
			t.Fatalf("expected outputGeneration control, got ft=%d payload=%q", ft, payload)
		}
		var header struct {
			Type string `json:"type"`
		}
		if err := json.Unmarshal(payload, &header); err != nil {
			t.Fatalf("decode control %q: %v", payload, err)
		}
		if header.Type == proto.PTYControlOutputSize {
			if sawSize {
				t.Fatalf("duplicate outputSize before outputGeneration: %s", payload)
			}
			var size proto.PTYOutputSizePayload
			if err := json.Unmarshal(payload, &size); err != nil || size.AtOffset != wantOffset {
				t.Fatalf("outputSize before outputGeneration = %s (%v), want atOffset=%d", payload, err, wantOffset)
			}
			sawSize = true
			continue
		}
		// Presence is coalesced attachment state and can sit between the size
		// announcement and the generation of the next bytes.
		if header.Type == proto.PTYControlPresenceUpdate {
			continue
		}
		var msg proto.PTYOutputGenerationPayload
		if err := json.Unmarshal(payload, &msg); err != nil {
			t.Fatalf("decode outputGeneration %q: %v", payload, err)
		}
		if msg.ShellGeneration != wantGen || msg.AtOffset != wantOffset {
			t.Fatalf("outputGeneration = %+v, want gen=%d atOffset=%d", msg, wantGen, wantOffset)
		}
		return
	}
}

func readDataExactFrame(t *testing.T, c *ptyTestClient, want string) {
	t.Helper()
	ft, payload := c.readFrameBounded(t, defaultTestTimeout)
	if ft != proto.PTYFrameData || string(payload) != want {
		t.Fatalf("data frame = ft=%d %q, want %q", ft, payload, want)
	}
}

func readControlType(t *testing.T, c *ptyTestClient, wantType string) proto.PTYControlPayload {
	t.Helper()
	sawSize := false
	for {
		ft, payload := c.readFrameBounded(t, defaultTestTimeout)
		if ft != proto.PTYFrameControl {
			t.Fatalf("expected control %q, got ft=%d payload=%q", wantType, ft, payload)
		}
		var header struct {
			Type string `json:"type"`
		}
		if err := json.Unmarshal(payload, &header); err != nil {
			t.Fatalf("control = %s (%v), want type %q", payload, err, wantType)
		}
		if header.Type == proto.PTYControlOutputSize && wantType != proto.PTYControlOutputSize {
			if sawSize {
				t.Fatalf("duplicate outputSize while waiting for %q: %s", wantType, payload)
			}
			var size proto.PTYOutputSizePayload
			if err := json.Unmarshal(payload, &size); err != nil {
				t.Fatalf("invalid outputSize while waiting for %q: %s (%v)", wantType, payload, err)
			}
			sawSize = true
			continue
		}
		var ctrl proto.PTYControlPayload
		if err := json.Unmarshal(payload, &ctrl); err != nil {
			t.Fatalf("control = %s (%v), want type %q", payload, err, wantType)
		}
		if ctrl.Type != wantType {
			t.Fatalf("control = %s, want type %q", payload, wantType)
		}
		return ctrl
	}
}

func readPongBounded(t *testing.T, c *ptyTestClient) {
	t.Helper()
	sawSize := false
	for {
		ft, payload := c.readFrameBounded(t, defaultTestTimeout)
		if ft == proto.PTYFramePong {
			return
		}
		if ft == proto.PTYFrameControl && !sawSize {
			var size proto.PTYOutputSizePayload
			if json.Unmarshal(payload, &size) == nil {
				sawSize = true
				continue
			}
		}
		t.Fatalf("expected pong, got ft=%d payload=%q", ft, payload)
	}
}

func TestPTYOrderedHandoffPausedBetweenReadAndRingWrite(t *testing.T) {
	handle := newDeterministicGenHandle()
	m := NewHost(WithRingCapacity(4096), WithStarter(func(uint16, uint16, LaunchSpec) (Handle, error) {
		return handle, nil
	}))
	t.Cleanup(m.CloseAll)

	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "handoff", CreateOptions{})

	paused := make(chan struct{})
	release := make(chan struct{})
	releaseOnce := sync.OnceFunc(func() { close(release) })
	var pauseOnce sync.Once
	s.mu.Lock()
	s.afterRead = func(gen uint64) {
		if gen == 1 {
			pauseOnce.Do(func() {
				close(paused)
				select {
				case <-release:
				case <-handle.done:
				}
			})
		}
	}
	s.mu.Unlock()

	cli := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "c1"}, false)

	newPushed := make(chan struct{})
	pushOK := make(chan bool, 1)
	var pushStarted bool
	// LIFO cleanup: release barrier + terminate handle FIRST, then wait for any started push goroutine.
	t.Cleanup(func() {
		if pushStarted {
			waitSignal(t, newPushed, "gen 2 push goroutine cleanup")
		}
	})
	t.Cleanup(func() {
		releaseOnce()
		handle.Terminate()
	})

	// Old leg delivers bytes; readPTYLoop pauses right between Read returning and ring write.
	if !handle.push(1, "old-bytes") {
		t.Fatal("failed to push gen 1 chunk")
	}
	waitSignal(t, paused, "readPTYLoop pause before ring write")

	// Trigger shell replacement while old-leg bytes are still paused before entering the ring.
	route := proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, ObservedAt: time.Now().UTC()}
	nextGen, err := s.ReplaceShell(route)
	if err != nil || nextGen != 2 {
		t.Fatalf("ReplaceShell = %d, %v", nextGen, err)
	}
	handle.setActiveGen(2)

	// Concurrently try to push new-leg bytes; ordered handoff blocks them until old-leg bytes enter the ring.
	pushStarted = true
	go func() {
		defer close(newPushed)
		pushOK <- handle.push(2, "new-bytes")
	}()

	// Priority shellReplaced(2) + route arrive even while old-leg bytes have not entered the ring yet.
	if ctrl := readControlType(t, cli, proto.PTYControlShellReplaced); ctrl.ShellGeneration != 2 {
		t.Fatalf("shellReplaced = %+v", ctrl)
	}
	readControlType(t, cli, "route")

	// Unblock ring write: old-leg bytes MUST enter under gen 1 BEFORE new-leg bytes enter under gen 2.
	releaseOnce()
	waitSignal(t, newPushed, "gen 2 chunk push")
	if !<-pushOK {
		t.Fatal("failed to push gen 2 chunk")
	}

	readOutputGenFrame(t, cli, 1, 0)
	readDataExactFrame(t, cli, "old-bytes")
	readOutputGenFrame(t, cli, 2, uint64(len("old-bytes")))
	readDataExactFrame(t, cli, "new-bytes")

	// Fresh reattach from offset 0 observes the exact same generation boundaries.
	replay := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "c2", AttachMode: proto.PTYAttachObserve, ResumeOffset: 0,
	}, true)
	if replay.resp.ShellGeneration != 2 || replay.resp.CurrentOffset != uint64(len("old-bytes")+len("new-bytes")) {
		t.Fatalf("replay resp = %+v", replay.resp)
	}
	readControlType(t, replay, proto.PTYControlPresenceUpdate)
	readOutputGenFrame(t, replay, 1, 0)
	readDataExactFrame(t, replay, "old-bytes")
	readOutputGenFrame(t, replay, 2, uint64(len("old-bytes")))
	readDataExactFrame(t, replay, "new-bytes")
}

func TestPTYGenerationBacklogOfflineConsecutiveAndNoNewOutput(t *testing.T) {
	m, _, _, _ := newStubPTYManager(4096)
	defer m.CloseAll()
	caller := Caller{Local: true, DeviceName: "Mac"}
	route := proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, ObservedAt: time.Now().UTC()}

	// Consecutive replacements at offset 0 with no prior output retain only the last generation.
	sZero := createSession(t, m, caller, "zero-consec", CreateOptions{})
	if _, err := sZero.ReplaceShell(route); err != nil {
		t.Fatal(err)
	}
	if gen, err := sZero.ReplaceShell(route); err != nil || gen != 3 {
		t.Fatalf("zero ReplaceShell = %d, %v", gen, err)
	}
	sZero.bufferPTYOutputGen([]byte("first"), 3)
	cZero := attachTestClient(t, t.Context(), sZero, caller, proto.StreamOpenRequest{ClientInstanceID: "z1"}, true)
	readOutputGenFrame(t, cZero, 3, 0)
	readDataExactFrame(t, cZero, "first")
	detachClient(t, cZero)

	// Backlog before shell replacement + consecutive replacement at non-zero offset + no new output yet.
	s := createSession(t, m, caller, "gen-scenarios", CreateOptions{})
	online := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "online"}, false)
	defer online.conn.Close()

	s.bufferPTYOutputGen([]byte("backlog1"), 1)
	if _, err := s.ReplaceShell(route); err != nil {
		t.Fatal(err)
	}
	if gen, err := s.ReplaceShell(route); err != nil || gen != 3 {
		t.Fatalf("ReplaceShell = %d, %v", gen, err)
	}

	// Shell replaced with no new output yet: replay bytes [0,8) carry gen 1, no gen 3 outputGeneration yet.
	noNew := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "no-new", AttachMode: proto.PTYAttachObserve, ResumeOffset: 0,
	}, true)
	defer noNew.conn.Close()
	if noNew.resp.ShellGeneration != 3 || noNew.resp.CurrentOffset != 8 {
		t.Fatalf("noNew resp = %+v", noNew.resp)
	}
	readControlType(t, noNew, proto.PTYControlPresenceUpdate)
	readOutputGenFrame(t, noNew, 1, 0)
	readDataExactFrame(t, noNew, "backlog1")

	if err := noNew.fw.WritePing(); err != nil {
		t.Fatal(err)
	}
	readPongBounded(t, noNew)

	// Gen 3 outputs bytes; consecutive replacement retained only gen 3 at offset 8.
	s.bufferPTYOutputGen([]byte("gen3!"), 3)
	readOutputGenFrame(t, noNew, 3, 8)
	readDataExactFrame(t, noNew, "gen3!")

	// Offline reattach from offset 0 receives gen 1 [0,8) then gen 3 [8,13), never gen 2.
	offline := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{
		ClientInstanceID: "offline", AttachMode: proto.PTYAttachObserve, ResumeOffset: 0,
	}, true)
	defer offline.conn.Close()
	readControlType(t, offline, proto.PTYControlPresenceUpdate)
	readOutputGenFrame(t, offline, 1, 0)
	readDataExactFrame(t, offline, "backlog1")
	readOutputGenFrame(t, offline, 3, 8)
	readDataExactFrame(t, offline, "gen3!")

	s.mu.Lock()
	bounds := append([]outputGenBound(nil), s.activeGenBoundsLocked()...)
	s.mu.Unlock()
	if len(bounds) != 2 || bounds[0] != (outputGenBound{0, 1}) || bounds[1] != (outputGenBound{8, 3}) {
		t.Fatalf("unexpected genBounds = %+v", bounds)
	}
}

func TestPTYGenerationRingEvictionAndBoundsTrimming(t *testing.T) {
	m, _, _, _ := newStubPTYManager(12)
	defer m.CloseAll()
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "evict", CreateOptions{})
	route := proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, ObservedAt: time.Now().UTC()}

	s.bufferPTYOutputGen([]byte("111111"), 1) // [0, 6)
	if _, err := s.ReplaceShell(route); err != nil {
		t.Fatal(err)
	}
	s.bufferPTYOutputGen([]byte("222222"), 2) // [6, 12)
	if _, err := s.ReplaceShell(route); err != nil {
		t.Fatal(err)
	}
	s.bufferPTYOutputGen([]byte("333333"), 3) // [12, 18) -> evicts gen 1, baseOffset=6

	s.mu.Lock()
	bounds := append([]outputGenBound(nil), s.activeGenBoundsLocked()...)
	s.mu.Unlock()
	if len(bounds) != 2 || bounds[0] != (outputGenBound{6, 2}) || bounds[1] != (outputGenBound{12, 3}) {
		t.Fatalf("after eviction genBounds = %+v, want [{6 2} {12 3}]", bounds)
	}

	c1 := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "c1", ResumeOffset: 0}, true)
	if c1.resp.BaseOffset != 6 || c1.resp.CurrentOffset != 18 || c1.resp.ShellGeneration != 3 {
		t.Fatalf("evicted attach resp = %+v", c1.resp)
	}
	readOutputGenFrame(t, c1, 2, 6)
	readDataExactFrame(t, c1, "222222")
	readOutputGenFrame(t, c1, 3, 12)
	readDataExactFrame(t, c1, "333333")
	detachClient(t, c1)

	// Full-ring overwrite in a single write trims all earlier boundaries.
	if _, err := s.ReplaceShell(route); err != nil {
		t.Fatal(err)
	}
	s.bufferPTYOutputGen([]byte("444444444444"), 4) // [18, 30)
	s.mu.Lock()
	bounds = append([]outputGenBound(nil), s.activeGenBoundsLocked()...)
	s.mu.Unlock()
	if len(bounds) != 1 || bounds[0] != (outputGenBound{18, 4}) {
		t.Fatalf("after full overwrite genBounds = %+v, want [{18 4}]", bounds)
	}
	c2 := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "c2", ResumeOffset: 0}, true)
	readOutputGenFrame(t, c2, 4, 18)
	readDataExactFrame(t, c2, "444444444444")
}

func TestPTYGenerationBoundsHeadIndexAndPeriodicCompaction(t *testing.T) {
	m, _, _, _ := newStubPTYManager(16)
	t.Cleanup(m.CloseAll)
	caller := Caller{Local: true, DeviceName: "Mac"}
	s := createSession(t, m, caller, "compact", CreateOptions{})
	route := proto.RouteInfo{Kind: proto.RouteDirect, Engine: proto.EngineSSHCore, ObservedAt: time.Now().UTC()}

	sawNonZeroHead := false
	sawCompacted := false
	for i := uint64(1); i <= 80; i++ {
		if i > 1 {
			if _, err := s.ReplaceShell(route); err != nil {
				t.Fatal(err)
			}
		}
		s.bufferPTYOutputGen([]byte("abcd"), i) // 4 bytes per gen; ring holds 4 gens (16 B)
		s.mu.Lock()
		head := s.genBoundHead
		active := append([]outputGenBound(nil), s.activeGenBoundsLocked()...)
		s.mu.Unlock()
		if head > 0 {
			sawNonZeroHead = true
		}
		if sawNonZeroHead && head == 0 {
			sawCompacted = true
		}
		wantActive := min(int(i), 4)
		if len(active) != wantActive {
			t.Fatalf("iter %d active bounds len = %d, want %d (%+v)", i, len(active), wantActive, active)
		}
	}
	if !sawNonZeroHead || !sawCompacted {
		t.Fatalf("expected head-index advance and periodic compaction, sawNonZeroHead=%v sawCompacted=%v", sawNonZeroHead, sawCompacted)
	}
	s.mu.Lock()
	if cap(s.genBounds) > 64 {
		t.Fatalf("genBounds backing capacity grew unbounded: cap=%d len=%d head=%d", cap(s.genBounds), len(s.genBounds), s.genBoundHead)
	}
	s.mu.Unlock()

	cli := attachTestClient(t, t.Context(), s, caller, proto.StreamOpenRequest{ClientInstanceID: "c1", ResumeOffset: 0}, true)
	for g := uint64(77); g <= 80; g++ {
		readOutputGenFrame(t, cli, g, (g-1)*4)
		readDataExactFrame(t, cli, "abcd")
	}
}
