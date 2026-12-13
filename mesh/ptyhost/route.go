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
func (s *Session) SetRoute(route proto.RouteInfo) error {
	_, err := s.updateRoute(route, false)
	return err
}

// ReplaceShell advances shellGeneration and broadcasts the new route,
// returning the new writable shell generation.
func (s *Session) ReplaceShell(route proto.RouteInfo) (uint64, error) {
	return s.updateRoute(route, true)
}

func (s *Session) updateRoute(route proto.RouteInfo, replaced bool) (uint64, error) {
	raw, err := json.Marshal(struct {
		Type  string          `json:"type"`
		Route proto.RouteInfo `json:"route"`
	}{"route", route})
	if err != nil {
		return 0, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return 0, ErrSessionClosed
	}
	s.route = route
	if replaced {
		s.shellGeneration++
	}
	gen := s.shellGeneration
	for _, a := range s.attachments {
		a.setPendingRouteLocked(raw)
	}
	s.publishLocked()
	return gen, nil
}
