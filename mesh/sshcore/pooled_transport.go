package sshcore

import (
	"context"
	"net"
	"time"

	"sshmon/mesh/proto"
)

// ProbeRTT measures a keepalive round trip on this pooled transport. Concurrent
// probes for the same transport share the same SSH request.
func (pc *PooledClient) ProbeRTT(ctx context.Context, timeout time.Duration) (int, error) {
	if !pc.IsAlive() {
		return -1, net.ErrClosed
	}
	ms, _, err := pc.entry.probeAlive(ctx, timeout)
	return int(ms), err
}

// BoundInterface reports the actual first-hop socket binding, including when
// the target connection uses one or more pooled jump hosts.
func (pc *PooledClient) BoundInterface() (string, bool) {
	if pc == nil || pc.entry == nil {
		return "", false
	}
	return pc.entry.dialed.boundInterface()
}

func (d *dialedSSH) boundInterface() (string, bool) {
	if d == nil {
		return "", false
	}
	if bound, ok := d.rawConn.(interface{ BoundInterface() (string, bool) }); ok {
		return bound.BoundInterface()
	}
	if d.jumpPooled != nil {
		return d.jumpPooled.BoundInterface()
	}
	return d.jumpStandalone.boundInterface()
}

// ObserveMeshRoute returns the actual Mesh route and a channel closed when its
// transport leg changes. The channel is nil for non-resumable transports.
func (pc *PooledClient) ObserveMeshRoute() (proto.RouteInfo, <-chan struct{}) {
	if pc == nil || pc.entry == nil {
		return proto.RouteInfo{}, nil
	}
	return pc.entry.dialed.observeMeshRoute()
}

func (d *dialedSSH) observeMeshRoute() (proto.RouteInfo, <-chan struct{}) {
	if d == nil {
		return proto.RouteInfo{}, nil
	}
	if provider, ok := d.rawConn.(interface {
		ObserveMeshRoute() (proto.RouteInfo, <-chan struct{})
	}); ok {
		return provider.ObserveMeshRoute()
	}
	if d.jumpPooled != nil {
		return d.jumpPooled.ObserveMeshRoute()
	}
	return d.jumpStandalone.observeMeshRoute()
}
