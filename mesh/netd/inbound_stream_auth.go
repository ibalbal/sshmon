package netd

import (
	"crypto/ed25519"
	"crypto/subtle"
	"errors"
	"runtime"
	"strings"
	"time"

	"sshmon/mesh/proto"
)

var errGrantVerificationKeyUnavailable = errors.New("server public key unavailable to verify grantTicket")

func (d *Daemon) authorizeInboundStream(
	callerPub ed25519.PublicKey,
	req proto.StreamOpenRequest,
	deny func(proto.PeerDenial),
) (*proto.GrantTicketPayload, *activeGrantStream, error) {
	if d.isRemovedPeerKey(callerPub) {
		return nil, nil, proto.PeerDenial{DenyReason: proto.DenyDeviceRemoved}
	}
	if req.Kind == proto.StreamHostSSH && strings.TrimSpace(req.Target) != "" {
		return nil, nil, proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
	}

	selfPolicy := d.GetSelfPolicy()
	if req.GrantTicket == "" {
		if _, ok := d.findSameAccountPeerByPubKey(callerPub); !ok {
			return nil, nil, d.denyUnverifiedCaller(callerPub)
		}
		return nil, nil, d.checkSelfPolicyForStream(selfPolicy, req.Kind)
	}

	payload, err := d.verifyInboundGrant(callerPub, req.GrantTicket)
	if err != nil {
		return nil, nil, err
	}

	if err := d.checkSelfPolicyForStream(selfPolicy, req.Kind); err != nil {
		return payload, nil, err
	}
	if err := checkGrantPolicyForStream(payload, selfPolicy, req.Kind); err != nil {
		return payload, nil, err
	}

	reg, err := d.registerGrantStream(payload, deny)
	return payload, reg, err
}

func (d *Daemon) denyUnverifiedCaller(pub ed25519.PublicKey) proto.PeerDenial {
	if _, known := d.findAnyKnownPeerByPubKey(pub); known || d.isPendingInboundCaller(pub) {
		return proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
	}
	return proto.PeerDenial{DenyReason: proto.DenyUnidentified}
}

func (d *Daemon) isPendingInboundCaller(pub ed25519.PublicKey) bool {
	if len(pub) != ed25519.PublicKeySize {
		return false
	}
	d.stateMu.RLock()
	defer d.stateMu.RUnlock()
	id := d.peerIDByPubKey[[ed25519.PublicKeySize]byte(pub)]
	return id != "" && d.peers[id].PendingApproval && !d.peerKeyConflict[id]
}

func (d *Daemon) verifyInboundGrant(pub ed25519.PublicKey, ticket string) (*proto.GrantTicketPayload, error) {
	serverPub := d.GetServerPublicKey()
	if len(serverPub) != ed25519.PublicKeySize {
		return nil, errGrantVerificationKeyUnavailable
	}
	now := time.Now()
	payload, err := proto.VerifyGrantTicket(ticket, serverPub, now)
	var expired *proto.ExpiredGrantTicketError
	if err != nil {
		if !errors.As(err, &expired) {
			return nil, d.denyUnverifiedCaller(pub)
		}
		payload = &expired.Payload
	}
	if !grantIncludesCaller(payload, pub) {
		return nil, d.denyUnverifiedCaller(pub)
	}
	if payload.TargetNodeID != d.SelfNodeID() {
		return nil, proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
	}
	if expired != nil {
		expiry := d.givenGrantExpiry(payload)
		if expiry != nil && now.Before(*expiry) {
			expiry = nil
		}
		return nil, proto.PeerDenial{DenyReason: proto.DenyExpired, DenyDetail: proto.DenyDetail{ExpiresAt: expiry}}
	}
	return payload, nil
}

func grantIncludesCaller(payload *proto.GrantTicketPayload, caller ed25519.PublicKey) bool {
	for _, allowedB64 := range payload.AllowedPubKeys {
		pub, err := DecodeEd25519PublicKey(allowedB64)
		if err == nil && subtle.ConstantTimeCompare(caller, pub) == 1 {
			return true
		}
	}
	return false
}

func checkGrantPolicyForStream(payload *proto.GrantTicketPayload, selfPolicy proto.NodeSelfPolicy, kind proto.StreamKind) error {
	switch kind {
	case proto.StreamPeerMetrics:
		if !payload.AllowHostMetrics {
			return proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
		}
	case proto.StreamPeerPTY, proto.StreamPeerPTYCtrl, proto.StreamPeerSFTP:
		if !payload.AllowHostPTY {
			return proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
		}
	case proto.StreamHostSSH:
		if !payload.AllowHostSSH {
			return proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
		}
		if payload.HostSSHPort > 0 && payload.HostSSHPort != selfPolicy.EffectiveHostSSHPort() {
			return proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
		}
	case proto.StreamSubnetTCP:
		if payload.SubnetPolicy.Mode == proto.SubnetNone || payload.SubnetPolicy.Mode == "" {
			return proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
		}
	case proto.StreamLocalPort:
		if !payload.AllowLocalForwards || len(payload.LocalForwardPorts) == 0 {
			return proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
		}
	case proto.StreamPingDiag:
	default:
		return proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
	}

	return nil
}

func (d *Daemon) checkSelfPolicyForStream(policy proto.NodeSelfPolicy, kind proto.StreamKind) error {
	if d.cfg.SandboxInProcess && (kind == proto.StreamPeerPTY || kind == proto.StreamPeerPTYCtrl || kind == proto.StreamPeerSFTP) {
		return proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
	}
	return checkSelfPolicyForStream(policy, kind)
}

func checkSelfPolicyForStream(policy proto.NodeSelfPolicy, kind proto.StreamKind) error {
	switch kind {
	case proto.StreamPeerMetrics:
		if !policy.AllowHostMetrics {
			return proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
		}
	case proto.StreamPeerPTY, proto.StreamPeerPTYCtrl, proto.StreamPeerSFTP:
		if !policy.AllowHostPTY {
			return proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
		}
	case proto.StreamHostSSH:
		if runtime.GOOS == "ios" || !policy.AllowHostSSH {
			return proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
		}
	case proto.StreamSubnetTCP:
		if !policy.ActAsConnector || policy.SubnetPolicy.Mode == proto.SubnetNone || policy.SubnetPolicy.Mode == "" {
			return proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
		}
	case proto.StreamLocalPort:
		if runtime.GOOS == "ios" || !policy.AllowLocalForwards || len(policy.LocalForwardPorts) == 0 {
			return proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
		}
	case proto.StreamPingDiag:
	default:
		return proto.PeerDenial{DenyReason: proto.DenyNotPermitted}
	}
	return nil
}
