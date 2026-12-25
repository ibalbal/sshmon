package connsvc

import (
	"encoding/json"
	"errors"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func (b *peerPTYBridge) recordInitialOpen(shellGen uint64, control proto.PTYControlState) {
	b.mu.Lock()
	b.initialShellGen = shellGen
	b.knownShellGen = shellGen
	b.ackedShellGen = shellGen
	b.setControlLocked(control.Role, control.ControlLease)
	b.mu.Unlock()
}

func (b *peerPTYBridge) recordReattachOpen(shellGen uint64, control proto.PTYControlState) {
	b.mu.Lock()
	if shellGen > b.knownShellGen {
		b.knownShellGen = shellGen
	}
	b.setControlLocked(control.Role, control.ControlLease)
	b.mu.Unlock()
}

func (b *peerPTYBridge) setControlLocked(role, lease string) {
	switch role {
	case proto.PTYRoleController:
		b.role = proto.PTYRoleController
		b.controlLease = lease
	case proto.PTYRoleObserver:
		b.role = proto.PTYRoleObserver
		b.controlLease = ""
	}
}

func (b *peerPTYBridge) observePeerControl(leg *peerPTYLeg, payload []byte) {
	var header struct {
		Type string `json:"type"`
	}
	if json.Unmarshal(payload, &header) != nil {
		return
	}
	switch header.Type {
	case proto.PTYControlShellReplaced:
		var ctrl proto.PTYControlPayload
		if json.Unmarshal(payload, &ctrl) == nil && ctrl.ShellGeneration > 0 {
			b.observeShellGeneration(leg, ctrl.ShellGeneration)
		}
	case proto.PTYControlPresenceUpdate:
		var ctrl proto.PTYControlPayload
		if json.Unmarshal(payload, &ctrl) == nil {
			b.mu.Lock()
			b.setControlLocked(ctrl.YourRole, ctrl.ControlLease)
			b.mu.Unlock()
		}
	case proto.PTYControlDenied:
		// Ordinary write control_denied never clears a pending close request;
		// only update role (and clear lease if demoted to observer).
		var ctrl proto.PTYControlPayload
		if json.Unmarshal(payload, &ctrl) == nil && ctrl.YourRole == proto.PTYRoleObserver {
			b.mu.Lock()
			b.setControlLocked(proto.PTYRoleObserver, "")
			b.mu.Unlock()
		}
	case proto.PTYControlCloseDenied:
		var denied proto.PTYCloseDeniedPayload
		if json.Unmarshal(payload, &denied) == nil {
			b.mu.Lock()
			if b.pendingCloseID == denied.RequestID {
				b.pendingCloseID = ""
			}
			b.mu.Unlock()
		}
	}
}

func (b *peerPTYBridge) observeShellGeneration(leg *peerPTYLeg, gen uint64) {
	if gen == 0 {
		return
	}
	for cur := leg.shellGen.Load(); gen > cur; cur = leg.shellGen.Load() {
		if leg.shellGen.CompareAndSwap(cur, gen) {
			break
		}
	}
	b.mu.Lock()
	if gen > b.knownShellGen {
		b.knownShellGen = gen
	}
	b.mu.Unlock()
}

func (b *peerPTYBridge) observeRole(role string) {
	if role != proto.PTYRoleController && role != proto.PTYRoleObserver {
		return
	}
	b.mu.Lock()
	if role == proto.PTYRoleObserver {
		b.setControlLocked(proto.PTYRoleObserver, "")
	} else {
		b.role = role
	}
	b.mu.Unlock()
}

func (b *peerPTYBridge) setLeg(leg *peerPTYLeg) {
	b.mu.Lock()
	b.leg = leg
	b.mu.Unlock()
	select {
	case b.changed <- struct{}{}:
	default:
	}
}

func (b *peerPTYBridge) acquireLeg() *peerPTYLeg {
	return b.acquireLegWithNotify(nil)
}

func (b *peerPTYBridge) acquireLegWithNotify(onWait func()) *peerPTYLeg {
	notified := false
	for b.ctx.Err() == nil {
		if leg := b.tryAcquireLeg(); leg != nil {
			return leg
		}
		if onWait != nil && !notified {
			notified = true
			onWait()
		}
		select {
		case <-b.ctx.Done():
			return nil
		case <-b.changed:
		}
	}
	return nil
}

func (b *peerPTYBridge) tryAcquireLeg() *peerPTYLeg {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.leg != nil {
		b.leg.writes.Add(1)
	}
	return b.leg
}

func (b *peerPTYBridge) readInput(done chan<- struct{}) {
	defer close(done)
	err := readPeerPTYInput(b.st.wire, b.sendInput)
	if err != nil {
		b.cancel(err)
	}
}

func (b *peerPTYBridge) sendInput(kind byte, payload []byte) (bool, error) {
	switch kind {
	case proto.PTYFrameDetach:
		return b.sendDetach()
	case proto.PTYFrameResize:
		var size proto.PTYResizePayload
		if json.Unmarshal(payload, &size) == nil && size.Cols >= 2 && size.Rows >= 1 {
			b.size.Store(uint32(size.Cols)<<16 | uint32(size.Rows))
		}
	case proto.PTYFrameControl:
		if !b.prepareClientControl(payload) {
			return true, nil
		}
	case proto.PTYFrameData:
		return b.sendData(payload)
	case proto.PTYFrameClose:
		return b.sendClose(payload)
	}
	return b.forwardFrame(kind, payload)
}

func (b *peerPTYBridge) sendClose(payload []byte) (bool, error) {
	if len(payload) == 0 {
		err := invalidRequest("invalid PTY close request payload")
		b.cancel(err)
		return false, err
	}
	var req proto.PTYCloseRequestPayload
	if err := json.Unmarshal(payload, &req); err != nil {
		err := invalidRequest("invalid PTY close request payload")
		b.cancel(err)
		return false, err
	}
	b.mu.Lock()
	if b.pendingCloseID == "" {
		b.pendingCloseID = req.RequestID
	}
	b.mu.Unlock()
	leg := b.acquireLeg()
	if leg == nil {
		return false, nil
	}
	defer leg.writes.Done()
	if err := leg.writer.WriteFrame(proto.PTYFrameClose, payload); err != nil {
		if errors.Is(err, ErrPeerPTYInputStopped) {
			return false, nil
		}
		var api conn.APIError
		if !errors.As(err, &api) {
			err = conn.APIError{Code: conn.ErrCodeUnreachable, Stage: conn.StageChannel, Message: "peer PTY close request write failed"}
		}
		b.cancel(err)
		return false, err
	}
	return true, nil
}

func (b *peerPTYBridge) sendDetach() (bool, error) {
	if leg := b.tryAcquireLeg(); leg != nil {
		defer leg.writes.Done()
		err := writePeerPTYDetach(leg)
		if errors.Is(err, ErrPeerPTYInputStopped) {
			// Drain the output for a final denial. A normal FIN still
			// completes this detach without opening another leg.
			b.terminal.Store(true)
			return false, nil
		}
		if err != nil && !conn.ShouldRetry(err) {
			b.cancel(err)
			return false, err
		}
	}
	b.terminal.Store(true)
	b.cancel(nil)
	return false, nil
}

// prepareClientControl inspects inbound client control frames before forwarding.
// It returns false when an invalid or unannounced ackShellGeneration must be dropped.
func (b *peerPTYBridge) prepareClientControl(payload []byte) bool {
	var header struct {
		Type string `json:"type"`
	}
	if json.Unmarshal(payload, &header) != nil {
		return true
	}
	switch header.Type {
	case proto.PTYControlAckShellGeneration:
		var ack proto.PTYAckShellGenerationPayload
		if json.Unmarshal(payload, &ack) != nil {
			return false
		}
		b.mu.Lock()
		allowed := b.knownShellGen > 0 && ack.ShellGeneration > b.ackedShellGen && ack.ShellGeneration <= b.knownShellGen
		if allowed {
			b.ackedShellGen = ack.ShellGeneration
		}
		b.mu.Unlock()
		return allowed
	case proto.PTYControlReleaseControl:
		b.observeRole(proto.PTYRoleObserver)
		return true
	default:
		return true
	}
}

func (b *peerPTYBridge) snapshotInputGen() (ackedGen uint64, opened bool) {
	b.mu.Lock()
	ackedGen = b.ackedShellGen
	opened = b.initialShellGen > 0
	b.mu.Unlock()
	return ackedGen, opened
}

func (b *peerPTYBridge) canWriteDataOnLeg(leg *peerPTYLeg, acceptedGen uint64, opened bool) bool {
	legGen := leg.shellGen.Load()
	b.mu.Lock()
	defer b.mu.Unlock()
	if !opened {
		return legGen > 0 && legGen == b.initialShellGen && b.ackedShellGen >= legGen
	}
	return acceptedGen > 0 && legGen > 0 && acceptedGen == legGen && b.ackedShellGen >= legGen
}

func (b *peerPTYBridge) sendData(payload []byte) (bool, error) {
	if len(payload) == 0 {
		return true, nil
	}
	acceptedGen, opened := b.snapshotInputGen()
	var onWait func()
	if hook := b.st.service.onPeerInputWaitingLeg; hook != nil {
		onWait = func() { hook(acceptedGen, opened) }
	}
	leg := b.acquireLegWithNotify(onWait)
	if leg == nil {
		return false, nil
	}
	if !b.canWriteDataOnLeg(leg, acceptedGen, opened) {
		leg.writes.Done()
		if err := b.writer.WriteControlJSON(proto.PTYControlPayload{
			Type:  proto.PTYControlInputDropped,
			Bytes: len(payload),
		}); err != nil {
			b.cancel(err)
			return false, err
		}
		return true, nil
	}
	defer leg.writes.Done()
	if err := leg.writer.WriteFrame(proto.PTYFrameData, payload); err != nil {
		if errors.Is(err, ErrPeerPTYInputStopped) {
			return false, nil
		}
		if !conn.ShouldRetry(err) {
			b.cancel(err)
			return false, err
		}
		interruptPeerPTYRead(leg.stream)
		return true, nil // The write outcome is unknown, so never replay stdin across legs.
	}
	return true, nil
}

func (b *peerPTYBridge) forwardFrame(kind byte, payload []byte) (bool, error) {
	leg := b.acquireLeg()
	if leg == nil {
		return false, nil
	}
	defer leg.writes.Done()
	if err := leg.writer.WriteFrame(kind, payload); err != nil {
		if errors.Is(err, ErrPeerPTYInputStopped) {
			return false, nil
		}
		if !conn.ShouldRetry(err) {
			b.cancel(err)
			return false, err
		}
		interruptPeerPTYRead(leg.stream)
		return true, nil
	}
	return true, nil
}
