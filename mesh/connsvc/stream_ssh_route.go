package connsvc

import (
	"context"
	"slices"

	"sshmon/mesh/proto"
	"sshmon/mesh/sshcore"
)

// watchSSHRoute reports path changes of a live Mesh transport without replacing
// the SSH session. The caller stops it before tearing down the current SSH leg.
func (st *activeStream) watchSSHRoute(
	ctx context.Context,
	pc *sshcore.PooledClient,
	initial proto.RouteInfo,
	write func(proto.RouteInfo) error,
) func() {
	return watchSSHPath(ctx, st.service, st.ticket.session, pc, initial, func(next proto.RouteInfo) error {
		if write != nil {
			if err := write(next); err != nil {
				return err
			}
		}
		st.updateRoute(next)
		return nil
	})
}
func watchSSHPath(ctx context.Context, s *Service, entry *session, pc *sshcore.PooledClient, initial proto.RouteInfo, write func(proto.RouteInfo) error) func() {
	observed, changed := pc.ObserveMeshRoute()
	if changed == nil {
		return func() {}
	}
	ctx, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	go func() {
		defer close(done)
		route := initial
		for {
			if ctx.Err() != nil {
				return
			}
			if observed.Kind != "" {
				next := observedSSHRoute(s, entry, pc, observed)
				if !sameSSHPath(route, next) {
					next.RTTms = observed.RTTms
					if write(next) != nil {
						return
					}
					route = next
				}
			}
			select {
			case <-ctx.Done():
				return
			case <-pc.Done():
				return
			case <-changed:
				observed, changed = pc.ObserveMeshRoute()
			}
		}
	}()
	return func() {
		cancel()
		<-done
	}
}

func sameSSHPath(a, b proto.RouteInfo) bool {
	return a.Kind == b.Kind && a.Engine == b.Engine && a.BypassTUN == b.BypassTUN &&
		a.Interface == b.Interface && a.PeerService == b.PeerService && slices.Equal(a.Via, b.Via)
}
