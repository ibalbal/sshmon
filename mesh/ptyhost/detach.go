package ptyhost

func (s *Session) detach(att *ptyAttachment) {
	if att == nil {
		return
	}
	s.mu.Lock()
	if s.attachments[att.gen] != att {
		s.mu.Unlock()
		return
	}
	delete(s.attachments, att.gen)
	if s.controllerID == att.gen {
		// An observer must explicitly claim control even if the controller leaves.
		s.controllerID = 0
	}
	s.notifyReaderSpaceLocked()
	if s.closing {
		if len(s.attachments) == 0 {
			s.closed = true
			s.closeStates = nil
		}
		s.mu.Unlock()
		return
	}
	if len(s.attachments) == 0 {
		if s.grantID != "" && s.opener.ShareExpiresAt == nil {
			// Close outside the session lock (the registry takes the host lock first).
			s.mu.Unlock()
			s.manager.CloseSessionClean(s.id, s)
			return
		}
		s.detachedAt = s.manager.now()
	} else {
		s.enqueuePresenceUpdateLocked()
	}
	s.publishLocked()
	s.mu.Unlock()
}
