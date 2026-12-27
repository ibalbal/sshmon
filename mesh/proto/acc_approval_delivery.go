package proto

import (
	"errors"
	"fmt"
	"strings"
	"time"
)

// ApprovalDelivery binds a P3-04 remote agent approval request to both broker and recipient OnlineSessionIDs (§5.4).
type ApprovalDelivery struct {
	DeliveryID               DeliveryID        `json:"deliveryId"`
	BrokerHostID             LocalHostID       `json:"brokerHostId"`
	BrokerOnlineSessionID    OnlineSessionID   `json:"brokerOnlineSessionId"`
	ApprovalID               string            `json:"approvalId"`
	AttemptID                string            `json:"attemptId"`
	ActionDigest             SHA256Fingerprint `json:"actionDigest"`
	RecipientDeviceID        NodeID            `json:"recipientDeviceId"`
	RecipientOnlineSessionID OnlineSessionID   `json:"recipientOnlineSessionId"`
	AllowedDecisionScope     ApprovalScope     `json:"allowedDecisionScope"`
	ExpiresAt                time.Time         `json:"expiresAt"`
}

// Validate enforces bidirectional online-session binding and non-empty approval fields (§5.4).
func (d ApprovalDelivery) Validate() error {
	if !d.DeliveryID.Valid() {
		return fmt.Errorf("invalid approvalDelivery deliveryId %q", d.DeliveryID)
	}
	if !d.BrokerHostID.Valid() {
		return fmt.Errorf("invalid approvalDelivery brokerHostId %q", d.BrokerHostID)
	}
	if !d.BrokerOnlineSessionID.Valid() {
		return fmt.Errorf("invalid approvalDelivery brokerOnlineSessionId %q", d.BrokerOnlineSessionID)
	}
	if strings.TrimSpace(d.ApprovalID) == "" || strings.TrimSpace(d.AttemptID) == "" {
		return errors.New("approvalDelivery requires non-empty approvalId and attemptId")
	}
	if !d.ActionDigest.Valid() {
		return fmt.Errorf("invalid approvalDelivery actionDigest %q", d.ActionDigest)
	}
	if !d.RecipientDeviceID.Valid() {
		return fmt.Errorf("invalid approvalDelivery recipientDeviceId %q", d.RecipientDeviceID)
	}
	if !d.RecipientOnlineSessionID.Valid() {
		return fmt.Errorf("invalid approvalDelivery recipientOnlineSessionId %q", d.RecipientOnlineSessionID)
	}
	if !d.AllowedDecisionScope.Valid() {
		return fmt.Errorf("invalid approvalDelivery allowedDecisionScope %q", d.AllowedDecisionScope)
	}
	if d.ExpiresAt.IsZero() {
		return errors.New("approvalDelivery expiresAt is required")
	}
	return nil
}

// AllowsDecisionScope reports whether requested is permitted without escalating beyond AllowedDecisionScope (§5.4).
// A "once" delivery can never escalate to "workspace".
func (d ApprovalDelivery) AllowsDecisionScope(requested ApprovalScope) bool {
	if !d.AllowedDecisionScope.Valid() || !requested.Valid() {
		return false
	}
	if d.AllowedDecisionScope == ApprovalScopeOnce {
		return requested == ApprovalScopeOnce
	}
	return requested == ApprovalScopeOnce || requested == ApprovalScopeWorkspace
}

// UnmarshalJSON strictly decodes ApprovalDelivery, rejecting unknown keys and invalid enum values.
func (d *ApprovalDelivery) UnmarshalJSON(data []byte) error {
	if err := checkExactJSONKeys(data, map[string]struct{}{
		"deliveryId": {}, "brokerHostId": {}, "brokerOnlineSessionId": {},
		"approvalId": {}, "attemptId": {}, "actionDigest": {},
		"recipientDeviceId": {}, "recipientOnlineSessionId": {},
		"allowedDecisionScope": {}, "expiresAt": {},
	}); err != nil {
		return err
	}
	type alias ApprovalDelivery
	var raw alias
	if err := decodeStrictPTYJSON(data, &raw); err != nil {
		return err
	}
	out := ApprovalDelivery(raw)
	if err := out.Validate(); err != nil {
		return err
	}
	*d = out
	return nil
}

// ApprovalDeliveryCloser defines the bidirectional lifecycle close primitives for P3-04 (§5.4).
type ApprovalDeliveryCloser interface {
	CloseDelivery(deliveryID DeliveryID)
	CloseBrokerSessionDeliveries(brokerOnlineSessionID OnlineSessionID)
	CloseRecipientDeliveries(recipientDeviceID NodeID, recipientOnlineSessionID OnlineSessionID)
}
