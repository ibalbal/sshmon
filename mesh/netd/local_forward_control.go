package netd

import (
	"errors"
	"net/http"
	"strings"
)

func (d *Daemon) handleControlForwards(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	peerID := strings.TrimSpace(r.URL.Query().Get("peer"))
	writeControlJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"forwards": d.ListLocalForwards(peerID),
	})
}

func (d *Daemon) handleControlForwardStart(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req struct {
		PeerNodeID string `json:"peerNodeId"`
		PeerID     string `json:"peerId"`
		RemotePort int    `json:"remotePort"`
		LocalPort  int    `json:"localPort"`
	}
	if err := decodeControlBody(r, &req); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	peerID := strings.TrimSpace(req.PeerNodeID)
	if peerID == "" {
		peerID = strings.TrimSpace(req.PeerID)
	}
	fwd, err := d.StartLocalForward(peerID, req.RemotePort, req.LocalPort)
	if err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"forward":  fwd,
		"forwards": d.ListLocalForwards(""),
	})
}

func (d *Daemon) handleControlForwardStop(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeControlError(w, http.StatusMethodNotAllowed, errors.New("method not allowed"))
		return
	}
	var req struct {
		ID        string `json:"id"`
		ForwardID string `json:"forwardId"`
		LocalPort int    `json:"localPort"`
	}
	if err := decodeControlBody(r, &req); err != nil {
		writeControlError(w, http.StatusBadRequest, err)
		return
	}
	fid := strings.TrimSpace(req.ID)
	if fid == "" {
		fid = strings.TrimSpace(req.ForwardID)
	}
	if err := d.StopLocalForward(fid, req.LocalPort); err != nil {
		writeControlError(w, http.StatusNotFound, err)
		return
	}
	writeControlJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"forwards": d.ListLocalForwards(""),
	})
}
