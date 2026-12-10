package netd

import (
	"crypto/ed25519"
	"slices"
	"sync"

	"sshmon/mesh/proto"
)

type inboundPeerStream struct {
	key        [ed25519.PublicKeySize]byte
	kind       proto.StreamKind
	remotePort int
	deny       func(proto.PeerDenial)
}

type inboundDenial struct {
	deny   func(proto.PeerDenial)
	detail proto.PeerDenial
}

func dispatchInboundDenials(denials []inboundDenial) {
	var pending sync.WaitGroup
	for _, item := range denials {
		if item.deny == nil {
			continue
		}
		pending.Add(1)
		go func(item inboundDenial) {
			defer pending.Done()
			item.deny(item.detail)
		}(item)
	}
	pending.Wait()
}

func (d *Daemon) registerInboundPeerStream(pub ed25519.PublicKey, req proto.StreamOpenRequest, deny func(proto.PeerDenial)) (uint64, error) {
	if len(pub) != ed25519.PublicKeySize {
		return 0, proto.PeerDenial{DenyReason: proto.DenyUnidentified}
	}
	key := [ed25519.PublicKeySize]byte(pub)
	d.stateMu.Lock()
	defer d.stateMu.Unlock()
	if d.isRemovedPeerKeyLocked(key) {
		return 0, proto.PeerDenial{DenyReason: proto.DenyDeviceRemoved}
	}
	if err := d.checkSelfPolicyForStream(d.identity.SelfPolicy, req.Kind); err != nil {
		return 0, proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
	}
	if d.inboundPeerStreams == nil {
		d.inboundPeerStreams = make(map[uint64]inboundPeerStream)
	}
	d.nextInboundPeerStreamID++
	id := d.nextInboundPeerStreamID
	d.inboundPeerStreams[id] = inboundPeerStream{key: key, kind: req.Kind, remotePort: int(req.RemotePort), deny: deny}
	return id, nil
}

func (d *Daemon) unregisterInboundPeerStream(id uint64) {
	d.stateMu.Lock()
	delete(d.inboundPeerStreams, id)
	d.stateMu.Unlock()
}

func (d *Daemon) disallowedInboundStreamsLocked(previous, policy proto.NodeSelfPolicy) []inboundDenial {
	var denials []inboundDenial
	for id, stream := range d.inboundPeerStreams {
		invalidSSHPort := stream.kind == proto.StreamHostSSH && previous.EffectiveHostSSHPort() != policy.EffectiveHostSSHPort()
		invalidLocalPort := stream.kind == proto.StreamLocalPort && !slices.Contains(policy.LocalForwardPorts, stream.remotePort)
		if invalidSSHPort || invalidLocalPort || d.checkSelfPolicyForStream(policy, stream.kind) != nil {
			denials = append(denials, inboundDenial{stream.deny, proto.PeerDenial{DenyReason: proto.DenyNotPermitted}})
			delete(d.inboundPeerStreams, id)
		}
	}
	return denials
}

func (d *Daemon) terminateDisallowedBackends(previous, policy proto.NodeSelfPolicy) {
	if !policy.AllowHostPTY && d.ptyManager != nil {
		d.ptyManager.CloseAll()
	}
	m := d.resumableManager
	if m == nil {
		return
	}
	if previous.AllowHostSSH && (!policy.AllowHostSSH || previous.EffectiveHostSSHPort() != policy.EffectiveHostSSHPort()) {
		m.TerminateByKind(proto.StreamHostSSH)
	}
	if previous.AllowLocalForwards && !policy.AllowLocalForwards {
		m.TerminateByKind(proto.StreamLocalPort)
	} else if policy.AllowLocalForwards {
		m.TerminateDisallowedLocalPorts(policy.LocalForwardPorts)
	}
	if !policy.AllowHostPTY {
		m.TerminateByKind(proto.StreamPeerSFTP)
	}
	if previous.ActAsConnector && (!policy.ActAsConnector || policy.SubnetPolicy.Mode == proto.SubnetNone) {
		m.TerminateByKind(proto.StreamSubnetTCP)
	}
}
