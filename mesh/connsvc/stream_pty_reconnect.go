package connsvc

import (
	"context"
	"errors"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func (s *Service) streamSSHPTY(st *activeStream) (*int, error) {
	opts := ptyOptions(st.ticket.request.PTY)
	if opts.Resume != nil {
		return nil, sessionNotFound()
	}
	bridge := newSSHPTYBridge(st.ctx, st.wire, opts, st.output)
	defer bridge.stop()

	openLeg := func(ctx context.Context) (*sshPTYLeg, proto.RouteInfo, error) {
		pc, route, err := st.acquireSSH(ctx)
		if err != nil {
			return nil, proto.RouteInfo{}, err
		}
		size := bridge.size.Load()
		opts.Cols, opts.Rows = int(size>>16), int(uint16(size))
		leg, err := openSSHPTYLeg(ctx, pc, opts)
		if err != nil {
			return nil, proto.RouteInfo{}, st.apiError(err)
		}
		return leg, route, nil
	}

	leg, route, err := openLeg(bridge.ctx)
	if err != nil {
		return nil, bridge.result(err)
	}
	hooks := conn.SessionHooks{Reconnect: func(ctx context.Context) (proto.RouteInfo, error) {
		var err error
		leg, route, err = openLeg(ctx)
		if err == nil {
			st.bindSSH(leg.pc)
		}
		return route, err
	}}
	defer func() {
		if leg != nil {
			leg.close()
		}
	}()
	st.connected(leg.pc, route, hooks)
	if err := writePTYStart(bridge.writer, "", false, route); err != nil {
		return nil, err
	}
	bridge.ready.Store(true)

	for {
		stopRoute := st.watchSSHRoute(bridge.ctx, leg.pc, route, func(route proto.RouteInfo) error {
			return writePTYRoute(bridge.writer, route)
		})
		code, err := bridge.runLeg(leg)
		stopRoute()
		if bridge.ctx.Err() != nil {
			return nil, bridge.result(err)
		}
		if err == nil {
			leg.close()
			leg = nil
			bridge.stop()
			_ = st.writePTYExit(bridge.writer, code)
			return &code, nil
		}
		st.bindSSH(nil)
		if shouldInvalidateSSHPoolOnSessionError(leg.pc, err) {
			leg.pc.Invalidate()
		}
		leg.close()
		leg = nil

		if err := st.reconnect(bridge.ctx, err); err != nil {
			return nil, bridge.result(err)
		}
		if err := writePTYRoute(bridge.writer, route); err != nil {
			return nil, err
		}
	}
}

func (b *sshPTYBridge) result(err error) error {
	switch cause := context.Cause(b.ctx); {
	case errors.Is(cause, errPTYClientDone):
		return nil
	case cause != nil:
		return cause
	default:
		return err
	}
}
