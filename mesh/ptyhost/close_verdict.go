package ptyhost

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
	"sync/atomic"
	"time"
)

const (
	defaultCloseVerdictTTL = 2 * time.Minute
	maxCloseVerdictHistory = 32
	maxTrackedCloseCallers = 64
)

// ErrInvalidCloseRequest reports a missing or malformed PTYFrameClose payload.
var ErrInvalidCloseRequest = errors.New("invalid PTY close request payload")

var ErrCloseVerdictCapacity = errors.New("PTY close verdict capacity exhausted")

var fallbackLeaseSeq atomic.Uint64

func generateControlLease() string {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err == nil {
		return hex.EncodeToString(raw[:])
	}
	seq := fallbackLeaseSeq.Add(1)
	return fmt.Sprintf("lease-%x-%x", time.Now().UnixNano(), seq)
}

// callerLeaseOwner binds a controller lease to the authenticated caller identity,
// independent of physical leg or ClientInstanceID (new-handle/new-bridge resume).
type callerLeaseOwner struct {
	local   bool
	isGuest bool
	userID  string
	grantID string
	shareID string
	nodeID  string
	pub     ed25519.PublicKey
}

func callerIdentityKey(c Caller) callerLeaseOwner {
	var pubCopy ed25519.PublicKey
	if len(c.Pub) > 0 {
		pubCopy = make(ed25519.PublicKey, len(c.Pub))
		copy(pubCopy, c.Pub)
	}
	return callerLeaseOwner{
		local:   c.Local,
		isGuest: c.IsGuest,
		userID:  strings.TrimSpace(c.UserID),
		grantID: strings.TrimSpace(c.GrantID),
		shareID: strings.TrimSpace(c.ShareID),
		nodeID:  strings.TrimSpace(c.NodeID),
		pub:     pubCopy,
	}
}

func (o callerLeaseOwner) matches(c Caller) bool {
	if o.local != c.Local || o.isGuest != c.IsGuest {
		return false
	}
	if o.userID != strings.TrimSpace(c.UserID) {
		return false
	}
	if o.isGuest && (o.grantID != strings.TrimSpace(c.GrantID) || o.shareID != strings.TrimSpace(c.ShareID)) {
		return false
	}
	if o.local {
		return true
	}
	otherNode := strings.TrimSpace(c.NodeID)
	bothHaveNode := o.nodeID != "" && otherNode != ""
	bothHavePub := len(o.pub) > 0 && len(c.Pub) > 0
	switch {
	case bothHaveNode && bothHavePub:
		return o.nodeID == otherNode && subtle.ConstantTimeCompare(o.pub, c.Pub) == 1
	case bothHaveNode:
		return o.nodeID == otherNode
	case bothHavePub:
		return subtle.ConstantTimeCompare(o.pub, c.Pub) == 1
	default:
		return o.nodeID == "" && otherNode == "" && len(o.pub) == 0 && len(c.Pub) == 0
	}
}

// logicalAttachKey scopes close-request verdicts to (authenticated caller, session, logical attachment).
type logicalAttachKey struct {
	local            bool
	isGuest          bool
	userID           string
	grantID          string
	shareID          string
	nodeID           string
	pubHex           string
	clientInstanceID string
}

func logicalAttachKeyFor(c Caller, clientInstanceID string) logicalAttachKey {
	return logicalAttachKey{
		local:            c.Local,
		isGuest:          c.IsGuest,
		userID:           strings.TrimSpace(c.UserID),
		grantID:          strings.TrimSpace(c.GrantID),
		shareID:          strings.TrimSpace(c.ShareID),
		nodeID:           strings.TrimSpace(c.NodeID),
		pubHex:           hex.EncodeToString(c.Pub),
		clientInstanceID: strings.TrimSpace(clientInstanceID),
	}
}

type closeDeniedVerdict struct {
	requestID string
	reason    string
	createdAt time.Time
}

type logicalCloseState struct {
	active      *closeDeniedVerdict
	deniedByID  map[string]string
	deniedOrder []string
	acceptedID  string
	updatedAt   time.Time
}

func (st *logicalCloseState) recordDenied(requestID, reason string) {
	if st.deniedByID == nil {
		st.deniedByID = make(map[string]string)
	}
	if _, exists := st.deniedByID[requestID]; exists {
		return
	}
	if len(st.deniedOrder) >= maxCloseVerdictHistory {
		oldest := st.deniedOrder[0]
		copy(st.deniedOrder, st.deniedOrder[1:])
		st.deniedOrder = st.deniedOrder[:len(st.deniedOrder)-1]
		delete(st.deniedByID, oldest)
	}
	st.deniedByID[requestID] = reason
	st.deniedOrder = append(st.deniedOrder, requestID)
}

func (s *Session) now() time.Time {
	if s.manager != nil && s.manager.now != nil {
		return s.manager.now()
	}
	return time.Now()
}

func (s *Session) hasLiveLogicalAttachLocked(key logicalAttachKey) bool {
	for _, att := range s.attachments {
		if att != nil && att.logicalKey == key {
			return true
		}
	}
	return false
}

func (s *Session) pruneCloseStatesLocked(now time.Time) {
	if len(s.closeStates) == 0 {
		return
	}
	ttl := s.closeVerdictTTL
	if ttl <= 0 {
		ttl = defaultCloseVerdictTTL
	}
	for key, st := range s.closeStates {
		if st == nil {
			delete(s.closeStates, key)
			continue
		}
		if st.active != nil && !now.Before(st.active.createdAt.Add(ttl)) {
			st.active = nil
		}
		if st.active == nil && !now.Before(st.updatedAt.Add(ttl)) && !s.hasLiveLogicalAttachLocked(key) {
			delete(s.closeStates, key)
		}
	}
}

// Reserve before inserting. A disconnected leg is still entitled to replay.
func (s *Session) reserveCloseStateLocked() bool {
	if len(s.closeStates) >= maxTrackedCloseCallers {
		var oldestKey logicalAttachKey
		var oldestTime time.Time
		found := false
		for key, st := range s.closeStates {
			if st.active != nil || st.acceptedID != "" || s.hasLiveLogicalAttachLocked(key) {
				continue
			}
			if !found || st.updatedAt.Before(oldestTime) {
				oldestKey = key
				oldestTime = st.updatedAt
				found = true
			}
		}
		if !found {
			return false
		}
		delete(s.closeStates, oldestKey)
	}
	return true
}

func (s *Session) matchesControllerLeaseLocked(caller Caller, lease string) bool {
	if lease == "" || s.controllerLease == "" {
		return false
	}
	if subtle.ConstantTimeCompare([]byte(s.controllerLease), []byte(lease)) != 1 {
		return false
	}
	return s.controllerLeaseOwner.matches(caller)
}

func (s *Session) issueControllerLeaseLocked(owner callerLeaseOwner) string {
	s.controllerLease = generateControlLease()
	s.controllerLeaseOwner = owner
	return s.controllerLease
}

func (s *Session) clearControllerLeaseLocked() {
	s.controllerLease = ""
	s.controllerLeaseOwner = callerLeaseOwner{}
}
