package proto

import (
	"errors"
	"fmt"
	"sort"
)

// CapabilityID enumerates the 9 frozen wire capabilities across 8 product groups (ACC-00-interface.md §2.2).
type CapabilityID string

const (
	CapMetricsLive     CapabilityID = "metrics.live"
	CapTerminalObserve CapabilityID = "terminal.observe"
	CapTerminalOperate CapabilityID = "terminal.operate"
	CapTerminalManage  CapabilityID = "terminal.manage"
	CapFilesSFTP       CapabilityID = "files.sftp"
	CapHostSSH         CapabilityID = "host.ssh"
	CapPortForward     CapabilityID = "port.forward"
	CapLANAccess       CapabilityID = "lan.access"
	CapAgentApprove    CapabilityID = "agent.approve"
)

// AllCapabilities returns a fresh slice containing all 9 frozen wire CapabilityIDs.
func AllCapabilities() []CapabilityID {
	return []CapabilityID{
		CapMetricsLive,
		CapTerminalObserve,
		CapTerminalOperate,
		CapTerminalManage,
		CapFilesSFTP,
		CapHostSSH,
		CapPortForward,
		CapLANAccess,
		CapAgentApprove,
	}
}

func (c CapabilityID) Valid() bool {
	switch c {
	case CapMetricsLive, CapTerminalObserve, CapTerminalOperate, CapTerminalManage,
		CapFilesSFTP, CapHostSSH, CapPortForward, CapLANAccess, CapAgentApprove:
		return true
	default:
		return false
	}
}

// AllowsAsk reports whether the capability may use interactive confirmation ("ask").
// metrics.live is strictly allow | deny and must never trigger confirmation dialogs (§2.2).
func (c CapabilityID) AllowsAsk() bool {
	return c.Valid() && c != CapMetricsLive
}

// AllowedInSingleSessionShare reports whether the capability is permitted on a single-session share (§2.2, D9).
func (c CapabilityID) AllowedInSingleSessionShare() bool {
	return c == CapTerminalObserve || c == CapTerminalOperate
}

func (c *CapabilityID) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "capability")
	if err != nil {
		return err
	}
	capID := CapabilityID(v)
	if !capID.Valid() {
		return fmt.Errorf("invalid capability %q", v)
	}
	*c = capID
	return nil
}

// ExpandCapabilities expands capability implications per §2.2:
// terminal.operate implies terminal.observe; terminal.manage does NOT imply terminal.operate.
func ExpandCapabilities(requested []CapabilityID) ([]CapabilityID, error) {
	if len(requested) == 0 {
		return nil, errors.New("at least one capability is required")
	}
	seen := make(map[CapabilityID]struct{}, len(requested)+1)
	for _, capID := range requested {
		if !capID.Valid() {
			return nil, fmt.Errorf("invalid capability %q", capID)
		}
		seen[capID] = struct{}{}
		if capID == CapTerminalOperate {
			seen[CapTerminalObserve] = struct{}{}
		}
	}
	out := make([]CapabilityID, 0, len(seen))
	for capID := range seen {
		out = append(out, capID)
	}
	sort.Slice(out, func(i, j int) bool { return out[i] < out[j] })
	return out, nil
}

// CapabilityPolicyMode is the per-account local policy tier for a capability (§2.2).
type CapabilityPolicyMode string

const (
	PolicyAllow CapabilityPolicyMode = "allow"
	PolicyAsk   CapabilityPolicyMode = "ask"
	PolicyDeny  CapabilityPolicyMode = "deny"
)

func (m CapabilityPolicyMode) Valid() bool {
	switch m {
	case PolicyAllow, PolicyAsk, PolicyDeny:
		return true
	default:
		return false
	}
}

// ValidateForCapability verifies the mode is valid and enforces metrics.live != ask (§2.2).
func (m CapabilityPolicyMode) ValidateForCapability(c CapabilityID) error {
	if !c.Valid() {
		return fmt.Errorf("invalid capability %q", c)
	}
	if !m.Valid() {
		return fmt.Errorf("invalid capability policy mode %q", m)
	}
	if m == PolicyAsk && !c.AllowsAsk() {
		return fmt.Errorf("capability %q does not allow policy mode %q", c, m)
	}
	return nil
}

func (m *CapabilityPolicyMode) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "capabilityPolicyMode")
	if err != nil {
		return err
	}
	mode := CapabilityPolicyMode(v)
	if !mode.Valid() {
		return fmt.Errorf("invalid capabilityPolicyMode %q", v)
	}
	*m = mode
	return nil
}

// PrivacyMode controls candidate address disclosure and direct vs relay-only transport (§4.1).
type PrivacyMode string

const (
	PrivacyModeStandard  PrivacyMode = "standard"
	PrivacyModeRelayOnly PrivacyMode = "relayOnly"
)

func (m PrivacyMode) Valid() bool {
	return m == PrivacyModeStandard || m == PrivacyModeRelayOnly
}

func (m *PrivacyMode) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "privacyMode")
	if err != nil {
		return err
	}
	mode := PrivacyMode(v)
	if !mode.Valid() {
		return fmt.Errorf("invalid privacyMode %q", v)
	}
	*m = mode
	return nil
}

// PrivacyModeUpdateRequest is sent to PUT /api/v1/nodes/{nodeId}/privacy-mode (§4.1).
type PrivacyModeUpdateRequest struct {
	PrivacyMode     PrivacyMode `json:"privacyMode"`
	PrivacyRevision uint64      `json:"privacyRevision"`
}

func (r PrivacyModeUpdateRequest) Validate() error {
	if !r.PrivacyMode.Valid() {
		return fmt.Errorf("invalid privacyMode %q", r.PrivacyMode)
	}
	if r.PrivacyRevision == 0 {
		return errors.New("privacyRevision must be > 0")
	}
	return nil
}

// RelayWakeSignal is the address-free relay wake signaling payload (§4.1).
type RelayWakeSignal struct {
	TargetNodeID    NodeID          `json:"targetNodeId"`
	OnlineSessionID OnlineSessionID `json:"onlineSessionId"`
}

func (s RelayWakeSignal) Validate() error {
	if !s.TargetNodeID.Valid() {
		return fmt.Errorf("invalid relay_wake targetNodeId %q", s.TargetNodeID)
	}
	if !s.OnlineSessionID.Valid() {
		return fmt.Errorf("invalid relay_wake onlineSessionId %q", s.OnlineSessionID)
	}
	return nil
}

// ShareRecipientState models the four share-recipient states (§2.8 #4).
type ShareRecipientState string

const (
	ShareRecipientActive       ShareRecipientState = "active"
	ShareRecipientLeft         ShareRecipientState = "left"
	ShareRecipientRevoked      ShareRecipientState = "revoked"
	ShareRecipientShareRevoked ShareRecipientState = "shareRevoked"
)

func (s ShareRecipientState) Valid() bool {
	switch s {
	case ShareRecipientActive, ShareRecipientLeft, ShareRecipientRevoked, ShareRecipientShareRevoked:
		return true
	default:
		return false
	}
}

func (s *ShareRecipientState) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "shareRecipientState")
	if err != nil {
		return err
	}
	st := ShareRecipientState(v)
	if !st.Valid() {
		return fmt.Errorf("invalid shareRecipientState %q", v)
	}
	*s = st
	return nil
}

// AccessScopeKey identifies one non-expandable capability + resource slice inside an Access (§2.6).
type AccessScopeKey struct {
	Capability   CapabilityID `json:"capability"`
	ResourceHash string       `json:"resourceHash"`
}
