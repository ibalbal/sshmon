package netd

import (
	"errors"
	"net/http"
)

// controlCodeSessionsChanged is the 409 code of POST /v1/restart when the
// live PTY sessions are not the ones the user confirmed (P2-11 patch F.3).
const controlCodeSessionsChanged = "sessionsChanged"

type controlRestartRequest struct {
	ConfirmedSessions []string `json:"confirmedSessions"`
}

// handleControlRestart is "restart now": netd restarts (exit 76) only if its
// live PTY sessions are exactly the confirmed ones, sealing new sessions in the
// same step; otherwise it answers 409 sessionsChanged and does nothing.
func (d *Daemon) handleControlRestart(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req controlRestartRequest
	if err := decodeControlBody(r, &req); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	if !d.sealForRestart(req.ConfirmedSessions) {
		writeControlJSON(w, http.StatusConflict, map[string]string{
			"error": "本机会话已变化", "code": controlCodeSessionsChanged,
		})
		return
	}
	// The response goes out before the shutdown: Close waits for this handler.
	writeControlJSON(w, http.StatusOK, map[string]bool{"ok": true})
	d.RequestShutdown()
}
