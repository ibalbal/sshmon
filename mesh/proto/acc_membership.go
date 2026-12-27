package proto

import (
	"errors"
	"fmt"
	"strings"
	"time"
)

const (
	// MembershipStoreSchemaVersion is the frozen single-writer manifest schema version (ACC-00-interface.md §1.2).
	MembershipStoreSchemaVersion = 1
)

// DeviceIdentityState models the persistent device lifecycle state machine (§1.2).
type DeviceIdentityState string

const (
	DeviceIdentityProvisioning DeviceIdentityState = "provisioning"
	DeviceIdentityRegistered   DeviceIdentityState = "registered"
	DeviceIdentityRemoving     DeviceIdentityState = "removing"
	DeviceIdentityRemoved      DeviceIdentityState = "removed"
)

func (s DeviceIdentityState) Valid() bool {
	switch s {
	case DeviceIdentityProvisioning, DeviceIdentityRegistered, DeviceIdentityRemoving, DeviceIdentityRemoved:
		return true
	default:
		return false
	}
}

func (s *DeviceIdentityState) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "deviceIdentityState")
	if err != nil {
		return err
	}
	st := DeviceIdentityState(v)
	if !st.Valid() {
		return fmt.Errorf("invalid deviceIdentityState %q", v)
	}
	*s = st
	return nil
}

// PendingOpKind enumerates crash-recoverable membership operations (§1.2).
type PendingOpKind string

const (
	PendingOpRegister      PendingOpKind = "register"
	PendingOpRemove        PendingOpKind = "remove"
	PendingOpRevokeRefresh PendingOpKind = "revokeRefresh"
)

func (k PendingOpKind) Valid() bool {
	switch k {
	case PendingOpRegister, PendingOpRemove, PendingOpRevokeRefresh:
		return true
	default:
		return false
	}
}

func (k *PendingOpKind) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "pendingOpKind")
	if err != nil {
		return err
	}
	kind := PendingOpKind(v)
	if !kind.Valid() {
		return fmt.Errorf("invalid pendingOpKind %q", v)
	}
	*k = kind
	return nil
}

// AuthSessionScope classifies the three explicit coordinator token permission domains (§1.4).
type AuthSessionScope string

const (
	AuthSessionUnbound         AuthSessionScope = "UnboundAuthSession"
	AuthSessionPendingApproval AuthSessionScope = "PendingApprovalDeviceSession"
	AuthSessionApproved        AuthSessionScope = "ApprovedDeviceSession"
)

func (s AuthSessionScope) Valid() bool {
	switch s {
	case AuthSessionUnbound, AuthSessionPendingApproval, AuthSessionApproved:
		return true
	default:
		return false
	}
}

func (s *AuthSessionScope) UnmarshalJSON(data []byte) error {
	v, err := unmarshalStrictJSONString(data, "authSessionScope")
	if err != nil {
		return err
	}
	scope := AuthSessionScope(v)
	if !scope.Valid() {
		return fmt.Errorf("invalid authSessionScope %q", v)
	}
	*s = scope
	return nil
}

// DesiredOnline records which MeshPrincipal should attempt to go online after startup (§1.2).
type DesiredOnline struct {
	Principal MeshPrincipal `json:"principal"`
	ServerURL string        `json:"serverUrl"`
	Revision  uint64        `json:"revision"`
}

func (d DesiredOnline) Validate() error {
	if err := d.Principal.Validate(); err != nil {
		return err
	}
	if _, err := NormalizeServerURL(d.ServerURL); err != nil {
		return fmt.Errorf("desiredOnline %w", err)
	}
	if d.Revision == 0 {
		return errors.New("desiredOnline revision must be > 0")
	}
	return nil
}

// DeviceIdentityRecord stores non-secret metadata for one per-principal device identity (§1.2).
// Secret credentials are never persisted in the manifest; they are referenced via CredRef.
type DeviceIdentityRecord struct {
	Principal            MeshPrincipal       `json:"principal"`
	ServerURL            string              `json:"serverUrl"`
	NodeID               NodeID              `json:"nodeId"`
	KeyRef               string              `json:"keyRef"`
	PublicKeyFingerprint SHA256Fingerprint   `json:"publicKeyFingerprint"`
	DeviceName           string              `json:"deviceName"`
	DeviceGen            uint64              `json:"deviceGen"`
	State                DeviceIdentityState `json:"state"`
	CredRef              CredRef             `json:"credRef,omitempty"`
	CredRevision         uint64              `json:"credRevision"`
	RefreshFamilyID      RefreshFamilyID     `json:"refreshFamilyId,omitempty"`
	CreatedAt            time.Time           `json:"createdAt"`
}

func (r DeviceIdentityRecord) Validate() error {
	if err := r.Principal.Validate(); err != nil {
		return err
	}
	if _, err := NormalizeServerURL(r.ServerURL); err != nil {
		return fmt.Errorf("identity %w", err)
	}
	if !r.NodeID.Valid() {
		return fmt.Errorf("invalid identity nodeId %q", r.NodeID)
	}
	if strings.TrimSpace(r.KeyRef) == "" {
		return errors.New("identity keyRef is required")
	}
	if !r.PublicKeyFingerprint.Valid() {
		return fmt.Errorf("invalid identity publicKeyFingerprint %q", r.PublicKeyFingerprint)
	}
	if strings.TrimSpace(r.DeviceName) == "" {
		return errors.New("identity deviceName is required")
	}
	if r.DeviceGen == 0 {
		return errors.New("identity deviceGen must be > 0")
	}
	if !r.State.Valid() {
		return fmt.Errorf("invalid identity state %q", r.State)
	}
	if r.CredRef != "" && !r.CredRef.Valid() {
		return fmt.Errorf("invalid identity credRef %q", r.CredRef)
	}
	if r.RefreshFamilyID != "" && !r.RefreshFamilyID.Valid() {
		return fmt.Errorf("invalid identity refreshFamilyId %q", r.RefreshFamilyID)
	}
	if r.State == DeviceIdentityRemoved && (r.CredRef != "" || r.RefreshFamilyID != "") {
		return errors.New("removed device identity must not retain credRef or refreshFamilyId")
	}
	if r.CreatedAt.IsZero() {
		return errors.New("identity createdAt is required")
	}
	return nil
}

// MembershipPendingOp tracks an atomic outbox entry for crash-safe register/remove/revokeRefresh (§1.2).
type MembershipPendingOp struct {
	OperationID     OperationID     `json:"operationId"`
	Kind            PendingOpKind   `json:"kind"`
	Principal       MeshPrincipal   `json:"principal"`
	NodeID          NodeID          `json:"nodeId"`
	RefreshFamilyID RefreshFamilyID `json:"refreshFamilyId,omitempty"`
	CredRef         CredRef         `json:"credRef,omitempty"`
	CreatedAt       time.Time       `json:"createdAt"`
}

func (o MembershipPendingOp) Validate() error {
	if !o.OperationID.Valid() {
		return fmt.Errorf("invalid pendingOp operationId %q", o.OperationID)
	}
	if !o.Kind.Valid() {
		return fmt.Errorf("invalid pendingOp kind %q", o.Kind)
	}
	if err := o.Principal.Validate(); err != nil {
		return err
	}
	if !o.NodeID.Valid() {
		return fmt.Errorf("invalid pendingOp nodeId %q", o.NodeID)
	}
	if o.Kind == PendingOpRevokeRefresh {
		if !o.RefreshFamilyID.Valid() {
			return errors.New("revokeRefresh pendingOp requires valid refreshFamilyId")
		}
		if !o.CredRef.Valid() {
			return errors.New("revokeRefresh pendingOp requires valid credRef")
		}
	}
	if o.RefreshFamilyID != "" && !o.RefreshFamilyID.Valid() {
		return fmt.Errorf("invalid pendingOp refreshFamilyId %q", o.RefreshFamilyID)
	}
	if o.CredRef != "" && !o.CredRef.Valid() {
		return fmt.Errorf("invalid pendingOp credRef %q", o.CredRef)
	}
	if o.CreatedAt.IsZero() {
		return errors.New("pendingOp createdAt is required")
	}
	return nil
}

// MembershipStoreSnapshot is the single-writer atomic manifest committed by MembershipSupervisor (§1.2).
type MembershipStoreSnapshot struct {
	SchemaVersion    int                    `json:"schemaVersion"`
	LocalHostID      LocalHostID            `json:"localHostId"`
	DesiredOnline    *DesiredOnline         `json:"desiredOnline"`
	Identities       []DeviceIdentityRecord `json:"identities"`
	PendingOps       []MembershipPendingOp  `json:"pendingOps"`
	ObsoleteCredRefs []CredRef              `json:"obsoleteCredRefs"`
}

func (s MembershipStoreSnapshot) Validate() error {
	if s.SchemaVersion != MembershipStoreSchemaVersion {
		return fmt.Errorf("unsupported membership schemaVersion %d", s.SchemaVersion)
	}
	if !s.LocalHostID.Valid() {
		return fmt.Errorf("invalid localHostId %q", s.LocalHostID)
	}
	if s.DesiredOnline != nil {
		if err := s.DesiredOnline.Validate(); err != nil {
			return err
		}
	}
	seenNodes := make(map[NodeID]struct{}, len(s.Identities))
	seenActivePrincipals := make(map[MeshPrincipal]struct{}, len(s.Identities))
	activeCreds := make(map[CredRef]struct{}, len(s.Identities))
	activeRefreshFamilies := make(map[RefreshFamilyID]struct{}, len(s.Identities))
	for i, id := range s.Identities {
		if err := id.Validate(); err != nil {
			return fmt.Errorf("identities[%d]: %w", i, err)
		}
		if _, dup := seenNodes[id.NodeID]; dup {
			return fmt.Errorf("duplicate identity nodeId %q", id.NodeID)
		}
		seenNodes[id.NodeID] = struct{}{}
		if id.State != DeviceIdentityRemoved {
			if _, dup := seenActivePrincipals[id.Principal]; dup {
				return fmt.Errorf("duplicate active identity for principal %q", id.Principal.UserID)
			}
			seenActivePrincipals[id.Principal] = struct{}{}
		}
		if id.CredRef != "" {
			if _, dup := activeCreds[id.CredRef]; dup {
				return fmt.Errorf("duplicate active credRef %q", id.CredRef)
			}
			activeCreds[id.CredRef] = struct{}{}
		}
		if id.RefreshFamilyID != "" {
			if _, dup := activeRefreshFamilies[id.RefreshFamilyID]; dup {
				return fmt.Errorf("duplicate active refreshFamilyId %q", id.RefreshFamilyID)
			}
			activeRefreshFamilies[id.RefreshFamilyID] = struct{}{}
		}
	}
	seenObs := make(map[CredRef]struct{}, len(s.ObsoleteCredRefs))
	for i, ref := range s.ObsoleteCredRefs {
		if !ref.Valid() {
			return fmt.Errorf("obsoleteCredRefs[%d]: invalid credRef %q", i, ref)
		}
		if _, active := activeCreds[ref]; active {
			return fmt.Errorf("obsoleteCredRefs[%d]: active credRef %q cannot be obsolete", i, ref)
		}
		if _, dup := seenObs[ref]; dup {
			return fmt.Errorf("duplicate obsoleteCredRef %q", ref)
		}
		seenObs[ref] = struct{}{}
	}
	seenOps := make(map[OperationID]struct{}, len(s.PendingOps))
	revokeByCred := make(map[CredRef]MembershipPendingOp)
	revokeByRefresh := make(map[RefreshFamilyID]MembershipPendingOp)
	for i, op := range s.PendingOps {
		if err := op.Validate(); err != nil {
			return fmt.Errorf("pendingOps[%d]: %w", i, err)
		}
		if _, dup := seenOps[op.OperationID]; dup {
			return fmt.Errorf("duplicate pendingOp operationId %q", op.OperationID)
		}
		seenOps[op.OperationID] = struct{}{}
		if op.Kind == PendingOpRevokeRefresh {
			if _, active := activeCreds[op.CredRef]; active {
				return fmt.Errorf("pendingOps[%d]: revokeRefresh credRef %q collides with active identity credRef", i, op.CredRef)
			}
			if _, active := activeRefreshFamilies[op.RefreshFamilyID]; active {
				return fmt.Errorf("pendingOps[%d]: revokeRefresh refreshFamilyId %q collides with active identity refreshFamilyId", i, op.RefreshFamilyID)
			}
			if _, inObs := seenObs[op.CredRef]; !inObs {
				return fmt.Errorf("pendingOps[%d]: revokeRefresh credRef %q must be tracked in obsoleteCredRefs", i, op.CredRef)
			}
			if prev, exists := revokeByCred[op.CredRef]; exists {
				if prev.RefreshFamilyID != op.RefreshFamilyID || prev.Principal != op.Principal || prev.NodeID != op.NodeID {
					return fmt.Errorf("pendingOps[%d]: conflicting revokeRefresh for credRef %q", i, op.CredRef)
				}
			} else {
				revokeByCred[op.CredRef] = op
			}
			if prev, exists := revokeByRefresh[op.RefreshFamilyID]; exists {
				if prev.CredRef != op.CredRef || prev.Principal != op.Principal || prev.NodeID != op.NodeID {
					return fmt.Errorf("pendingOps[%d]: conflicting revokeRefresh for refreshFamilyId %q", i, op.RefreshFamilyID)
				}
			} else {
				revokeByRefresh[op.RefreshFamilyID] = op
			}
		}
	}
	return nil
}
