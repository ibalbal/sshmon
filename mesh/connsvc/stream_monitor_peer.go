package connsvc

import (
	"context"
	"errors"
	"io"
	"strings"
	"sync/atomic"

	"sshmon/mesh/conn"
	"sshmon/mesh/proto"
)

func (s *Service) streamPeerMonitor(st *activeStream, ctx context.Context) error {
	peerID := st.ticket.session.target.PeerNodeID
	peer, err := s.openPeerMonitor(ctx, peerID)
	if err != nil {
		return err
	}
	var current atomic.Pointer[peerMonitorLeg]
	current.Store(peer)
	routeFor := func(leg *peerMonitorLeg) conn.RouteInfo {
		return s.peerRoute(peerID, leg.stream, leg.response)
	}
	route := routeFor(peer)
	defer func() {
		if peer != nil {
			_ = peer.stream.Close()
		}
	}()
	open := func(ctx context.Context) (conn.RouteInfo, error) {
		next, err := s.openPeerMonitor(ctx, peerID)
		if err != nil {
			return conn.RouteInfo{}, st.apiError(err)
		}
		current.Store(next)
		peer, route = next, routeFor(next)
		return route, nil
	}
	st.connected(nil, route, conn.SessionHooks{
		Probe: func(context.Context) (int, error) {
			if active := current.Load(); active != nil {
				return routeFor(active).RTTms, nil
			}
			return -1, nil
		},
		Reconnect: open,
	})
	for {
		if err := writeMonitorRoute(st.wire, route); err != nil {
			return err
		}
		migrated, err := s.relayPeerMonitor(ctx, peerID, peer.stream, func(line string) error {
			return emitMonitorLine(st.wire, line, st.output)
		})
		current.Store(nil)
		_ = peer.stream.Close()
		peer = nil
		if ctx.Err() != nil {
			return context.Cause(ctx)
		}
		var writeErr monitorWriteError
		if errors.As(err, &writeErr) || errors.Is(err, errMonitorLineLimit) {
			return err
		}
		if migrated && (err == nil || conn.ShouldRetry(err)) {
			if _, err = open(ctx); err == nil {
				st.updateRoute(route)
				continue
			}
		}
		if err == nil {
			err = io.ErrUnexpectedEOF
		}
		if err := st.reconnect(ctx, err); err != nil {
			return err
		}
	}
}

type peerMonitorLeg struct {
	stream   io.ReadWriteCloser
	response proto.StreamOpenResponse
}

func (s *Service) openPeerMonitor(ctx context.Context, peerID string) (*peerMonitorLeg, error) {
	if s.hooks.OpenPeerStream == nil {
		return nil, conn.ErrRouteUnavailable
	}
	peer, response, err := s.hooks.OpenPeerStream(ctx, peerID, proto.StreamOpenRequest{Kind: proto.StreamPeerMetrics})
	if err != nil {
		return nil, err
	}
	return &peerMonitorLeg{stream: peer, response: response}, nil
}

func (s *Service) relayPeerMonitor(ctx context.Context, peerID string, peer io.ReadWriteCloser, emit func(string) error) (bool, error) {
	var upgrade <-chan struct{}
	if s.hooks.WatchPeerStreamUpgrade != nil {
		var stop func()
		upgrade, stop = s.hooks.WatchPeerStreamUpgrade(peerID, peer)
		if stop != nil {
			defer stop()
		}
	}
	finished, migrated := make(chan struct{}), make(chan bool, 1)
	go func() {
		goingDirect := false
		select {
		case <-ctx.Done():
			_ = peer.Close()
		case <-upgrade:
			goingDirect = true
			_ = peer.Close()
		case <-finished:
		}
		migrated <- goingDirect
	}()
	err := scanBoundedStreamLines(peer, maxMonitorLineBytes, func(line string) error {
		if strings.HasPrefix(line, monitorPrefix) {
			return emit(line)
		}
		return nil
	})
	close(finished)
	return <-migrated, err
}
