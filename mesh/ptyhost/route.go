package ptyhost

import (
	"encoding/json"

	"sshmon/mesh/proto"
)

// RecordRoute fills in a route discovered by a transport handshake.
// The handshake delivers the initial frame, so this must not broadcast.
func (s *Session) RecordRoute(route proto.RouteInfo) {
	s.mu.Lock()
	s.route = route
	s.mu.Unlock()
}

// SetRoute reports a transport change without replacing the process.
func (s *Session) SetRoute(route proto.RouteInfo) error { return s.updateRoute(route, false) }

// ShellReplaced changes the process on the existing stream. Neither the
// replay ring nor any attachment's output cursor is reset.
func (s *Session) ShellReplaced(route proto.RouteInfo) error { return s.updateRoute(route, true) }

func (s *Session) updateRoute(route proto.RouteInfo, replaced bool) error {
	raw, err := json.Marshal(struct {
		Type  string          `json:"type"`
		Route proto.RouteInfo `json:"route"`
	}{"route", route})
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return ErrSessionClosed
	}
	s.route = route
	if replaced {
		s.shellGeneration++
	}
	for _, a := range s.attachments {
		a.enqueueControlLocked(raw)
	}
	s.publishLocked()
	return nil
}
