package proto

import (
	"errors"
	"fmt"
	"net/netip"
	"strings"
	"time"
)

// AccessRequestAction enumerates the three ACCESS_REQUEST stream actions (§2.7).
type AccessRequestAction string

const (
	AccessActionRequest AccessRequestAction = "request"
	AccessActionWait    AccessRequestAction = "wait"
	AccessActionCancel  AccessRequestAction = "cancel"
)

func (a AccessRequestAction) Valid() bool {
	return a == AccessActionRequest || a == AccessActionWait || a == AccessActionCancel
}

func (a *AccessRequestAction) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "action")
	if err != nil {
		return err
	}
	act := AccessRequestAction(v)
	if !act.Valid() {
		return fmt.Errorf("invalid access request action %q", v)
	}
	*a = act
	return nil
}

// AccessSubjectKind identifies whether an access request uses an own-account device or a share grant (§2.8 #2, §3.4).
type AccessSubjectKind string

const (
	AccessSubjectOwnDevice  AccessSubjectKind = "ownDevice"
	AccessSubjectShareGrant AccessSubjectKind = "shareGrant"
)

func (k AccessSubjectKind) Valid() bool {
	return k == AccessSubjectOwnDevice || k == AccessSubjectShareGrant
}

func (k *AccessSubjectKind) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "subject.kind")
	if err != nil {
		return err
	}
	kind := AccessSubjectKind(v)
	if !kind.Valid() {
		return fmt.Errorf("invalid access subject kind %q", v)
	}
	*k = kind
	return nil
}

// AccessSubject explicitly names the authorization source on ACCESS_REQUEST (§2.8 #2, §3.4).
type AccessSubject struct {
	Kind    AccessSubjectKind `json:"kind"`
	GrantID GrantID           `json:"grantId,omitempty"`
}

func (s AccessSubject) Validate() error {
	switch s.Kind {
	case AccessSubjectOwnDevice:
		if s.GrantID != "" {
			return errors.New("ownDevice subject must not set grantId")
		}
		return nil
	case AccessSubjectShareGrant:
		if !s.GrantID.Valid() {
			return fmt.Errorf("shareGrant subject requires valid grantId, got %q", s.GrantID)
		}
		return nil
	default:
		return fmt.Errorf("invalid access subject kind %q", s.Kind)
	}
}

// AccessResourceKind distinguishes host-wide vs single-session resources (§2.4, §3.4).
type AccessResourceKind string

const (
	AccessResourceHost            AccessResourceKind = "host"
	AccessResourceTerminalSession AccessResourceKind = "terminalSession"
)

func (k AccessResourceKind) Valid() bool {
	return k == AccessResourceHost || k == AccessResourceTerminalSession
}

func (k *AccessResourceKind) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "resource.kind")
	if err != nil {
		return err
	}
	kind := AccessResourceKind(v)
	if !kind.Valid() {
		return fmt.Errorf("invalid access resource kind %q", v)
	}
	*k = kind
	return nil
}

// AccessResource specifies the target resource on ACCESS_REQUEST (§2.4, §3.4).
type AccessResource struct {
	Kind                    AccessResourceKind `json:"kind"`
	SessionID               string             `json:"sessionId,omitempty"`
	ExpectedShellGeneration uint64             `json:"expectedShellGeneration,omitempty"`
}

func (r AccessResource) Validate() error {
	switch r.Kind {
	case AccessResourceHost:
		if r.SessionID != "" || r.ExpectedShellGeneration != 0 {
			return errors.New("host resource must not set sessionId or expectedShellGeneration")
		}
		return nil
	case AccessResourceTerminalSession:
		if strings.TrimSpace(r.SessionID) == "" {
			return errors.New("terminalSession resource requires sessionId")
		}
		return nil
	default:
		return fmt.Errorf("invalid access resource kind %q", r.Kind)
	}
}

// AccessTargets carries normalized port and CIDR constraints for port.forward / lan.access (§2.2, §2.7, §3.4).
type AccessTargets struct {
	Ports []uint16 `json:"ports"`
	CIDRs []string `json:"cidrs"`
}

func (t AccessTargets) Validate() error {
	for i, p := range t.Ports {
		if p == 0 {
			return fmt.Errorf("targets.ports[%d] must be 1..65535", i)
		}
	}
	for i, cidr := range t.CIDRs {
		if _, err := netip.ParsePrefix(cidr); err != nil {
			return fmt.Errorf("targets.cidrs[%d] invalid CIDR %q: %w", i, cidr, err)
		}
	}
	return nil
}

// AccessRequest is sent on StreamAccessRequest streams (§2.7, §3.4).
type AccessRequest struct {
	Action                AccessRequestAction `json:"action"`
	RequestID             RequestID           `json:"requestId"`
	PeerOnlineSessionID   OnlineSessionID     `json:"peerOnlineSessionId,omitempty"`
	Subject               *AccessSubject      `json:"subject,omitempty"`
	Resource              *AccessResource     `json:"resource,omitempty"`
	Capabilities          []CapabilityID      `json:"capabilities,omitempty"`
	Targets               *AccessTargets      `json:"targets,omitempty"`
	DisplayHintDeviceName string              `json:"displayHintDeviceName,omitempty"`
}

func (r AccessRequest) Validate() error {
	if !r.Action.Valid() {
		return fmt.Errorf("invalid access request action %q", r.Action)
	}
	if !r.RequestID.Valid() {
		return fmt.Errorf("invalid access request requestId %q", r.RequestID)
	}
	if r.Action == AccessActionWait || r.Action == AccessActionCancel {
		if r.PeerOnlineSessionID != "" && !r.PeerOnlineSessionID.Valid() {
			return fmt.Errorf("invalid peerOnlineSessionId %q", r.PeerOnlineSessionID)
		}
		if r.Subject != nil || r.Resource != nil || len(r.Capabilities) > 0 || r.Targets != nil {
			return fmt.Errorf("action %q must not carry subject, resource, capabilities, or targets", r.Action)
		}
		return nil
	}
	if !r.PeerOnlineSessionID.Valid() {
		return fmt.Errorf("request action requires valid peerOnlineSessionId, got %q", r.PeerOnlineSessionID)
	}
	if r.Subject == nil {
		return errors.New("request action requires subject")
	}
	if err := r.Subject.Validate(); err != nil {
		return err
	}
	if r.Resource == nil {
		return errors.New("request action requires resource")
	}
	if err := r.Resource.Validate(); err != nil {
		return err
	}
	if r.Targets != nil {
		if err := r.Targets.Validate(); err != nil {
			return err
		}
	}
	if len(r.Capabilities) == 0 {
		return errors.New("request action requires at least one capability")
	}
	seenCaps := make(map[CapabilityID]struct{}, len(r.Capabilities))
	var needPorts, needCIDRs bool
	for _, capID := range r.Capabilities {
		if !capID.Valid() {
			return fmt.Errorf("invalid requested capability %q", capID)
		}
		if _, dup := seenCaps[capID]; dup {
			return fmt.Errorf("duplicate requested capability %q", capID)
		}
		seenCaps[capID] = struct{}{}
		if r.Resource.Kind == AccessResourceTerminalSession && !capID.AllowedInSingleSessionShare() {
			return fmt.Errorf("capability %q is forbidden on terminalSession resource", capID)
		}
		if capID == CapPortForward {
			needPorts = true
		}
		if capID == CapLANAccess {
			needPorts = true
			needCIDRs = true
		}
	}
	if needPorts && (r.Targets == nil || len(r.Targets.Ports) == 0) {
		return errors.New("port.forward and lan.access require non-empty targets.ports")
	}
	if needCIDRs && (r.Targets == nil || len(r.Targets.CIDRs) == 0) {
		return errors.New("lan.access requires non-empty targets.cidrs")
	}
	return nil
}

// AccessResponseStatus distinguishes non-terminal "pending" from terminal "allowed"/"denied" (§2.7, §3.5).
type AccessResponseStatus string

const (
	AccessStatusPending AccessResponseStatus = "pending"
	AccessStatusAllowed AccessResponseStatus = "allowed"
	AccessStatusDenied  AccessResponseStatus = "denied"
)

func (s AccessResponseStatus) Valid() bool {
	return s == AccessStatusPending || s == AccessStatusAllowed || s == AccessStatusDenied
}

// IsTerminal reports whether the status concludes the ACCESS_REQUEST lifecycle.
func (s AccessResponseStatus) IsTerminal() bool {
	return s == AccessStatusAllowed || s == AccessStatusDenied
}

func (s *AccessResponseStatus) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "status")
	if err != nil {
		return err
	}
	st := AccessResponseStatus(v)
	if !st.Valid() {
		return fmt.Errorf("invalid access response status %q", v)
	}
	*s = st
	return nil
}

// AccessResponse is returned on StreamAccessRequest streams (§2.7, §3.4).
type AccessResponse struct {
	Status              AccessResponseStatus `json:"status"`
	RequestID           RequestID            `json:"requestId"`
	Deadline            *time.Time           `json:"deadline,omitempty"`
	AccessID            AccessID             `json:"accessId,omitempty"`
	HostOnlineSessionID OnlineSessionID      `json:"hostOnlineSessionId,omitempty"`
	GrantedCapabilities []CapabilityID       `json:"grantedCapabilities,omitempty"`
	VisibleFromOffset   *uint64              `json:"visibleFromOffset,omitempty"`
	GrantExpiresAt      *time.Time           `json:"grantExpiresAt,omitempty"`
	LeaseExpiresAt      *time.Time           `json:"leaseExpiresAt,omitempty"`
	ErrorCode           StreamOpenErrorCode  `json:"errorCode,omitempty"`
	Error               string               `json:"error,omitempty"`
	Upgrade             *Upgrade             `json:"upgrade,omitempty"`
}

func (r AccessResponse) Validate() error {
	if !r.Status.Valid() {
		return fmt.Errorf("invalid access response status %q", r.Status)
	}
	if !r.RequestID.Valid() {
		return fmt.Errorf("invalid access response requestId %q", r.RequestID)
	}
	switch r.Status {
	case AccessStatusPending:
		if r.Deadline == nil || r.Deadline.IsZero() {
			return errors.New("pending access response requires deadline")
		}
		if r.AccessID != "" || r.HostOnlineSessionID != "" || len(r.GrantedCapabilities) > 0 ||
			r.VisibleFromOffset != nil || r.GrantExpiresAt != nil || r.LeaseExpiresAt != nil ||
			r.ErrorCode != "" || r.Error != "" || r.Upgrade != nil {
			return errors.New("pending access response must not carry terminal allow/deny fields")
		}
		return nil
	case AccessStatusAllowed:
		if !r.AccessID.Valid() {
			return fmt.Errorf("allowed access response requires valid accessId, got %q", r.AccessID)
		}
		if !r.HostOnlineSessionID.Valid() {
			return fmt.Errorf("allowed access response requires valid hostOnlineSessionId, got %q", r.HostOnlineSessionID)
		}
		if len(r.GrantedCapabilities) == 0 {
			return errors.New("allowed access response requires grantedCapabilities")
		}
		seenGranted := make(map[CapabilityID]struct{}, len(r.GrantedCapabilities))
		for _, capID := range r.GrantedCapabilities {
			if !capID.Valid() {
				return fmt.Errorf("invalid granted capability %q", capID)
			}
			if _, dup := seenGranted[capID]; dup {
				return fmt.Errorf("duplicate granted capability %q", capID)
			}
			seenGranted[capID] = struct{}{}
		}
		if r.GrantExpiresAt != nil && r.GrantExpiresAt.IsZero() {
			return errors.New("allowed access response grantExpiresAt must be non-zero when present")
		}
		if r.LeaseExpiresAt == nil || r.LeaseExpiresAt.IsZero() {
			return errors.New("allowed access response requires leaseExpiresAt")
		}
		if r.Deadline != nil || r.ErrorCode != "" || r.Error != "" || r.Upgrade != nil {
			return errors.New("allowed access response must not carry pending or deny fields")
		}
		return nil
	case AccessStatusDenied:
		if !r.ErrorCode.Valid() {
			return fmt.Errorf("denied access response requires valid errorCode, got %q", r.ErrorCode)
		}
		if r.ErrorCode == StreamOpenUpgradeRequired {
			if err := ValidateUpgradePayloadForTarget(r.Upgrade, UpgradeTargetPeerNetd); err != nil {
				return err
			}
		} else if r.Upgrade != nil {
			return errors.New("upgrade payload is only valid with upgradeRequired errorCode")
		}
		if r.Deadline != nil || r.AccessID != "" || r.HostOnlineSessionID != "" ||
			len(r.GrantedCapabilities) > 0 || r.VisibleFromOffset != nil ||
			r.GrantExpiresAt != nil || r.LeaseExpiresAt != nil {
			return errors.New("denied access response must not carry pending or allow fields")
		}
		return nil
	default:
		return fmt.Errorf("invalid access response status %q", r.Status)
	}
}
