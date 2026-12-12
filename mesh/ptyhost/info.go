package ptyhost

import (
	"fmt"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"sshmon/mesh/proto"
)

func (s *Session) initInfo(caller Caller, opts CreateOptions) {
	hostName := caller.HostDeviceName
	s.hostUserID = caller.UserID
	s.opener = proto.PTYSessionOpener{Kind: "ownDevice", DeviceName: firstNonEmptyString(caller.DeviceName, caller.NodeID)}
	switch {
	case caller.IsGuest:
		s.hostUserID = strings.TrimSpace(caller.OwnerUserID)
		s.opener.Kind = "share"
		s.opener.ShareID = caller.ShareID
		s.opener.ShareLabel = caller.ShareLabel
		if deadline := caller.shareDeadline(); deadline != nil {
			expiry := deadline.UTC()
			s.opener.ShareExpiresAt = &expiry
		}
	case caller.Local:
		hostName = firstNonEmptyString(hostName, caller.DeviceName, "This Mac")
		s.opener.Kind = "thisDevice"
		s.opener.DeviceName = hostName
	}
	s.baseName = firstNonEmptyString(opts.Name, hostName, "This Mac")
	s.serverID = opts.ServerID
	s.route = opts.Route
	if h, ok := s.pty.(interface{ InitialRoute() proto.RouteInfo }); ok {
		s.route = h.InitialRoute()
	}
	if s.route.Kind == "" {
		s.route = proto.RouteInfo{Kind: proto.RouteLocal, RTTms: -1, ObservedAt: s.createdAt.UTC()}
	}
	s.lastActivityAt = s.createdAt
	s.attachmentMetadata = opts.AttachmentMetadata
}

// The host lock serializes allocation and rename. Exited sessions retain
// their display name for history but no longer reserve a number.
func (m *Host) defaultNameLocked(target *Session) string {
	used := make(map[string]bool, len(m.sessions))
	for _, s := range m.sessions {
		if s == target {
			continue
		}
		s.mu.Lock()
		if !s.exited && !s.closed {
			used[s.name] = true
		}
		s.mu.Unlock()
	}
	name := target.baseName
	for suffix := 2; used[name]; suffix++ {
		name = fmt.Sprintf("%s %d", target.baseName, suffix)
	}
	return name
}

func (s *Session) infoLocked() proto.PTYSessionInfo {
	info := proto.PTYSessionInfo{
		ShellGeneration: s.shellGeneration,
		PTYSessionID:    s.id, Name: s.name, NameIsDefault: s.nameIsDefault,
		Opener: s.opener, Route: s.route, ServerID: s.serverID, Labels: cloneStringMap(s.labels),
		Attachments: make([]proto.PTYAttachedDevice, 0, len(s.attachments)),
		Cols:        s.cols, Rows: s.rows, BaseOffset: s.baseOffsetLocked(), CurrentOffset: s.totalBytes,
		Exited: s.exited, CreatedAt: s.createdAt.UTC(), LastActivityAt: s.lastActivityAt.UTC(),
	}
	if s.opener.ShareExpiresAt != nil {
		expiry := *s.opener.ShareExpiresAt
		info.Opener.ShareExpiresAt = &expiry
	}
	info.Route.Via = append([]string(nil), s.route.Via...)
	for _, a := range s.attachmentInfosLocked() {
		info.Attachments = append(info.Attachments, proto.PTYAttachedDevice{DeviceName: a.DeviceName, IsController: a.ID == s.controllerID})
	}
	if s.exited {
		code := s.exitCode
		info.ExitCode = &code
	}
	if !s.detachedAt.IsZero() {
		detached := s.detachedAt.UTC()
		info.DetachedAt = &detached
	}
	return info
}

func (m *Host) listInfo(caller Caller) []proto.PTYSessionInfo {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]proto.PTYSessionInfo, 0, len(m.sessions))
	for _, s := range m.sessions {
		if s.authorizeView(caller) != nil {
			continue
		}
		s.mu.Lock()
		if !s.closed {
			out = append(out, s.infoLocked())
		}
		s.mu.Unlock()
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].CreatedAt.Equal(out[j].CreatedAt) {
			return out[i].PTYSessionID < out[j].PTYSessionID
		}
		return out[i].CreatedAt.Before(out[j].CreatedAt)
	})
	return out
}

func (m *Host) rename(s *Session, name string) proto.PTYCtrlResponse {
	auto := name == ""
	name = strings.TrimSpace(name)
	if !auto && (name == "" || utf8.RuneCountInString(name) > 64) {
		return proto.PTYCtrlResponse{ErrorCode: proto.StreamOpenInvalidRequest, Error: "PTY name must contain 1 to 64 characters"}
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.sessions[s.id] != s {
		return missingSession()
	}
	if auto {
		name = m.defaultNameLocked(s)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return missingSession()
	}
	if s.name != name || s.nameIsDefault != auto {
		s.name, s.nameIsDefault = name, auto
		s.publishLocked()
	}
	info := s.infoLocked()
	return proto.PTYCtrlResponse{OK: true, Info: &info}
}

// SetObserver replays registered sessions and serializes future changes with
// their mutations. The callback must not call back into a Host or Session.
func (m *Host) SetObserver(fn func(proto.PTYSessionInfo, bool)) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.observer = nil
	if fn != nil {
		var mu sync.Mutex
		m.observer = func(info proto.PTYSessionInfo, removed bool) {
			mu.Lock()
			defer mu.Unlock()
			fn(info, removed)
		}
	}
	for _, s := range m.sessions {
		s.mu.Lock()
		s.observer = m.observer
		s.publishLocked()
		s.mu.Unlock()
	}
}

func (s *Session) publishLocked() {
	if !s.closed && s.observer != nil {
		s.observer(s.infoLocked(), false)
	}
}

// UpdateShare applies newly available directory metadata to the opening
// grant. Refreshing credentials must never extend the lifetime of a shell.
func (s *Session) UpdateShare(label string, expiry *time.Time) {
	s.mu.Lock()
	if s.closed || s.grantID == "" {
		s.mu.Unlock()
		return
	}
	changed := false
	if label != "" && label != s.opener.ShareLabel {
		s.opener.ShareLabel = label
		changed = true
	}
	if expiry != nil && (s.opener.ShareExpiresAt == nil || expiry.Before(*s.opener.ShareExpiresAt)) {
		if !s.manager.now().Before(*expiry) {
			s.mu.Unlock()
			s.manager.CloseSessionClean(s.id, s)
			return
		}
		at := expiry.UTC()
		s.opener.ShareExpiresAt = &at
		s.scheduleShareEndLocked()
		changed = true
	}
	if changed {
		s.publishLocked()
	}
	s.mu.Unlock()
}

func (s *Session) scheduleShareEndLocked() {
	if expiry := s.opener.ShareExpiresAt; expiry != nil {
		if s.shareTimer != nil {
			s.shareTimer.Stop()
		}
		s.shareTimer = s.manager.afterFunc(expiry.Sub(s.manager.now()), func() { s.manager.CloseSessionClean(s.id, s) })
	}
}
