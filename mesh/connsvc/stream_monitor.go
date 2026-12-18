package connsvc

import (
	"context"
	"errors"
	"io"
	"net"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func (s *Service) streamMonitor(st *activeStream) (*int, error) {
	options := conn.MonitorTicketOptions{}
	if st.ticket.monitor != nil {
		options = *st.ticket.monitor
	}
	ctrl := readMonitorControls(st.ctx, st.wire, options.DetailInitiallyActive)
	defer ctrl.cancel(nil)
	stopWrites := context.AfterFunc(ctrl.ctx, st.limitMonitorWrites)
	defer stopWrites()
	var exit *int
	var err error
	if st.ticket.session.plan.Candidates[0].Engine == proto.EngineNetd {
		err = s.streamPeerMonitor(st, ctrl.ctx)
	} else {
		exit, err = streamRemoteMonitor(st, ctrl, options)
	}
	if cause := context.Cause(ctrl.ctx); cause != nil {
		if errors.Is(cause, context.Canceled) {
			return nil, nil
		}
		return nil, cause
	}
	if err == nil {
		// The basic collector is expected to run until the client closes.
		err = io.ErrUnexpectedEOF
	}
	return exit, err
}

func (st *activeStream) limitMonitorWrites() {
	st.monitorWriteOnce.Do(func() { _ = st.wire.SetWriteDeadline(time.Now().Add(monitorEndWriteBudget)) })
}

func (st *activeStream) writeMonitorEnd(err error) {
	if err == nil || st.adminClosed() {
		return
	}
	st.limitMonitorWrites()
	_ = writeMonitorMessage(st.wire, conn.MonitorErrorMessage{Kind: conn.MonitorKindError, Error: st.apiError(err)})
}

func streamRemoteMonitor(st *activeStream, ctrl *monitorControls, options conn.MonitorTicketOptions) (*int, error) {
	basic, slow := monitorScripts(options)
	if basic == "" {
		return nil, invalidRequest("monitor script is empty")
	}
	leg, route, err := st.openRemote(ctrl.ctx, false)
	if err != nil {
		return nil, err
	}
	defer func() { leg.close() }()
	var hooks conn.SessionHooks
	if leg.pc != nil {
		entry := st.ticket.session
		entry.business.recoveryState = func(state conn.SessionState, api *conn.APIError) {
			st.service.lifecycle.PublishState(conn.StateEvent{SessionID: entry.id, State: state, Error: api})
		}
		hooks.Reconnect = func(ctx context.Context) (conn.RouteInfo, error) {
			next, nextRoute, err := st.openRemote(ctx, false)
			if err != nil {
				return conn.RouteInfo{}, st.apiError(err)
			}
			if ctx.Err() != nil {
				next.close()
				return conn.RouteInfo{}, ctx.Err()
			}
			leg, route = next, nextRoute
			st.bindSSH(next.pc)
			return nextRoute, nil
		}
	}
	leg.connect(st, route, hooks)
	for {
		if err := writeMonitorRoute(st.wire, route); err != nil {
			return nil, err
		}
		exit, err := relayMonitorLeg(st, ctrl, leg, basic, slow, route)
		disconnected := monitorTransportLost(leg, err)
		st.bindSSH(nil)
		leg.close()
		leg = nil
		if ctrl.ctx.Err() != nil {
			return nil, context.Cause(ctrl.ctx)
		}
		if !disconnected {
			return exit, err
		}
		if err := st.reconnect(ctrl.ctx, io.ErrUnexpectedEOF); err != nil {
			return nil, err
		}
	}
}

func monitorTransportLost(leg *remoteLeg, err error) bool {
	var missingExit *ssh.ExitMissingError
	var wireError monitorWriteError
	return leg.pc != nil && !errors.As(err, &wireError) && !errors.Is(err, errMonitorControl) &&
		(!leg.pc.IsAlive() || errors.As(err, &missingExit))
}

func relayMonitorLeg(st *activeStream, ctrl *monitorControls, leg *remoteLeg, basic, slow string, route conn.RouteInfo) (*int, error) {
	ctx, cancel := context.WithCancel(ctrl.ctx)
	updates := make(chan conn.RouteInfo)
	stopRoute := st.watchSSHRoute(ctx, leg.pc, route, func(route proto.RouteInfo) error {
		select {
		case updates <- route:
			return nil
		case <-ctx.Done():
			return ctx.Err()
		}
	})
	defer stopRoute()
	defer cancel()
	return relayMonitor(ctrl, st.wire, leg, basic, slow, st.output, updates)
}

func monitorScripts(opts conn.MonitorTicketOptions) (basic, slow string) {
	basic = strings.TrimSpace(opts.BasicScript)
	if basic == "" {
		basic = strings.TrimSpace(opts.Script)
	}
	return basic, strings.TrimSpace(opts.SlowScript)
}

func relayMonitor(ctrl *monitorControls, wire net.Conn, leg *remoteLeg, basicScript, slowScript string, onOutput func(), routes <-chan conn.RouteInfo) (*int, error) {
	ctx := ctrl.ctx
	basic, finishBasic := collectorLines(ctx, leg.process, basicScript)
	defer finishBasic()
	var slow <-chan monitorLine
	stopSlow := func() {}
	defer func() { stopSlow() }()
	applyDetail := func() {
		if ctrl.detail.Load() && slowScript != "" {
			if slow != nil {
				return
			}
			collector, err := leg.open(ctx, false)
			if err == nil {
				slow, stopSlow = collectorLines(ctx, collector, slowScript)
			}
		} else if slow != nil {
			stopSlow()
			slow, stopSlow = nil, func() {}
		}
	}
	applyDetail()
	for {
		select {
		case <-ctx.Done():
			return nil, context.Cause(ctx)
		case <-ctrl.changed:
			applyDetail()
		case route := <-routes:
			if err := writeMonitorRoute(wire, route); err != nil {
				return nil, err
			}
		case line := <-basic:
			if line.finished {
				return line.exit, line.err
			}
			if err := emitMonitorLine(wire, line.text, onOutput); err != nil {
				return nil, err
			}
		case line := <-slow:
			if line.finished {
				var classified conn.APIError
				if errors.Is(line.err, errMonitorControl) || (line.exit != nil && errors.As(line.err, &classified)) {
					return line.exit, line.err
				}
				stopSlow()
				slow, stopSlow = nil, func() {}
			} else if err := emitMonitorLine(wire, line.text, onOutput); err != nil {
				return nil, err
			}
		}
	}
}
