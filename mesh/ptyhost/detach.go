package ptyhost

import (
	"time"
)

func (s *Session) detach(att *ptyAttachment) {
	if att == nil {
		return
	}
	var ttl time.Duration
	if s.manager != nil {
		ttl = s.manager.getDetachedTTL()
	} else {
		ttl = defaultPTYDetachedTTL
	}

	cleanupExited := false
	s.mu.Lock()
	cur, ok := s.attachments[att.gen]
	if !ok || cur != att {
		s.mu.Unlock()
		return
	}
	delete(s.attachments, att.gen)
	if s.controllerID == att.gen {
		// Clear controllerID without auto-promoting observers so a mobile observer never
		// surprise-resizes a desktop session; observers promote only via explicit claim_control.
		s.controllerID = 0
	}
	s.notifyReaderSpaceLocked()

	if s.closed {
		s.mu.Unlock()
		return
	}
	if s.exited {
		if len(s.attachments) == 0 && s.exitDelivered {
			cleanupExited = true
		} else if len(s.attachments) > 0 {
			s.enqueuePresenceUpdateLocked()
		}
		s.mu.Unlock()
		if cleanupExited {
			if s.manager != nil {
				s.manager.Remove(s.id, s)
			}
			s.Terminate()
		}
		return
	}

	if len(s.attachments) > 0 {
		s.enqueuePresenceUpdateLocked()
		s.mu.Unlock()
		return
	}

	// Start 12h detachTimer ONLY when the LAST attachment leaves.
	s.detachedAt = time.Now()
	s.armDetachTimerLocked(s.attachSeq, ttl)
	s.mu.Unlock()
}
